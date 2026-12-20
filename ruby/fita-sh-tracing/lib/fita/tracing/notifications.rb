# frozen_string_literal: true

module Fita
  module Tracing
    # What Fita traces by itself in Rails, through ActiveSupport notifications, without asking for a gem:
    #
    # - **the request's route** (`process_action.action_controller`): the server span opened by `Fita::Rack` gets
    #   `http.route` and the name `GET /orders/:id`, instead of just `GET`;
    # - **ActiveRecord queries** (`sql.active_record`), when the app does not have its OpenTelemetry instrumentation: one
    #   span per query, inside a trace (a query on its own, from boot or the console, does not become a trace). The text
    #   goes without the values: numbers and quoted text become `?`, as the OpenTelemetry instrumentation does.
    #
    # A job (ActiveJob, Sidekiq) becomes a trace through the main package's `Fita::Jobs`, and `Net::HTTP`, Faraday and
    # Redis through the OpenTelemetry instrumentations the app has: they do not notify through ActiveSupport.
    module Notifications
      ACTIVE_RECORD = "OpenTelemetry::Instrumentation::ActiveRecord"
      SKIPPED = %w[SCHEMA TRANSACTION].freeze
      STRING = /'(?:[^']|'')*'/
      NUMBER = /(?<![\w$.])-?\d+(?:\.\d+)?(?:e[+-]?\d+)?\b/i
      MAX_QUERY = 2000
      SYSTEMS = { "postgresql" => "postgresql", "postgis" => "postgresql", "sqlite" => "sqlite", "mysql2" => "mysql",
                  "trilogy" => "mysql", "mysql" => "mysql" }.freeze
      STACK = :__fita_sh_sql_spans

      @installed = false
      @lock = Thread::Mutex.new

      class << self
        def install
          return unless defined?(::ActiveSupport::Notifications)
          return unless @lock.synchronize { @installed ? false : (@installed = true) }

          ::ActiveSupport::Notifications.subscribe("process_action.action_controller", Route.new)
          ::ActiveSupport::Notifications.subscribe("sql.active_record", Sql.new)
        rescue StandardError
          nil
        end

        # The text of the query without the values.
        def obfuscate(sql)
          text = sql.to_s[0, MAX_QUERY * 2]
          text = text.gsub(STRING, "?").gsub(NUMBER, "?")
          text.length > MAX_QUERY ? "#{text[0, MAX_QUERY]}…" : text
        end

        # The query's verb (`SELECT`).
        def operation(sql)
          sql.to_s[/\A\s*([A-Za-z]+)/, 1]&.upcase
        end
      end

      # The route on Fita's server span.
      class Route
        def start(_name, _id, payload)
          span = OpenTelemetry::Trace.current_span
          return unless span.recording?

          p = Tracing.processor_if_started
          root = p&.root(span.context.trace_id) || span
          return unless root.recording? && root.kind == :server && ours?(root)

          request = payload[:request]
          route = request.route_uri_pattern.to_s.delete_suffix("(.:format)") if request.respond_to?(:route_uri_pattern)
          method = payload[:method] || (request.respond_to?(:request_method) ? request.request_method : nil)
          if route && !route.empty?
            root.set_attribute("http.route", route)
            root.name = [method, route].compact.join(" ")
          elsif payload[:controller] && payload[:action]
            root.name = "#{payload[:controller]}##{payload[:action]}"
          end
        rescue StandardError
          nil
        end

        def finish(_name, _id, _payload); end

        private

        def ours?(span)
          scope = span.respond_to?(:instrumentation_scope) ? span.instrumentation_scope : nil
          scope.nil? || scope.name == SCOPE
        end
      end

      # One span per ActiveRecord query, when its instrumentation is not installed.
      class Sql
        def start(_name, id, payload)
          tracer = Tracing.tracer
          return if tracer.nil? || OpenTelemetry::Common::Utilities.untraced?
          return unless OpenTelemetry::Trace.current_span.recording?
          return if SKIPPED.include?(payload[:name].to_s) || payload[:cached]
          return if Tracing.instrumented?(ACTIVE_RECORD)

          sql = payload[:sql].to_s
          op = Notifications.operation(sql)
          attrs = { "db.query.text" => Notifications.obfuscate(sql) }
          attrs["db.operation.name"] = op if op
          system = system_of(payload[:connection])
          attrs["db.system.name"] = system if system
          name = payload[:name].to_s
          name = op || "SQL" if name.empty? || name == "SQL"
          span = tracer.start_span(name, kind: :client, attributes: attrs)
          (Thread.current[STACK] ||= {})[id] = span
        rescue StandardError
          nil
        end

        def finish(_name, id, payload)
          spans = Thread.current[STACK]
          span = spans&.delete(id)
          return if span.nil?

          error = payload[:exception_object]
          Tracing.fail(span, error) if error
          Tracing.finish(span)
        rescue StandardError
          nil
        end

        private

        def system_of(connection)
          return nil unless connection.respond_to?(:adapter_name)

          name = connection.adapter_name.to_s.downcase
          SYSTEMS.fetch(name, name.empty? ? nil : name)
        rescue StandardError
          nil
        end
      end
    end
  end
end
