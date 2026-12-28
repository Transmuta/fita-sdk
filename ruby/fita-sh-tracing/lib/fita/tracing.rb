# frozen_string_literal: true

# Traces for the Fita SDK, through the app's OpenTelemetry (the `fita-sh-tracing` gem).
#
# With OpenTelemetry already set up in the app, Fita joins it as one more processor:
#
#   require "fita/tracing"
#
#   OpenTelemetry::SDK.configure do |c|
#     c.add_span_processor(Fita::Tracing.processor)
#     c.use "OpenTelemetry::Instrumentation::Net::HTTP" # the instrumentations the app already uses
#   end
#   Fita.init
#
# Without it, `Fita::Tracing.start` sets one up, with Fita's sampling (`sample_rate`, a request with an error always
# whole) and the OpenTelemetry instrumentations the app has installed (ActiveRecord, Net::HTTP, Faraday, Redis,
# Sidekiq…), except the Rack ones, which `Fita::Rack` already covers. In either case, `Fita::Rack` (which the Railtie
# adds in Rails) makes each request a trace, with its logs, errors, user and flags; a job becomes a trace through
# `Fita::Jobs`; and, in Rails, the route names the span and an ActiveRecord query without instrumentation becomes a span
# through ActiveSupport notifications. The spans go out through the main package's queue, key and redaction, and the
# SDK's own requests run outside tracing.

# the package may load twice: the first one stays, with its processor
return if defined?(Fita::Tracing::PREFIX)

require "fita"
require "opentelemetry/sdk"
require_relative "tracing/outgoing"
require_relative "tracing/query_text"
require_relative "tracing/otlp"
require_relative "tracing/sampler"
require_relative "tracing/processor"
require_relative "tracing/link"
require_relative "tracing/server"
require_relative "tracing/notifications"

module Fita
  # The SDK's traces (the comment at the top of the file says how to turn them on).
  module Tracing
    SCOPE = "fita-sh-tracing"
    # The instrumentations `start` does not turn on: the server side is `Fita::Rack`, and they would open a second server
    # span (or depend on Rack).
    OURS = %w[
      OpenTelemetry::Instrumentation::Rack OpenTelemetry::Instrumentation::ActionPack
      OpenTelemetry::Instrumentation::Rails OpenTelemetry::Instrumentation::Sinatra
    ].freeze
    PREFIX = "opentelemetry-instrumentation-"
    NOT_INSTRUMENTATIONS = %w[opentelemetry-instrumentation-base opentelemetry-instrumentation-all].freeze

    # The tracing turned on by `start`. `shutdown` sends the remaining spans and turns it off.
    class Handle
      def initialize(&stop)
        @stop = stop
      end

      def shutdown
        @stop&.call
      rescue StandardError
        nil
      ensure
        @stop = nil
      end
    end

    @lock = Thread::Mutex.new
    @processor = nil
    @started = nil

    class << self
      # Fita's processor (always the same one), for the app's `OpenTelemetry::SDK.configure`. When created, it connects
      # the main package to traces.
      def processor
        made = @lock.synchronize do
          unless @processor
            @processor = Processor.new
            Fita::Bridge.tracing = Link.new(@processor)
          end
          @processor
        end
        Notifications.install
        made
      end

      def processor_if_started
        @processor
      end

      # Turns tracing on for an app that does not have OpenTelemetry yet. `sample_rate` is the fraction of requests that
      # become traces (0.1 = 10%); `FITA_SAMPLE_RATE` and the `sample_rate` of `Fita.init` win over it, and with none of
      # them it is 1. A request with an error goes whole even when it is not sampled. The OpenTelemetry instrumentations
      # installed in the app are turned on too (except with `instrument: false`). If the app has already set up its own
      # OpenTelemetry, Fita joins it, instead of setting up a second one, and the sampling and the instrumentations are
      # still the app's. Calling it again returns the same object.
      def start(sample_rate: nil, instrument: true)
        return @started if @started

        current = OpenTelemetry.tracer_provider
        created = false
        provider =
          if current.is_a?(OpenTelemetry::SDK::Trace::TracerProvider)
            current
          else
            created = true
            OpenTelemetry::SDK::Trace::TracerProvider.new(sampler: Sampler.new(sample_rate)).tap do |made|
              OpenTelemetry.tracer_provider = made
            end
          end
        if OpenTelemetry.propagation.is_a?(OpenTelemetry::Context::Propagation::NoopTextMapPropagator)
          OpenTelemetry.propagation = Propagator.new
        end
        p = processor
        p.enabled = true
        # the app may have added it already: twice, each span would go twice
        provider.add_span_processor(p) unless Array(provider.instance_variable_get(:@span_processors)).include?(p)
        auto_instrument if created && instrument
        @started = Handle.new do
          p.flush_waiting
          p.enabled = false
          @started = nil
        end
      rescue StandardError, ScriptError => e
        begin
          $stderr.write("[fita] traces did not turn on, and the app carries on: #{e.message}\n")
        rescue StandardError
          nil
        end
        Handle.new
      end

      # Fita's tracer in the app's OpenTelemetry, or `nil` without the processor on.
      def tracer
        p = @processor
        return nil if p.nil? || !p.enabled

        OpenTelemetry.tracer_provider.tracer(SCOPE, Fita::VERSION)
      end

      # Is the OpenTelemetry instrumentation with this name installed?
      def instrumented?(name)
        return false if name.nil?
        return true if @instrumented&.key?(name)

        found = OpenTelemetry::Instrumentation.registry.lookup(name)
        return false unless found&.installed?

        (@instrumented ||= {})[name] = true
      rescue StandardError
        false
      end

      # The OpenTelemetry instrumentations the app has installed (the `opentelemetry-instrumentation-*` gems in the
      # bundle), like OpenTelemetry's `use_all`, only for the libraries that are present and without the `OURS` ones. One
      # that does not match the version of the library is silently left out;
      # `OTEL_RUBY_INSTRUMENTATION_<NAME>_ENABLED=false` also turns one off.
      def auto_instrument
        Gem.loaded_specs.each_key do |name|
          next unless name.start_with?(PREFIX) && !NOT_INSTRUMENTATIONS.include?(name)

          begin
            require name
          rescue LoadError, StandardError
            nil
          end
        end
        registry = OpenTelemetry::Instrumentation.registry
        # the registry's list, so as not to ask for the `OURS` ones (the registry would warn that they "failed"); if it
        # ever moves, `install_all` with the `OURS` ones turned off does the same
        known = registry.instance_variable_get(:@instrumentation)
        if known.is_a?(Array)
          registry.install(known.map { |kind| kind.instance.name } - OURS)
        else
          registry.install_all(OURS.to_h { |name| [name, { enabled: false }] })
        end
      rescue StandardError, ScriptError
        nil
      end

      # A job's span (from `Fita::Jobs`), when the OpenTelemetry instrumentation for that library is not installed.
      # `carrier` is the trace of whoever queued it, which the job continues; one that runs right there is already inside.
      def around_job(name:, id: nil, queue: nil, system: nil, instrumentation: nil, carrier: nil)
        tracer = self.tracer
        return yield if tracer.nil? || OpenTelemetry::Common::Utilities.untraced? || instrumented?(instrumentation)

        attrs = { "messaging.operation.type" => "process" }
        attrs["messaging.system"] = system if system
        attrs["messaging.destination.name"] = queue if queue
        attrs["messaging.message.id"] = id if id
        parent = OpenTelemetry::Context.current
        if carrier.is_a?(Hash) && carrier["traceparent"].is_a?(String) && !OpenTelemetry::Trace.current_span.context.valid?
          parent = OpenTelemetry::Trace::Propagation::TraceContext.text_map_propagator.extract(carrier, context: parent)
        end
        span = tracer.start_span(name || "job", with_parent: parent, kind: :consumer, attributes: attrs)
        begin
          OpenTelemetry::Context.with_current(OpenTelemetry::Trace.context_with_span(span, parent_context: parent)) { yield }
        rescue Exception => e # rubocop:disable Lint/RescueException
          Tracing.fail(span, e)
          raise
        ensure
          Tracing.finish(span)
        end
      end

      # The block as a span of its own (`Fita.span`). A thread or a future the block gives back is followed to the end.
      def around_block(name, attributes)
        tracer = self.tracer
        return yield if tracer.nil?

        span = tracer.start_span(name, attributes: plain(attributes))
        begin
          result = OpenTelemetry::Context.with_current(OpenTelemetry::Trace.context_with_span(span)) { yield }
        rescue Exception => e # rubocop:disable Lint/RescueException
          Tracing.fail(span, e) if Fita::Errors.crash?(e)
          raise
        ensure
          if Fita::Following.work?(result)
            Fita::Following.follow(result) do |error|
              Tracing.fail(span, error) if error
              Tracing.finish(span)
            end
          else
            Tracing.finish(span)
          end
        end
        result
      end

      # The attributes a span takes: texts, numbers and booleans.
      def plain(attributes)
        attributes.each_with_object({}) do |(name, value), out|
          value = value.to_s if value.is_a?(Symbol)
          case value
          when String, Integer, Float, true, false then out[Fita::Redact.text_of(name)] = value
          end
        end
      end

      # Marks the span with the error: the `exception` event, without the line of code, and the status.
      def fail(span, error)
        # an error that went up from the request already marked the span when it was sent to Fita (`Fita::Rack` sends it
        # before the error leaves the span): the event does not go twice
        return if span.respond_to?(:status) && span.status&.code == OpenTelemetry::Trace::Status::ERROR &&
                  Fita::Errors.reported_id(error)

        if error.is_a?(Exception)
          span.add_event("exception", attributes: {
                           "exception.type" => Fita::Errors.type_of(error),
                           "exception.message" => Fita::Errors.message_of(error),
                           "exception.stacktrace" => Fita::Errors.stack_text(error)
                         })
        end
        message = error.is_a?(Exception) ? Fita::Errors.message_of(error) : Fita::Redact.text_of(error)
        span.status = OpenTelemetry::Trace::Status.error(message)
      rescue StandardError
        nil
      end

      # Ends the span, if the app has not ended it yet.
      def finish(span)
        span.finish if span.recording?
      rescue StandardError
        nil
      end

      # The HTTP status on the span, which becomes an error from `error_from` up if nobody said otherwise.
      def mark_status(span, code, error_from)
        span.set_attribute("http.response.status_code", code)
        return unless code >= error_from
        return unless span.respond_to?(:status) && span.status.code == OpenTelemetry::Trace::Status::UNSET

        span.status = OpenTelemetry::Trace::Status.error
      end
    end
  end
end
