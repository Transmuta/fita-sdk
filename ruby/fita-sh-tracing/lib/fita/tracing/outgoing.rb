# frozen_string_literal: true

module Fita
  module Tracing
    # The app's outgoing HTTP calls: the address on the span and the `traceparent` in the request.
    module Outgoing
      URLS = %w[url.full http.url].freeze
      PATHS = %w[url.path http.target].freeze
      METHODS = %w[http.request.method http.method].freeze
      HOSTS = %w[server.address net.peer.name].freeze
      PORTS = %w[server.port net.peer.port].freeze
      SCHEMES = %w[url.scheme http.scheme].freeze

      module_function

      # Is the span an HTTP call?
      def http?(attributes)
        (URLS + METHODS).any? { |name| attributes.key?(name) }
      end

      # The address of the call: whole, when the instrumentation says it, or put together (`Net::HTTP`'s gives the parts).
      def url(attributes)
        first = ->(names) { names.lazy.filter_map { |name| attributes[name] }.first }
        whole = first.call(URLS)
        return whole if whole

        host = first.call(HOSTS).to_s
        return nil if host.empty?

        host = "[#{host}]" if host.include?(":") && !host.start_with?("[")
        port = first.call(PORTS)
        "#{first.call(SCHEMES) || "http"}://#{host}#{":#{port}" if port}#{first.call(PATHS) || "/"}"
      end

      # The span's attributes without what can be a secret in the path of the address, as in the breadcrumbs: a Slack
      # webhook has the secret there. The query stays, and goes through the redaction by name. The request the app receives
      # keeps its own path: there the route is the app's.
      def clean(attributes, sink)
        found = attributes.slice(*URLS, *PATHS).select { |_, value| value.is_a?(String) }
        return attributes if found.empty?

        host = Fita::Address.parse(url(attributes))&.hostname
        attributes.merge(found.to_h do |name, value|
          [name, URLS.include?(name) ? sink.clean_url(value) : sink.clean_path(value, host)]
        end)
      end
    end

    # The `traceparent` in the app's outgoing calls: only to the addresses the app named (`trace_propagation_targets`, in
    # `Fita.init`), and to none before it. OpenTelemetry's own propagator sends it to every address, and the trace's id would
    # go to every company the app calls. What is not an HTTP call keeps it: a job in the app's own queue continues the trace
    # of the request that queued it.
    class Propagator
      def initialize
        @inner = OpenTelemetry::Trace::Propagation::TraceContext.text_map_propagator
      end

      def inject(carrier, context: OpenTelemetry::Context.current,
                 setter: OpenTelemetry::Context::Propagation.text_map_setter)
        @inner.inject(carrier, context: context, setter: setter) unless outside?(context)
      end

      def extract(carrier, context: OpenTelemetry::Context.current,
                  getter: OpenTelemetry::Context::Propagation.text_map_getter)
        @inner.extract(carrier, context: context, getter: getter)
      end

      def fields = @inner.fields

      private

      # Is the span in `context` an HTTP call to an address that does not get the header?
      def outside?(context)
        span = OpenTelemetry::Trace.current_span(context)
        return false unless span.respond_to?(:kind) && span.kind == :client

        attributes = span.attributes || {}
        Outgoing.http?(attributes) && !Fita::Bridge.sink&.target?(Outgoing.url(attributes))
      rescue StandardError
        true
      end
    end
  end
end
