# frozen_string_literal: true

module Fita
  # Where traces are delivered (`Fita::Bridge.sink`): `fita-sh-tracing` converts the spans and sends them through here,
  # with the same key, the same redaction and the same queue.
  class Sink
    def initialize(config, lanes, guard)
      @config = config
      @lanes = lanes
      @guard = guard
    end

    # Puts the spans in the queue, as OTLP in JSON (a `resourceSpans`).
    def send_spans(resource_spans)
      return if @lanes.closed? || @lanes.dry? { "trace" }

      @lanes["traces"].push(Errors.dumps(resource_spans), 1)
    end

    # The attributes already without what cannot leave.
    def clean(attributes)
      Redact.redact(attributes, @config.policy)
    end

    # Who is sending the spans.
    def resource
      { "service" => @config.service, "env" => @config.env, "release" => @config.release }
    end

    # The sampled fraction from `Fita.init` (or from `FITA_SAMPLE_RATE`), or `nil` when neither of them says: then the one
    # from `Fita::Tracing.start` applies, or 1.
    def sample_rate
      @config.sample_rate
    end

    # Is the request (its method and its path) left out of the traces?
    def ignored?(method, path)
      @config.routine.ignored?(method, path)
    end

    # The address of an outgoing request, without what can be a secret in its path; the query stays, and is redacted by
    # name.
    def clean_url(url)
      url = Redact.utf8(url)
      clean = Address.clean(url, full_paths: @config.full_paths)
      clean.empty? ? clean : "#{clean}#{url[/\?[^#]*/]}"
    end

    # The same, for the path alone.
    def clean_path(path, host)
      path = Redact.utf8(path)
      bare = path[/\A[^?#]*/]
      "#{Address.clean_path(bare, host, full_paths: @config.full_paths)}#{path[/\?[^#]*/]}"
    end

    # Does the `traceparent` go to this URL (`trace_propagation_targets`)?
    def target?(url)
      Targets.include?(url, @config.propagation_targets)
    end

    # A warning from the tracing package, through the same path (once per minute per topic).
    def warn(topic, message)
      @guard.notify("tracing:#{topic}", message)
    end
  end
end
