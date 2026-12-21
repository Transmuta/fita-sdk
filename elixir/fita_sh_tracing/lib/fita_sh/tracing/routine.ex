defmodule FitaSh.Tracing.Routine do
  @moduledoc """
  The traces nobody is behind, left out by default (`trace_routine: true` keeps them):

    * **the health probe and the metrics scrape** (`FitaSh.Routine`, `contract/routine.json`): the request span
      whose path is on the list;
    * **the passes of Oban's plugins** (the Stager, every second on every node, the Cron, the Pruner, the
      Lifeline): `opentelemetry_oban` opens one root span per pass (`Elixir.Oban.Stager process`, with the
      `oban.plugin` attribute), about 4,000 traces an hour in an app with one node at rest, which spent the plan's
      quota. The job itself (`<Worker> process`) stays;
    * **a query with no request or job behind it**: the root span of a database client, as `opentelemetry_ecto`
      makes it for the queries of the processes in the background (Oban looking at its queue, a dashboard
      counting jobs).

  The decision is the root span's, taken when it starts, by its name, kind and attributes; every span of that
  trace follows (the queries inside the plugin's pass, the call the probe makes), sampled or not, the error
  included. The traces decided here are remembered by id, up to 10,000; past that, the oldest are forgotten all
  at once, and a span of one of them that ends later would go alone.
  """

  import FitaSh.Tracing.SpanRecord, only: [span: 1]

  alias FitaSh.{Client, Routine}
  alias FitaSh.Tracing.SpanRecord

  @path [{"url.path", :"url.path"}, {"http.target", :"http.target"}]
  @plugin [{"oban.plugin", :"oban.plugin"}]
  @query [
    {"db.system", :"db.system"},
    {"db.system.name", :"db.system.name"},
    {"db.statement", :"db.statement"},
    {"db.query.text", :"db.query.text"}
  ]

  @table :fita_sh_tracing_routine
  @max 10_000

  @doc "The tables of this module: `{name, type}`."
  def tables, do: [{@table, :set}]

  @doc "Whether the span that starts belongs to a routine trace (and, if it is the root, marks the trace)."
  @spec start?(tuple()) :: boolean()
  def start?(span(trace_id: trace_id) = span) do
    cond do
      :ets.member(@table, trace_id) ->
        true

      routine?(span, settings()) ->
        if :ets.info(@table, :size) >= @max, do: :ets.delete_all_objects(@table)
        :ets.insert(@table, {trace_id})
        true

      true ->
        false
    end
  end

  @doc "Whether the span that ended belongs to a routine trace."
  @spec ended?(tuple()) :: boolean()
  def ended?(span(trace_id: trace_id)), do: :ets.member(@table, trace_id)

  defp settings do
    case Client.config() do
      %{trace_routine: true} -> :keep
      %{ignore_paths: paths} -> paths
      _before_init -> Routine.default_paths()
    end
  end

  defp routine?(_span, :keep), do: false

  defp routine?(span, paths) do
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
        Routine.ignored?(attribute(attributes, @path), paths)

      no_parent ->
        plugin?(name, attributes) or (kind == :client and query?(attributes))

      true ->
        false
    end
  end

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
