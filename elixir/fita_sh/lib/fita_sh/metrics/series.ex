defmodule FitaSh.Metrics.Series do
  @moduledoc """
  The names and the series the app has already used, within the limits. It lives in the aggregator's
  `index` table (`FitaSh.Metrics`), and the caller is the app's process: each slot is reserved by an
  atomic counter before the series exists, and two processes creating the same one end up with only one.

  Beyond the limit, the counter and the histogram add up in a single series (`otel.metric.overflow`), and
  a new gauge is left out: adding the last value of different series means nothing.
  """

  alias FitaSh.{Guard, Metrics, Text}

  @type labels :: [{String.t(), String.t()}]

  @overflow [{"otel.metric.overflow", "true"}]
  @max_unit 63

  @doc "The start of the series count, when creating the aggregator."
  @spec start(:ets.table()) :: true
  def start(index), do: :ets.insert(index, {:known_since, now()})

  @doc """
  The series of these labels: `{id, kind, labels}`, or `:out` for what is left out. The kind is the one of
  the first call of the name, and the labels can come back replaced by those of the over-the-limit series.
  """
  @spec find(Metrics.t(), String.t(), labels(), Metrics.kind() | nil) ::
          {integer(), Metrics.kind(), labels()} | :out
  def find(m, name, labels, kind) do
    with known when known != :out <- define(m, name, kind) do
      case :ets.lookup_element(m.index, {:series, name, labels}, 2, nil) do
        nil -> new_series(m, name, labels, known)
        id -> {id, known, labels}
      end
    end
  end

  defp define(m, name, kind) do
    case :ets.lookup_element(m.index, {:metric, name}, 2, nil) do
      nil ->
        if reserve(m, :names, m.limits.names) do
          # two processes creating the same name: the first one stands, and the other gives the slot back
          if not :ets.insert_new(m.index, {{:metric, name}, kind || :gauge, ""}),
            do: release(m, :names)

          :ets.lookup_element(m.index, {:metric, name}, 2)
        else
          Guard.warn(
            "metric:names",
            ~s(more than #{m.limits.names} metric names in this app: "#{String.slice(name, 0, 60)}" wasn't sent. What changes on every call can't go in the name.)
          )

          :out
        end

      known ->
        known
    end
  end

  defp new_series(m, name, labels, kind) when labels in [[], @overflow],
    do: {insert_series(m, name, labels) || series_id(m, name, labels), kind, labels}

  defp new_series(m, name, labels, kind) do
    of_metric = {:count, name}

    cond do
      not reserve(m, of_metric, m.limits.series_per_metric) ->
        too_many(m, name, labels, kind)

      not reserve(m, :known, m.limits.series) ->
        release(m, of_metric)
        too_many(m, name, labels, kind)

      id = insert_series(m, name, labels) ->
        {id, kind, labels}

      true ->
        release(m, of_metric)
        release(m, :known)
        {series_id(m, name, labels), kind, labels}
    end
  end

  defp insert_series(m, name, labels) do
    id = :erlang.unique_integer()
    if :ets.insert_new(m.index, {{:series, name, labels}, id}), do: id
  end

  # the day's count may have just started over, and taken the series with it: a new id will do
  defp series_id(m, name, labels),
    do: :ets.lookup_element(m.index, {:series, name, labels}, 2, nil) || :erlang.unique_integer()

  defp too_many(m, name, labels, kind) do
    case :ets.lookup_element(m.index, {:series, name, labels}, 2, nil) do
      nil ->
        fate =
          if kind == :gauge,
            do: "the new ones aren't sent",
            else: "the new ones add up in a single row"

        Guard.warn(
          "metric:series:#{name}",
          ~s(the metric "#{name}" went over the limit of label combinations in this app: #{fate}. Remove the label that changes on every request.)
        )

        if kind == :gauge, do: :out, else: find(m, name, @overflow, kind)

      # another process got the last slot, for this same series
      id ->
        {id, kind, labels}
    end
  end

  defp reserve(m, counter, limit) do
    if :ets.update_counter(m.index, counter, {2, 1}, {counter, 0}) > limit do
      release(m, counter)
      false
    else
      true
    end
  end

  defp release(m, counter), do: :ets.update_counter(m.index, counter, {2, -1}, {counter, 0})

  @doc "The unit of the name: that of the first call to say it. Without `asked`, it only reads it."
  @spec unit(Metrics.t(), String.t(), String.t() | nil) :: String.t()
  def unit(m, name, asked \\ nil) do
    case :ets.lookup_element(m.index, {:metric, name}, 3, "") do
      "" when asked != nil ->
        unit = asked |> Text.valid() |> String.slice(0, @max_unit)
        :ets.update_element(m.index, {:metric, name}, {3, unit})
        unit

      unit ->
        unit
    end
  end

  @doc """
  The count of the known series starts over every day: an app that had a wrong label yesterday and fixed
  it doesn't stay at the limit forever.
  """
  @spec forget(Metrics.t()) :: :ok
  def forget(m) do
    if now() - :ets.lookup_element(m.index, :known_since, 2) >= m.limits.forget do
      :ets.insert(m.index, [{:known_since, now()}, {:known, 0}])
      :ets.match_delete(m.index, {{:count, :_}, :_})
      :ets.match_delete(m.index, {{:series, :_, :_}, :_})
    end

    :ok
  end

  defp now, do: System.monotonic_time(:millisecond)
end
