# frozen_string_literal: true

module Fita
  module Tracing
    # The server span of each request that goes through `Fita::Rack` (the main gem's middleware, which the Railtie adds in
    # Rails), with the caller's `traceparent`. Inside it, the main package connects the rest: logs and errors carry the
    # `trace_id`, and the span carries the user from `with_user` (`enduser.id`) and the variant of each flag looked up.
    # Without traces on (neither `start` nor the processor in the app's OpenTelemetry), the request goes straight through.
    module Server
      # The `traceparent` that arrives on Rack: `HTTP_TRACEPARENT` in `env`.
      module Getter
        module_function

        def get(carrier, key)
          value = carrier["HTTP_#{key.upcase.tr("-", "_")}"]
          value.is_a?(String) ? value : nil
        end

        def keys(carrier)
          carrier.keys.filter_map { |k| k[5..].downcase.tr("_", "-") if k.is_a?(String) && k.start_with?("HTTP_") }
        end
      end

      module_function

      # Runs the block (the rest of the Rack stack) inside the request's span.
      def around(env)
        span, context = begin
          start(env)
        rescue StandardError
          nil
        end
        return yield if span.nil?

        begin
          status, headers, body = OpenTelemetry::Context.with_current(context) { yield }
        rescue Exception => e # rubocop:disable Lint/RescueException
          name(span, env)
          Tracing.fail(span, e)
          Tracing.finish(span)
          raise
        end
        name(span, env)
        begin
          Tracing.mark_status(span, status.to_i, 500)
        rescue StandardError
          nil
        end
        [status, headers, Body.new(body, span, context)]
      end

      # The route the framework left in `env` (Sinatra's), when nobody named the span (in Rails, `Notifications` does).
      def name(span, env)
        route = Fita::Requests.route(env)
        return if route.nil? || span.attributes.key?("http.route")

        span.set_attribute("http.route", route)
        span.name = "#{env["REQUEST_METHOD"]} #{route}"
      rescue StandardError
        nil
      end

      def start(env)
        tracer = Tracing.tracer
        return nil if tracer.nil? || OpenTelemetry::Common::Utilities.untraced?

        parent = OpenTelemetry.propagation.extract(env, getter: Getter)
        method = env["REQUEST_METHOD"].to_s.empty? ? "GET" : env["REQUEST_METHOD"].to_s
        span = tracer.start_span(method, with_parent: parent, kind: :server, attributes: attributes(env, method))
        [span, OpenTelemetry::Trace.context_with_span(span, parent_context: parent)]
      end

      def attributes(env, method)
        path = "#{env["SCRIPT_NAME"]}#{env["PATH_INFO"]}"
        attrs = {
          "http.request.method" => method,
          "url.path" => path.empty? ? "/" : path,
          "url.scheme" => (env["rack.url_scheme"] || "http").to_s
        }
        attrs["url.query"] = env["QUERY_STRING"].to_s unless env["QUERY_STRING"].to_s.empty?
        host = env["HTTP_HOST"] || env["SERVER_NAME"]
        if host
          address, port = host.to_s.split(/:(?=\d+\z)/, 2)
          attrs["server.address"] = address.delete_prefix("[").delete_suffix("]")
          port ||= env["SERVER_PORT"]
          attrs["server.port"] = Integer(port, exception: false) if port && Integer(port, exception: false)
        end
        attrs["client.address"] = env["REMOTE_ADDR"].to_s if env["REMOTE_ADDR"]
        attrs["user_agent.original"] = env["HTTP_USER_AGENT"].to_s if env["HTTP_USER_AGENT"]
        protocol = env["SERVER_PROTOCOL"].to_s
        attrs["network.protocol.version"] = protocol.delete_prefix("HTTP/") if protocol.start_with?("HTTP/")
        attrs
      end

      # The response body: the span stays active while the server reads the body, and ends on `close` (which the Rack server
      # always calls).
      class Body
        def initialize(body, span, context)
          @body = body
          @span = span
          @context = context
        end

        def each(&block)
          OpenTelemetry::Context.with_current(@context) { @body.each(&block) }
        rescue Exception => e # rubocop:disable Lint/RescueException
          Tracing.fail(@span, e)
          Tracing.finish(@span)
          raise
        end

        # `to_ary`, `to_path` and `call` (Rack 3's streaming body) only exist if the app's body has them: the server asks
        # with `respond_to?` before using them.
        DELEGATED = %i[to_ary to_path call].freeze

        def respond_to_missing?(name, include_private = false)
          DELEGATED.include?(name) ? @body.respond_to?(name, include_private) : super
        end

        def method_missing(name, *args, &block)
          return super unless DELEGATED.include?(name) && @body.respond_to?(name)
          return @body.public_send(name, *args, &block) unless name == :call

          OpenTelemetry::Context.with_current(@context) { @body.call(*args, &block) }
        end

        def close
          @body.close if @body.respond_to?(:close)
        ensure
          Tracing.finish(@span)
        end
      end
    end
  end
end
