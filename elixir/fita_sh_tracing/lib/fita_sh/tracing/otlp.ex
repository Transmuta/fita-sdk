defmodule FitaSh.Tracing.Otlp do
  @moduledoc """
  OpenTelemetry's spans in OTLP as JSON (`POST /v1/traces`), which Fita reads: the ids in hexadecimal, the
  times in nanoseconds (as text, because they go past JSON's integer), the span kind in OTLP's numbering
  (`internal` 1, `server` 2, `client` 3, `producer` 4, `consumer` 5), the status (`unset` 0, `ok` 1,
  `error` 2) and the attributes with the type of each value.

  The span name, the attributes, the events and the status message go through the main package's
  redaction before becoming OTLP. The address of a call the app makes also loses what can be a secret in its
  path (`contract/breadcrumbs.json`), whoever made the span: a `?token=` in the URL, a CPF in an error message, a credential in an
  attribute with a secret's name go out as `[redacted]`, as in the logs. Before all that, the values in a database's
  query become `?` (`FitaSh.Tracing.QueryText`).
  """

  import FitaSh.Tracing.SpanRecord,
    only: [span: 1, event: 1, scope: 1, status: 1]

  alias FitaSh.Bridge
  alias FitaSh.Tracing.{QueryText, SpanRecord}

  @kinds %{internal: 1, server: 2, client: 3, producer: 4, consumer: 5}
  @status %{unset: 0, ok: 1, error: 2}

  @type clean :: (map() -> map())

  @doc """
  A `resourceSpans` with the spans, grouped by instrumentation scope. Each span comes as
  `{span, extra attributes}` (the ones the SDK put on the root span of the request).
  """
  @spec resource_spans([{tuple(), map()}], map(), clean()) :: map()
  def resource_spans(spans, resource, clean) do
    scopes =
      spans
      |> Enum.group_by(fn {s, _extra} -> scope_of(s) end)
      |> Enum.map(fn {{name, version}, spans} ->
        scope = if version, do: %{"name" => name, "version" => version}, else: %{"name" => name}
        %{"scope" => scope, "spans" => Enum.map(spans, &span_json(&1, clean))}
      end)

    %{"resource" => %{"attributes" => attributes(resource, clean)}, "scopeSpans" => scopes}
  end

  defp scope_of(span(instrumentation_scope: scope(name: name, version: version))),
    do: {text(name), if(version in [nil, :undefined, ""], do: nil, else: text(version))}

  defp scope_of(_span), do: {"", nil}

  defp span_json({s, extra}, clean) do
    span(
      trace_id: trace_id,
      span_id: span_id,
      parent_span_id: parent,
      name: name,
      kind: kind,
      start_time: start_time,
      end_time: end_time,
      attributes: attrs,
      events: events,
      status: status
    ) = s

    attrs = Map.new(SpanRecord.attributes(attrs), fn {name, value} -> {text(name), value} end)
    {name, attrs} = QueryText.hide_span(text(name), attrs)

    out = %{
      "traceId" => hex(trace_id, 32),
      "spanId" => hex(span_id, 16),
      "name" => clean_text(name, clean),
      "kind" => Map.get(@kinds, kind, 1),
      "startTimeUnixNano" => nanos(start_time),
      "endTimeUnixNano" => nanos(end_time || start_time),
      "attributes" => attrs |> address(kind) |> Map.merge(extra) |> attributes(clean),
      "events" => Enum.map(SpanRecord.events(events), &event_json(&1, clean)),
      "status" => status_json(status, clean)
    }

    if is_integer(parent) and parent != 0,
      do: Map.put(out, "parentSpanId", hex(parent, 16)),
      else: out
  end

  defp event_json(event(system_time_native: time, name: name, attributes: attrs), clean) do
    %{
      "timeUnixNano" => nanos(time),
      "name" => clean_text(name, clean),
      "attributes" => attributes(SpanRecord.attributes(attrs), clean)
    }
  end

  defp status_json(status(code: code, message: message), clean) when message not in [nil, ""] do
    %{"code" => Map.get(@status, code, 0), "message" => clean_text(message, clean)}
  end

  defp status_json(status(code: code), _clean), do: %{"code" => Map.get(@status, code, 0)}
  defp status_json(_none, _clean), do: %{"code" => 0}

  # ----- the address of an outgoing call -----

  @full ["url.full", "http.url"]
  @path ["url.path", "http.target"]
  @host ["server.address", "net.peer.name", "http.host"]

  defp address(attributes, :client) do
    full = first(attributes, @full)
    host = first(attributes, @host) || (full && URI.parse(full).host) || ""

    attributes
    |> clean_each(@full, &without_secret(&1, fn url -> Bridge.clean_url(url) end))
    |> clean_each(@path, &without_secret(&1, fn path -> Bridge.clean_path(host, path) end))
  end

  defp address(attributes, _kind), do: attributes

  defp first(attributes, names),
    do: Enum.find_value(names, &if(is_binary(attributes[&1]), do: attributes[&1]))

  defp clean_each(attributes, names, fun) do
    Enum.reduce(names, attributes, fn name, attributes ->
      if is_binary(attributes[name]),
        do: Map.update!(attributes, name, fun),
        else: attributes
    end)
  end

  # the query stays, and the redaction hides the parameters with a secret's name
  defp without_secret(address, clean) do
    case address |> String.split("#", parts: 2) |> hd() |> String.split("?", parts: 2) do
      [base, query] -> clean.(base) <> "?" <> query
      [base] -> clean.(base)
    end
  end

  @doc "The attributes in OTLP's format, after the redaction."
  @spec attributes(map(), clean()) :: [map()]
  def attributes(input, clean) do
    input
    |> Map.new(fn {k, v} -> {text(k), plain(v)} end)
    |> clean.()
    |> Enum.sort()
    |> Enum.flat_map(fn {key, raw} ->
      case value(raw) do
        nil -> []
        v -> [%{"key" => key, "value" => v}]
      end
    end)
  end

  defp plain(v) when is_atom(v) and v not in [nil, true, false], do: Atom.to_string(v)
  defp plain(v), do: v

  defp value(v) when is_binary(v), do: %{"stringValue" => v}
  defp value(v) when is_boolean(v), do: %{"boolValue" => v}
  defp value(v) when is_integer(v), do: %{"intValue" => Integer.to_string(v)}
  defp value(v) when is_float(v), do: %{"doubleValue" => v}

  defp value(v) when is_list(v),
    do: %{"arrayValue" => %{"values" => v |> Enum.map(&value/1) |> Enum.reject(&is_nil/1)}}

  defp value(nil), do: nil
  defp value(v), do: %{"stringValue" => inspect(v, limit: 20)}

  defp nanos(time) when is_integer(time),
    do: Integer.to_string(:opentelemetry.timestamp_to_nano(time))

  defp nanos(_none), do: "0"

  defp hex(id, size) when is_integer(id),
    do: id |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(size, "0")

  defp hex(_none, size), do: String.duplicate("0", size)

  # the span's name and the event's are the app's text, like the status message
  defp clean_text(value, clean), do: text(clean.(%{"m" => text(value)})["m"])

  defp text(value) when is_binary(value), do: value
  defp text(value) when is_atom(value), do: Atom.to_string(value)
  defp text(value), do: to_string(value)
end
