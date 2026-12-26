# frozen_string_literal: true

module Fita
  module Tracing
    # The connection to the main package (`Fita::Bridge.tracing`): which span is active, the flag, the user and the error,
    # and the SDK's own requests outside tracing.
    class Link
      def initialize(processor)
        @processor = processor
      end

      def current
        ctx = OpenTelemetry::Trace.current_span.context
        ctx.valid? ? [ctx.hex_trace_id, ctx.hex_span_id] : nil
      end

      def on_flag(name, variant)
        on_active { |span| span.set_attribute("flag.#{name}", variant) }
      end

      def on_user(id)
        on_active { |span| span.set_attribute("enduser.id", id) }
      end

      def on_error(error)
        span = OpenTelemetry::Trace.current_span
        Tracing.fail(span, error) if span.recording?
      end

      def suppress(&)
        OpenTelemetry::Common::Utilities.untraced(&)
      end

      def flush
        @processor.flush_waiting
      end

      # The server span of a request that goes through `Fita::Rack`.
      def around_request(env, &)
        Server.around(env, &)
      end

      # The span of a job that goes through `Fita::Jobs`.
      def around_job(**, &)
        Tracing.around_job(**, &)
      end

      # The span of `Fita.span`.
      def span(name, attributes, &)
        Tracing.around_block(name, attributes, &)
      end

      # The current trace, for a job in the app's own queue to continue it, or `nil` outside one.
      def carrier
        return nil unless @processor.enabled && OpenTelemetry::Trace.current_span.context.valid?

        out = {}
        OpenTelemetry::Trace::Propagation::TraceContext.text_map_propagator.inject(out)
        out
      end

      private

      def on_active
        span = OpenTelemetry::Trace.current_span
        return unless span.recording?

        yield span
        root = @processor.root(span.context.trace_id)
        yield root if root && !root.equal?(span) && root.recording?
      end
    end
  end
end
