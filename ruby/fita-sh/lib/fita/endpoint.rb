# frozen_string_literal: true

require "uri"

module Fita
  # The requests to Fita: the address, the key in the header and the warning about what it rejected. All of them run
  # outside tracing: without this, each request would become a span, which would become another request.
  class Endpoint
    SDK = { "name" => "fita-sh.ruby", "version" => VERSION }.freeze
    USER_AGENT = "fita-sh-ruby/#{VERSION}".freeze
    TIMEOUT = 10.0

    def initialize(config, guard)
      @config = config
      @guard = guard
      # the key only becomes text inside the request that goes out (`Transport`)
      key = config.key.value.reveal
      @bearer = { "authorization" => Keys::Secret.new("Bearer #{key}"), "user-agent" => USER_AGENT }.freeze
      @json = @bearer.merge("content-type" => "application/json").freeze
      @sentry = { "content-type" => "application/x-sentry-envelope",
                  "x-sentry-auth" => Keys::Secret.new("Sentry sentry_version=7, sentry_key=#{key}, " \
                                                      "sentry_client=#{USER_AGENT}"),
                  "user-agent" => USER_AGENT }.freeze
    end

    # A batch in JSON for `path`. Returns a `Transport::SendResult`, and never raises.
    def post(path, body)
      outside_tracing { Transport.http_send("#{@config.host}#{path}", @json, body, TIMEOUT) }
    end

    # The envelope of an error.
    def post_envelope(body)
      outside_tracing { Transport.http_send("#{@config.host}/api/1/envelope/", @sentry, body, TIMEOUT) }
    end

    # The flag rules of the environment: `[status, etag, body]`. Raises the network error.
    def flag_rules(etag)
      headers = etag ? @bearer.merge("if-none-match" => etag) : @bearer
      url = "#{@config.host}/v1/flags/rules?env=#{URI.encode_www_form_component(@config.env)}"
      outside_tracing { Transport.http_get(url, headers, TIMEOUT) }
    end

    # A user's flags, decided by Fita: `[status, body]`. Raises the network error.
    def flags_for(context)
      body = Errors.dumps({ "env" => @config.env, "context" => context })
      outside_tracing { Transport.http_post_json("#{@config.host}/v1/flags", @json, body, TIMEOUT) }
    end

    # Warns about what Fita rejected, and why.
    def refused(what, status, code)
      hint =
        case status
        when 401 then "the key was rejected; check FITA_KEY"
        when 403
          "rejected (#{code}): the plan does not include the product, the workspace is suspended, or this key " \
          "cannot be used for this"
        else "rejected (#{status} #{code})"
        end
      @guard.notify("refused:#{what}:#{status}", "#{what}: #{hint}. What was rejected is not sent again.")
    end

    private

    def outside_tracing(&) = Bridge.around(:suppress, &)
  end
end
