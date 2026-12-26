# frozen_string_literal: true

module Fita
  module Tracing
    # Fita's processor, which the app adds to its own OpenTelemetry:
    #
    #   OpenTelemetry::SDK.configure do |c|
    #     c.add_span_processor(Fita::Tracing.processor)
    #   end
    #
    # Converts each span that ends to OTLP in JSON and hands it to the main package, which sends it through the same queue,
    # key and redaction, without a second network path. Before `Fita.init`, it keeps up to 2,000. It also keeps the root
    # span of each trace in this process (the request), to put the user and the variant on it.
    #
    # A trace that was not sampled (Fita's `Sampler` records all of them) is kept until this process's root span ends. The
    # first span with an error decides: the trace goes whole, what was waiting right away and what ends later too. If the
    # root ends without any error, the trace leaves memory without being sent. An error is the `ERROR` status, the
    # `error.type` attribute, the `exception` event or a server span with an HTTP status of 500 or above.
    #
    # The routine nobody is behind (`Fita::Routine`: the health probe, the scrape of the metrics, the static files) is left
    # out, with everything it starts, sampled or not. What was left out is remembered by span id, and never by the trace's: a
    # later request with the same trace id (a `traceparent` anyone can send) is traced as usual.
    #
    # With limits, the same in every language: 1,000 spans per trace, 1,000 traces waiting, 50,000 spans held in total and
    # 60 s of waiting; the decision on the last 10,000 traces is remembered, for spans that end after the root. Past a
    # limit, the trace is decided by what it has seen (one still waiting had no error: it is left out), and the SDK warns
    # once per limit.
    class Processor < OpenTelemetry::SDK::Trace::SpanProcessor
      MAX_WAITING = 2000
      MAX_ROOTS = 10_000
      Limits = Struct.new(:spans_per_trace, :traces, :held_spans, :seconds, keyword_init: true)
      LIMITS = Limits.new(spans_per_trace: 1000, traces: 1000, held_spans: 50_000, seconds: 60.0).freeze
      DECIDED = 10_000
      SUCCESS = OpenTelemetry::SDK::Trace::Export::SUCCESS
      ERROR = OpenTelemetry::Trace::Status::ERROR

      Held = Struct.new(:since, :spans)
      # the routine before `Fita.init`
      ROUTINE = Fita::Routine.new(Fita::Routine::DEFAULT_PATHS, true)

      attr_accessor :enabled
      attr_reader :limits

      # Whether the span had an error: the status, `error.type`, the `exception` event or a 5xx on the server. A 5xx
      # received by a client does not count (only with the error status).
      def self.error?(data)
        return true if data.status&.code == ERROR

        attributes = data.attributes || {}
        return true if attributes.key?("error.type")
        return true if data.events&.any? { |event| event.name == "exception" }
        return false unless data.kind == :server

        code = attributes["http.response.status_code"] || attributes["http.status_code"]
        Integer(code, exception: false).to_i >= 500
      end

      def initialize
        super
        @enabled = true
        @limits = LIMITS
        @total = 0
        @lock = Thread::Mutex.new
        @roots = {}
        @waiting = []
        @own = {}.compare_by_identity
        @locals = {}.compare_by_identity
        @held = {}
        @decided = {}
        @dropped = {}
        @warned = {}
      end

      # The trace's root span in this process, while it has not ended.
      def root(trace_id)
        @lock.synchronize { @roots[trace_id] }
      end

      # Other limits (the test lowers them), and each warning can go out once again.
      def limits=(value)
        @lock.synchronize do
          @limits = value
          @warned.clear
        end
      end

      def on_start(span, parent_context)
        return unless @enabled
        # the SDK's own request, which escaped `untraced` because traces turned on in the middle of it
        return own(span) if Fita::Transport.sdk_thread?

        parent = OpenTelemetry::Trace.current_span(parent_context).context
        local_root = !parent.valid? || parent.remote?
        return drop(span) if routine?(span, local_root ? nil : parent.span_id)
        return if !local_root && span.kind != :server

        trace_id = span.context.trace_id
        @lock.synchronize do
          if local_root
            @locals.clear if @locals.size >= MAX_ROOTS
            @locals[span] = true
          end
          next if @roots.key?(trace_id)

          @roots.clear if @roots.size >= MAX_ROOTS
          @roots[trace_id] = span
        end
      rescue StandardError
        nil
      end

      def on_finish(span)
        return unless @enabled
        return if !@own.empty? && @lock.synchronize { @own.delete(span) }

        ctx = span.context
        return if @dropped.key?(ctx.span_id)

        local_root = @lock.synchronize do
          root = @roots[ctx.trace_id]
          @roots.delete(ctx.trace_id) if root && root.context.span_id == ctx.span_id
          @locals.delete(span)
        end
        data = span.to_span_data
        if ctx.trace_flags.sampled?
          deliver([data])
        else
          batch = hold(data, ctx.trace_id, local_root == true, Processor.error?(data))
          deliver(batch) unless batch.empty?
        end
      rescue StandardError
        nil
      end

      def force_flush(timeout: nil) # rubocop:disable Lint/UnusedMethodArgument -- the signature is OpenTelemetry's
        flush_waiting
        SUCCESS
      end

      def shutdown(timeout: nil) # rubocop:disable Lint/UnusedMethodArgument -- the signature is OpenTelemetry's
        @lock.synchronize do
          @roots.clear
          @locals.clear
          @held.clear
          @decided.clear
          @dropped.clear
          @total = 0
        end
        SUCCESS
      end

      # The spans that were waiting for `Fita.init` enter the queue.
      def flush_waiting
        deliver([]) if !@waiting.empty? && Fita::Bridge.sink
      end

      private

      # Is it the request of the routine, or something it started?
      def routine?(span, parent_id)
        return @dropped.key?(parent_id) if parent_id
        return false unless span.kind == :server

        attributes = span.attributes || {}
        (Fita::Bridge.sink || ROUTINE).ignored?(attributes["http.request.method"] || attributes["http.method"],
                                                attributes["url.path"] || attributes["http.target"])
      end

      def drop(span)
        @lock.synchronize do
          @dropped.shift if @dropped.size >= MAX_ROOTS
          @dropped[span.context.span_id] = true
        end
      end

      # Holds a span of an unsampled trace. Returns what goes now: the whole trace on the first error, the span that ends
      # after the trace was sent, or nothing.
      def hold(data, trace_id, local_root, error)
        now = Fita::Transport.monotonic
        @lock.synchronize do
          decided = @decided[trace_id]
          # a span that ends after the decision follows the trace
          next(decided ? [data] : []) unless decided.nil?

          held = @held[trace_id] || wait(trace_id, now)
          held.spans << data
          @total += 1
          if error
            next decide(trace_id, true)
          elsif local_root
            next decide(trace_id, false)
          elsif held.spans.size > @limits.spans_per_trace
            decide(trace_id, false)
            warn_once("spans", "an unsampled trace went over #{@limits.spans_per_trace} spans before ending: it is " \
                               "left out.")
          end

          if @total > @limits.held_spans
            decide(@held.first[0], false) while @total > @limits.held_spans && !@held.empty?
            warn_once("memory", "more than #{@limits.held_spans} spans held waiting for traces to end: the oldest " \
                                "traces are left out.")
          end
          []
        end
      end

      # The new trace in the wait, after removing what timed out and, when the wait is full, the oldest one.
      def wait(trace_id, now)
        expire(now)
        if @held.size >= @limits.traces
          decide(@held.first[0], false)
          warn_once("held", "more than #{@limits.traces} unsampled traces waiting to end at the same time: the oldest " \
                            "ones are left out.")
        end
        @held[trace_id] = Held.new(now, [])
      end

      # Decides the trace (with the lock held) and returns the spans that were waiting, if it goes.
      def decide(trace_id, keep)
        held = @held.delete(trace_id)
        @total -= held.spans.size if held
        @decided[trace_id] = keep
        @decided.shift if @decided.size > DECIDED
        keep && held ? held.spans : []
      end

      def expire(now)
        until @held.empty?
          trace_id, held = @held.first
          return if held.since > now - @limits.seconds

          decide(trace_id, false)
          warn_once("wait", "an unsampled trace went more than #{@limits.seconds.to_i} s without its root span ending: " \
                            "it is left out.")
        end
      end

      def warn_once(topic, message)
        return if @warned[topic]

        @warned[topic] = true
        sink = Fita::Bridge.sink
        if sink.respond_to?(:warn)
          sink.warn(topic, message)
        else
          $stderr.write("[fita] #{message}\n")
        end
      rescue StandardError
        nil
      end

      def own(span)
        @lock.synchronize do
          @own.clear if @own.size >= MAX_ROOTS
          @own[span] = true
        end
      end

      def deliver(spans)
        sink = Fita::Bridge.sink
        batch = @lock.synchronize do
          if sink.nil?
            @waiting.concat(spans)
            @waiting.shift(@waiting.size - MAX_WAITING) if @waiting.size > MAX_WAITING
            next nil
          end
          taken = @waiting.empty? ? spans : @waiting + spans
          @waiting = []
          taken
        end
        return if batch.nil? || batch.empty?

        r = sink.resource
        resource = {
          "service.name" => r["service"],
          "deployment.environment.name" => r["env"],
          "telemetry.sdk.name" => "fita-sh",
          "telemetry.sdk.language" => "ruby",
          "telemetry.sdk.version" => Fita::VERSION
        }
        resource["service.version"] = r["release"] if r["release"]
        address = ->(attributes) { Outgoing.clean(attributes, sink) }
        sink.send_spans(Otlp.resource_spans(batch, resource, sink.method(:clean), address))
      rescue StandardError
        # traces never take the app down: a span that could not be converted is left out
        nil
      end
    end
  end
end
