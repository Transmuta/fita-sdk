defmodule FitaSh.TelemetryMetrics do
  @moduledoc """
  The metrics the app already declares with `Telemetry.Metrics` go to Fita, with no collector in between. Every
  Phoenix app has them in `MyAppWeb.Telemetry.metrics/0` (the queue, the rate limit, the database pool, its own
  business numbers), and until now they only reached whoever scraped a Prometheus endpoint. In the app's
  supervision tree, next to the `:telemetry_poller` that measures them:

      children = [
        {:telemetry_poller, measurements: periodic_measurements(), period: 10_000},
        {FitaSh.TelemetryMetrics, metrics: metrics()}
      ]

  Each kind becomes the one of `FitaSh.metric/4`, adding up in the process and going out once a minute:

  | `Telemetry.Metrics` | Fita |
  |---|---|
  | `counter` | a counter, one per event |
  | `sum` | a counter with the measurement (zero and up) |
  | `last_value` | a gauge, the last value of the minute |
  | `summary`, `distribution` | a histogram, for the p95 |

  The name is the metric's, with dots (`shop.queue.depth`). The tags are the labels, after `keep` (or `drop`) and
  `tag_values`, as the app wrote them. Time goes in seconds (`unit: {:native, :millisecond}` arrives as
  `0.084 s`), so that every duration uses the same buckets as the request duration; bytes go as `By`.

  The handler runs in the process that emits the event: an event without the measurement, or a definition that
  breaks, is left out with a warning, and the app carries on. It counts as the app's metrics: it goes out with
  `metrics: :all` or `:app`, and with `:off`, nothing goes. This package doesn't depend on `Telemetry.Metrics`: the
  definitions are read by their shape.
  """

  use GenServer

  alias FitaSh.{Guard, Metrics}

  # :telemetry is the app's: it is only reached when the app starts this module
  @compile {:no_warn_undefined, :telemetry}

  @kinds %{
    Telemetry.Metrics.Counter => :counter,
    Telemetry.Metrics.Sum => :sum,
    Telemetry.Metrics.LastValue => :last_value,
    Telemetry.Metrics.Summary => :histogram,
    Telemetry.Metrics.Distribution => :histogram
  }

  # the time units of Telemetry.Metrics, to seconds; and the byte ones, to bytes
  @seconds %{second: 1, millisecond: 1.0e-3, microsecond: 1.0e-6, nanosecond: 1.0e-9}
  @bytes %{byte: 1, kilobyte: 1_000, megabyte: 1_000_000}

  @doc "Starts the reporter with `metrics:`, the list of `Telemetry.Metrics` definitions."
  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  # It sits in the app's supervision tree: a list it can't read is a warning, and never an app that doesn't boot.
  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    {:ok, attach(opts)}
  catch
    kind, reason ->
      Guard.failed(:telemetry_metrics, "when reading the metrics", kind, reason)
      {:ok, []}
  end

  defp attach(opts) do
    metrics = Keyword.get(opts, :metrics, [])

    metrics =
      if is_list(metrics), do: Enum.filter(metrics, &Map.has_key?(@kinds, kind(&1))), else: []

    for {event, list} <- Enum.group_by(metrics, & &1.event_name) do
      id = {__MODULE__, event, self()}
      :ok = :telemetry.attach(id, event, &__MODULE__.handle_event/4, list)
      id
    end
  end

  @impl true
  def terminate(_reason, ids) do
    Enum.each(ids, &:telemetry.detach/1)
  end

  defp kind(%{__struct__: struct}), do: struct
  defp kind(_other), do: nil

  @doc false
  def handle_event(_event, measurements, metadata, metrics) do
    with %{} = running <- Metrics.running() do
      Enum.each(metrics, &record(running, &1, measurements, metadata))
    end

    :ok
  end

  defp record(running, metric, measurements, metadata) do
    with true <- keep?(metric, metadata, measurements),
         value when is_number(value) <- value(metric, measurements, metadata) do
      {value, unit} = unit(value, metric.unit)
      labels = metric.tag_values.(metadata) |> Map.take(metric.tags)
      {type, value} = type(@kinds[kind(metric)], value)
      opts = if unit, do: [type: type, unit: unit], else: [type: type]
      Metrics.record(running, Enum.join(metric.name, "."), value, labels, opts)
    end
  catch
    kind, reason ->
      Guard.failed(:telemetry_metrics, "in the metric #{inspect(metric.name)}", kind, reason)
  end

  defp keep?(%{keep: nil}, _metadata, _measurements), do: true
  defp keep?(%{keep: keep}, metadata, _measurements) when is_function(keep, 1), do: keep.(metadata)

  defp keep?(%{keep: keep}, metadata, measurements) when is_function(keep, 2),
    do: keep.(metadata, measurements)

  defp keep?(_metric, _metadata, _measurements), do: true

  defp value(%{__struct__: Telemetry.Metrics.Counter}, _measurements, _metadata), do: 1

  defp value(%{measurement: fun}, measurements, metadata) when is_function(fun, 2),
    do: fun.(measurements, metadata)

  defp value(%{measurement: fun}, measurements, _metadata) when is_function(fun, 1),
    do: fun.(measurements)

  defp value(%{measurement: key}, measurements, _metadata), do: measurements[key]

  defp type(:counter, value), do: {:counter, value}
  defp type(:sum, value), do: {:counter, value}
  defp type(:last_value, value), do: {:gauge, value}
  defp type(:histogram, value), do: {:histogram, value}

  defp unit(value, unit) when is_map_key(@seconds, unit), do: {value * @seconds[unit], "s"}
  defp unit(value, unit) when is_map_key(@bytes, unit), do: {value * @bytes[unit], "By"}
  defp unit(value, :unit), do: {value, nil}
  defp unit(value, unit) when is_atom(unit), do: {value, Atom.to_string(unit)}
  defp unit(value, _unit), do: {value, nil}
end
