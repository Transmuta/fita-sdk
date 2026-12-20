# frozen_string_literal: true

module Fita
  module Tracing
    # Fita's sampling: records every span, and sampling only decides the `sampled` flag. The processor sends a sampled trace
    # and holds an unsampled one until its root span ends: if any span had an error, the trace goes whole ("a request with
    # an error always becomes a whole trace").
    #
    # The child of a span in this process follows its parent. Without a parent, or with a remote one (the caller's
    # `traceparent`), sampling is by `trace_id`: its last 13 hexadecimal digits (52 bits) become the number n, sampled if
    # n < fraction × 2^52, the same cut in every language (`contract/traces.json`). The remote flag does not decide:
    # browsers and phones send every `traceparent` marked as sampled.
    #
    # The fraction is read on each new trace, in this order: `FITA_SAMPLE_RATE`, the `sample_rate` of `Fita.init`, the one of
    # `Fita::Tracing.start`, and 1. `Fita.init` may come after `start`. An app that sets up its own OpenTelemetry uses this
    # sampling with `OpenTelemetry.tracer_provider.sampler = Fita::Tracing::Sampler.new`.
    class Sampler
      SCALE = 2.0**52
      Samplers = OpenTelemetry::SDK::Trace::Samplers

      # Whether the trace is sampled at the fraction `rate`, by its `trace_id` in hexadecimal.
      def self.sampled?(trace_id, rate)
        return true if rate >= 1
        return false unless rate.positive?

        tail = trace_id.to_s[-13..]
        return false unless tail&.match?(/\A\h{13}\z/)

        tail.to_i(16).to_f < rate * SCALE
      end

      def initialize(option = nil)
        from_env = ENV.fetch("FITA_SAMPLE_RATE", "").strip
        @from_env = from_env.empty? ? nil : Sampler.parse(from_env)
        @from_start = Sampler.parse(option)
      end

      # The fraction between 0 and 1, or `nil` if it is not a number.
      def self.parse(value)
        return nil if value.nil? || value == true || value == false

        rate = Float(value, exception: false)
        rate&.finite? ? rate.clamp(0.0, 1.0) : nil
      rescue StandardError
        nil
      end

      # The fraction that applies now.
      def rate
        return @from_env if @from_env

        sink = Fita::Bridge.sink
        from_init = sink.respond_to?(:sample_rate) ? Sampler.parse(sink.sample_rate) : nil
        from_init || @from_start || 1.0
      rescue StandardError
        1.0
      end

      # Sampling only looks at the `trace_id` and the parent.
      # rubocop:disable-next Lint/UnusedMethodArgument -- the signature is OpenTelemetry's
      def should_sample?(trace_id:, parent_context:, links: nil, name: nil, kind: nil, attributes: nil)
        parent = OpenTelemetry::Trace.current_span(parent_context).context
        sampled =
          if parent.valid? && !parent.remote?
            parent.trace_flags.sampled?
          else
            Sampler.sampled?(trace_id.unpack1("H*"), rate)
          end
        decision = sampled ? Samplers::Decision::RECORD_AND_SAMPLE : Samplers::Decision::RECORD_ONLY
        Samplers::Result.new(decision: decision, tracestate: parent.tracestate)
      end

      def description
        "FitaSampler"
      end
    end
  end
end
