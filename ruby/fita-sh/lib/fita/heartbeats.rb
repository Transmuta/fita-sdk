# frozen_string_literal: true

module Fita
  # Heartbeats: "the job ran" (or failed) for the heartbeat with this slug in Monitors. It goes as the Sentry check-in, in
  # the errors' queue. Fita only marks a heartbeat that accepts the Sentry check-in (an option in it, off by default): a
  # leaked key alone cannot silence the alert of a backup.
  class Heartbeats
    MAX_SLUG = 128
    STATUSES = %w[ok error].freeze

    def initialize(config, lanes, guard)
      @config = config
      @lanes = lanes
      @guard = guard
    end

    # Says how the job went. `duration` is in seconds. A slug that will not do sends nothing, with a warning.
    def send_status(slug, status, duration = nil)
      name = String === slug || Symbol === slug ? Redact.utf8(slug.to_s).strip : ""
      if name.empty? || name.length > MAX_SLUG
        @guard.notify("heartbeat", "heartbeat needs the heartbeat's slug, as text of up to #{MAX_SLUG} characters: nothing " \
                                   "was sent.")
        return
      end
      unless STATUSES.include?(status.to_s)
        @guard.notify("heartbeat:status", "the status of a heartbeat is :ok or :error: nothing was sent.")
        return
      end
      return if @lanes.dry? { "check-in #{name} #{status}" }

      @lanes["errors"].push(envelope(name, status.to_s, duration), 3) unless @lanes.closed?
    end

    private

    def envelope(name, status, duration)
      body = { "check_in_id" => Errors.event_id, "monitor_slug" => name, "status" => status, "environment" => @config.env }
      body["release"] = @config.release if @config.release
      seconds = Numeric === duration ? Float(duration, exception: false) : nil
      body["duration"] = seconds.round(3) if seconds&.finite? && !seconds.negative?
      header = { "sent_at" => Redact.time_text(Time.now), "sdk" => Endpoint::SDK }
      [header, { "type" => "check_in" }, body].map { |line| "#{Errors.dumps(line)}\n" }.join
    end
  end
end
