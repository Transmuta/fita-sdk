defmodule FitaSh.Tracing.Routine do
  @moduledoc """
  The traces nobody is behind, left out by default (`trace_routine: true` keeps them):

    * **the health probe and the metrics scrape** (`FitaSh.Routine`, `contract/routine.json`): the request span
      whose path is on the list. **A static file** (`contract/static-assets.json`) stays out too, by its own
      option (`ignore_static_assets: false` keeps it);
    * **the passes of Oban's plugins** (the Stager, every second on every node, the Cron, the Pruner, the
      Lifeline): `opentelemetry_oban` opens one root span per pass (`Elixir.Oban.Stager process`, with the
      `oban.plugin` attribute), about 4,000 traces an hour in an app with one node at rest, which spent the plan's
      quota. The job itself (`<Worker> process`) stays;
    * **a query with no request or job behind it**: the root span of a database client, as `opentelemetry_ecto`
      makes it for the queries of the processes in the background (Oban looking at its queue, a dashboard
      counting jobs).

  The decision is the root span's, taken when it starts, by its name, kind and attributes; what it starts follows
  (the queries inside the plugin's pass, the call the probe makes, which may continue the trace elsewhere), by the
  parent's span id, sampled or not, the error included. The spans left out are remembered up to 50,000; past
  that, they are forgotten all at once, and a span of one of them that ends later would go alone.
  """

  import FitaSh.Tracing.SpanRecord, only: [span: 1]

  alias FitaSh.{Bridge, Client}
  alias FitaSh.Tracing.SpanRecord

  @method [
    {"http.request.method", :"http.request.method"},
    {"http.method", :"http.method"}
  ]
  @path [{"url.path", :"url.path"}, {"http.target", :"http.target"}]
  @plugin [{"oban.plugin", :"oban.plugin"}]
  @query [
    {"db.system", :"db.system"},
    {"db.system.name", :"db.system.name"},
    {"db.statement", :"db.statement"},
    {"db.query.text", :"db.query.text"}
  ]

  @table :fita_sh_tracing_routine
  @max 50_000

  @doc "The tables of this module: `{name, type}`."
  def tables, do: [{@table, :set}]

  @doc """
  Whether the span that starts is routine: a root that is the routine, or the child of a span left out. The
  decision follows the descendants by span id, and never the trace id alone: a later request that reuses the same
  trace id from outside (a `traceparent` anyone can send) is traced as usual.
  """
  @spec start?(tuple()) :: boolean()
  def start?(span(span_id: span_id, parent_span_id: parent) = span) do
    if (parent not in [nil, :undefined] and :ets.member(@table, parent)) or
         routine?(span),
       do: drop(span_id),
       else: false
  end

  @doc "Whether the span that ended was left out when it started."
  @spec ended?(tuple()) :: boolean()
  def ended?(span(span_id: span_id)), do: left_out?(span_id)

  @doc "Whether the span with this id is left out."
  @spec left_out?(non_neg_integer()) :: boolean()
  def left_out?(span_id), do: :ets.member(@table, span_id)

  defp drop(span_id) do
    if :ets.info(@table, :size) >= @max, do: :ets.delete_all_objects(@table)
    :ets.insert(@table, {span_id})
    true
  end

  defp routine?(span) do
    span(
      parent_span_id: parent,
      parent_span_is_remote: remote,
      kind: kind,
      name: name,
      attributes: attributes
    ) = span

    no_parent = parent in [nil, :undefined]
    attributes = SpanRecord.attributes(attributes)

    cond do
      kind == :server and (no_parent or remote == true) ->
        Bridge.left_out?(attribute(attributes, @method), attribute(attributes, @path))

      no_parent and not keep?() ->
        plugin?(name, attributes) or (kind == :client and query?(attributes))

      true ->
        false
    end
  end

  defp keep?, do: match?(%{trace_routine: true}, Client.config())

  defp plugin?(name, attributes) do
    attribute(attributes, @plugin) != nil or
      case to_string(name) do
        "Elixir.Oban." <> rest -> String.ends_with?(rest, " process")
        _other -> false
      end
  end

  defp query?(attributes),
    do: attribute(attributes, @query) != nil

  # each name as text and as atom: the instrumentations write it either way
  defp attribute(attributes, names) do
    Enum.find_value(names, fn {text, atom} ->
      Map.get(attributes, text) || Map.get(attributes, atom)
    end)
  end
end
