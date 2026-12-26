defmodule FitaSh.Tracing.SpanRecord do
  @moduledoc """
  The span as OpenTelemetry hands it to a processor: the Erlang records (from the public file of each of
  its packages) and the reading of the attributes and events, which it keeps in a format of its own.
  """

  require Record

  @sdk "opentelemetry/include/otel_span.hrl"
  @api "opentelemetry_api/include/opentelemetry.hrl"

  Record.defrecord(:span, Record.extract(:span, from_lib: @sdk))
  Record.defrecord(:event, Record.extract(:event, from_lib: @sdk))
  Record.defrecord(:status, Record.extract(:status, from_lib: @api))

  Record.defrecord(
    :scope,
    :instrumentation_scope,
    Record.extract(:instrumentation_scope, from_lib: @api)
  )

  Record.defrecord(:span_ctx, Record.extract(:span_ctx, from_lib: @api))

  @doc "Is the span with this context sampled?"
  @spec sampled?(tuple()) :: boolean()
  def sampled?(ctx), do: Bitwise.band(span_ctx(ctx, :trace_flags), 1) == 1

  @doc "The attributes in a map. What can't be read becomes an empty map: the span goes without them."
  @spec attributes(term()) :: map()
  def attributes(attributes) when is_map(attributes), do: attributes

  def attributes(attributes) do
    :otel_attributes.map(attributes)
  catch
    _kind, _reason -> %{}
  end

  @doc "The events in a list. As with the attributes, what can't be read is left out."
  @spec events(term()) :: [tuple()]
  def events(events) do
    :otel_events.list(events)
  catch
    _kind, _reason -> []
  end
end
