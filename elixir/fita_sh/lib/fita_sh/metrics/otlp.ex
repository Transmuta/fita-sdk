defmodule FitaSh.Metrics.Otlp do
  @moduledoc """
  The metric points in OTLP as JSON (`POST /v1/metrics`), which Fita reads. The sum and the histogram go
  as a delta (`aggregationTemporality` 1), with the start and the end of the period.
  """

  alias FitaSh.Metrics

  # OTLP's "delta"
  @delta 1

  @doc "The points in OTLP (the `metrics` of a `scopeMetrics`), grouped by name, with the sum as a delta."
  @spec metrics([Metrics.point()], integer(), integer()) :: [map()]
  def metrics(points, started, ended) do
    started = Integer.to_string(started)
    ended = Integer.to_string(ended)

    for {name, [%{kind: kind, unit: unit} | _] = list} <- Enum.group_by(points, & &1.name) do
      data = Enum.map(list, &data_point(&1, started, ended))
      metric = if unit == "", do: %{"name" => name}, else: %{"name" => name, "unit" => unit}

      case kind do
        :gauge ->
          Map.put(metric, "gauge", %{"dataPoints" => data})

        :counter ->
          Map.put(metric, "sum", %{
            "aggregationTemporality" => @delta,
            "isMonotonic" => true,
            "dataPoints" => data
          })

        :histogram ->
          Map.put(metric, "histogram", %{"aggregationTemporality" => @delta, "dataPoints" => data})
      end
    end
  end

  defp data_point(point, started, ended) do
    base = %{"attributes" => attributes(point.labels), "timeUnixNano" => ended}

    case point.kind do
      :gauge ->
        Map.put(base, "asDouble", point.value)

      :counter ->
        Map.merge(base, %{"startTimeUnixNano" => started, "asDouble" => point.value})

      :histogram ->
        Map.merge(base, %{
          "startTimeUnixNano" => started,
          "count" => point.count,
          "sum" => point.value,
          "bucketCounts" => point.counts,
          "explicitBounds" => point.bounds
        })
    end
  end

  @doc "Pairs of texts in the format of OTLP attributes."
  @spec attributes([{String.t(), String.t()}]) :: [map()]
  def attributes(pairs),
    do: for({key, value} <- pairs, do: %{"key" => key, "value" => %{"stringValue" => value}})
end
