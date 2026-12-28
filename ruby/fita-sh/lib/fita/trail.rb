# frozen_string_literal: true

module Fita
  # The breadcrumbs: the last steps of a request before an error, which go along with it in Sentry's format. There is one
  # trail per request (`Context`), never one for the whole process, which would put one user's steps on another's error.
  # Before sending, everything still goes through redaction with the rest of the event.
  class Trail
    # how many steps a request keeps
    MAX = 50
    MESSAGE_MAX = 300
    LEVELS = { "debug" => "debug", "info" => "info", "warn" => "warning", "error" => "error" }.freeze

    # The text without line breaks or extra spaces, up to the limit.
    def self.short(text)
      # What a driver wrote is found by its lines and by its end, which the redaction of the event no longer sees. After it,
      # only the start is read: a message of megabytes is not worth the pass.
      hidden = DriverText.hide(Redact.utf8(text)[0, Redact::MAX_STRING])
      clean = hidden[0, MESSAGE_MAX * 4].gsub(/[[:space:]]+/, " ").strip
      clean.length > MESSAGE_MAX ? "#{clean[0, MESSAGE_MAX - 1]}…" : clean
    end

    def initialize
      @steps = []
    end

    # A log the app wrote: the level and the message, without its fields.
    def log(level, message)
      add("category" => "log", "level" => LEVELS[level], "message" => Trail.short(message))
    end

    # An outgoing request. `url` comes already clean (`Address.clean`).
    def http(method, url, status)
      data = { "method" => method, "url" => url }
      data["status_code"] = status if status
      add("category" => "http", "type" => "http", "data" => data)
    end

    # The steps, oldest first.
    def values = @steps.dup

    private

    # no lock: `<<` and `shift` are whole operations, and a `trap` cannot take one
    def add(step)
      @steps << { "timestamp" => Time.now.to_f }.merge(step)
      @steps.shift while @steps.size > MAX
    end
  end

  # The outgoing requests of `Net::HTTP` (and of what uses it: Faraday, HTTParty, RestClient, the AWS SDK) as steps of the
  # request that made them.
  module OutgoingSteps
    @clients = []

    class << self
      def attach(client)
        @clients |= [client]
        ::Net::HTTP.prepend(Hook) unless ::Net::HTTP <= Hook
      end

      def detach(client)
        @clients -= [client]
      end

      # `record.call(status)`, for when the response comes, in each client with a request going on.
      def begin(http, request)
        return [] if @clients.empty? || Transport.sdk_thread?

        host = http.address.to_s
        host = "[#{host}]" if host.include?(":") && !host.start_with?("[")
        url = "#{http.use_ssl? ? "https" : "http"}://#{host}:#{http.port}#{request.path}"
        @clients.filter_map { |client| client.outgoing_step(request.method, url) }
      rescue *Guard::INTERNAL
        []
      end

      def finish(records, status)
        records.each { |record| record.call(status) }
      rescue *Guard::INTERNAL
        nil
      end
    end

    # In front of `Net::HTTP#request`.
    module Hook
      def request(req, body = nil, &)
        # without a connection, `request` opens one and calls itself
        return super unless started?

        records = OutgoingSteps.begin(self, req)
        return super if records.empty?

        begin
          response = super
        ensure
          OutgoingSteps.finish(records, response&.code&.to_i)
        end
      end
    end
  end
end
