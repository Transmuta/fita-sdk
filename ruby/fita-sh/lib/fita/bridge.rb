# frozen_string_literal: true

module Fita
  # Where the main package meets the tracing one (`fita-sh-tracing`).
  #
  # The main package does not load OpenTelemetry: when traces are on, `fita-sh-tracing` puts `tracing` here (which
  # span is active, and what to put on it), and the client puts `sink` (the queue, the redaction and what the
  # service is). Without traces, `tracing` is `nil` and each call from the client does nothing.
  #
  # `tracing` answers to `current` (`[trace_id, span_id]` of the active span, or `nil`), `on_flag(name, variant)`,
  # `on_user(id)`, `on_error(error)`, `span(name, attributes) { }` (runs the block inside a
  # span of its own), `carrier` (the current trace, `{"traceparent" => …}`, for whoever continues it later),
  # `suppress { }` (runs the block outside tracing: the SDK's own requests do not
  # become spans), `flush` (delivers the spans that were waiting for `Fita.init`), `around_request(env) { }` and
  # `around_job(...) { }` (run the block inside the span of the request or of the job).
  #
  # `sink` is `Fita::Sink`.
  #
  # `suppress` decides at the moment of sending, and traces may turn on after that, in the middle of it (the app
  # calls `Fita::Tracing.start` right after `init`, while the first fetch of the rules is already going out). That
  # is why the SDK's threads carry the `Transport::SDK_THREAD` mark, and the tracing package drops any span created
  # in one of them.
  module Bridge
    class << self
      attr_accessor :tracing, :sink

      # Calls the tracing package without ever letting a defect in it reach the app. `nil` without traces.
      def traced
        t = tracing
        return nil if NilClass === t # `tracing` can be any object, even one that raises on `nil?`

        yield t
      rescue *Guard::INTERNAL
        nil
      end

      # Runs the block inside the tracing package's `around_request`, `around_job` or `suppress`. A defect in it
      # before calling the block does not reach the app: the block runs without the trace, and only once. An error
      # in the block, however, goes on to the caller.
      def around(name, *args, **options)
        t = tracing
        return yield if NilClass === t

        ran = false
        begin
          t.__send__(name, *args, **options) do
            ran = true
            yield
          end
        rescue *Guard::INTERNAL
          raise if ran

          yield
        end
      end
    end
  end
end
