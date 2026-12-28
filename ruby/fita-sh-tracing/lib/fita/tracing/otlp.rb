# frozen_string_literal: true

module Fita
  module Tracing
    # The span as OTLP in JSON (`POST /v1/traces`): ids in hexadecimal, times in nanoseconds (as text, because they do not
    # fit in a JSON integer), the span kind and the status in OTLP's numbering (OpenTelemetry Ruby's is different) and
    # attributes with the type of each value. Names, attributes and the status message have already gone through the main
    # package's redaction.
    module Otlp
      KINDS = { internal: 1, server: 2, client: 3, producer: 4, consumer: 5 }.freeze
      INVALID_SPAN_ID = ("\0" * 8).b.freeze

      module_function

      # The value with its type, or `nil` for what OTLP does not have.
      def value(v)
        case v
        when String then { "stringValue" => v }
        when true, false then { "boolValue" => v }
        when Integer then { "intValue" => v.to_s }
        when Float then v.finite? ? { "doubleValue" => v } : nil
        when Array then { "arrayValue" => { "values" => v.filter_map { |item| value(item) } } }
        end
      end

      def attributes(source, clean)
        clean.call((source || {}).to_h.transform_keys(&:to_s)).filter_map do |key, raw|
          typed = value(raw)
          { "key" => key, "value" => typed } if typed
        end
      end

      # The stack that OpenTelemetry Ruby's `record_exception` writes comes from `full_message`, which carries the line of
      # code that `error_highlight` points to. What stays is the first line (the file, the message and the class) and the
      # frames (`from file:line`), without the code.
      def scrub_stacktrace(text)
        lines = text.to_s.lines(chomp: true)
        ([lines.first] + lines.drop(1).grep(/\A\s*from /)).compact.join("\n")
      end

      def event_attributes(event)
        attrs = (event.attributes || {}).to_h
        return attrs unless event.name == "exception"

        said = attrs["exception.message"]
        attrs = attrs.merge("exception.message" => Fita::ErrorDetails.without_rows_text(said)) if said.is_a?(String)
        return attrs unless attrs.key?("exception.stacktrace")

        attrs.merge("exception.stacktrace" => scrub_stacktrace(attrs["exception.stacktrace"]))
      end

      # A loose text with the same redaction: some instrumentations put the URL in the span name.
      def text(value, clean)
        clean.call({ "m" => value.to_s })["m"].to_s
      end

      def status(s, clean)
        code = case s&.code
               when OpenTelemetry::Trace::Status::OK then 1
               when OpenTelemetry::Trace::Status::ERROR then 2
               else 0
               end
        out = { "code" => code }
        description = s&.description.to_s
        out["message"] = text(description, clean) unless description.empty?
        out
      end

      # One span. `address` cleans the address of the app's outgoing calls.
      def span(s, clean, address)
        # before the redaction and its cut, which would take away the quote that ends a value
        name, attributes = QueryText.hide_span(s.name.to_s, s.attributes || {})
        attributes = address.call(attributes) if s.kind == :client
        out = {
          "traceId" => s.trace_id.unpack1("H*"),
          "spanId" => s.span_id.unpack1("H*"),
          "name" => text(name, clean),
          "kind" => KINDS.fetch(s.kind, 1),
          "startTimeUnixNano" => s.start_timestamp.to_i.to_s,
          "endTimeUnixNano" => (s.end_timestamp || s.start_timestamp).to_i.to_s,
          "attributes" => attributes(attributes, clean),
          "events" => (s.events || []).map do |e|
            { "timeUnixNano" => e.timestamp.to_i.to_s, "name" => text(e.name, clean),
              "attributes" => attributes(event_attributes(e), clean) }
          end,
          "status" => status(s.status, clean)
        }
        parent = s.parent_span_id
        out["parentSpanId"] = parent.unpack1("H*") if parent && parent.b != INVALID_SPAN_ID
        out
      end

      # One `resourceSpans` with the spans, grouped by instrumentation scope.
      def resource_spans(spans, resource, clean, address)
        scopes = {}
        spans.each do |s|
          scope = s.instrumentation_scope
          name = scope&.name.to_s
          version = scope&.version
          entry = scopes["#{name}@#{version}"] ||= {
            "scope" => version.to_s.empty? ? { "name" => name } : { "name" => name, "version" => version },
            "spans" => []
          }
          entry["spans"] << span(s, clean, address)
        end
        { "resource" => { "attributes" => attributes(resource, clean) }, "scopeSpans" => scopes.values }
      end
    end
  end
end
