defmodule FitaSh.Metrics do
  @moduledoc """
  The SDK's metrics: `FitaSh.metric/4` and the automatic ones add up here, and every minute one point per
  series goes out, not one per call.

  **The sum goes as a delta** (what happened in the period), and not as the total since the app started:
  with several processes of the same service on the same machine, each one's totals would fight over the
  same series, and a short-lived app wouldn't reach the second point, the one that would give the
  difference.

  **The series limit is for the whole app.** A label that changes on every request (the order id) would
  make one series per call, which weighs on Fita and on the invoice: beyond the limit, the count adds up
  in a single series, with `otel.metric.overflow`, and the SDK warns which metric it is.

  ## How it adds up without a process in the middle

  The caller adds straight into ETS tables, which belong to the SDK and not to the caller: no call waits
  for another process, and a process that dies doesn't take the sum with it. There are three:

    * `data`: the rows **of the period**, with the sum, the count and the buckets in ETS integer counters
      (`update_counter` is atomic). Each series has one row per scheduler (up to 16), which the end of the
      period joins: with a single one, dozens of processes adding to the same series would fight over the
      same lock, and each call would go from 1 µs to over 100. Closing the period takes each row out with
      `:ets.take/2`, which is atomic too: a call falls entirely in one period or the other. Whoever was
      about to add to a row that has just left gets an ETS error and creates the one of the new period;
    * `seen`: the shortcut of an already redacted call, so the redaction runs only on the first of each
      combination in the period;
    * `index`: the names (with the kind and the unit), the known series and the counts of the limits.

  The ETS counter only adds integers: the sum is kept in trillionths (12 decimal places), and that is why
  ten times 0.1 gives 1, and not 0.9999999999999999.
  """

  alias FitaSh.{Fields, Guard, Redact, Text}
  alias FitaSh.Metrics.Series

  @key {__MODULE__, :running}
  @tables {__MODULE__, :tables}
  @interval 60_000
  @limits %{
    names: 1000,
    series_per_metric: 500,
    series: 2000,
    forget: 24 * 3_600_000,
    labels: 20,
    name_length: 200,
    label_name_length: 100,
    label_value_length: 200
  }

  # how many different calls the shortcut remembers within a period, and of what size
  @max_seen 5000
  @max_seen_bytes 1024

  # The buckets, by unit: the same in every language, because Fita adds the series bucket by bucket.
  @bounds %{
    "s" => [0.005, 0.01, 0.025, 0.05, 0.075, 0.1, 0.25, 0.5, 0.75, 1, 2.5, 5, 7.5, 10],
    "By" => [
      1024,
      4096,
      16_384,
      65_536,
      262_144,
      1_048_576,
      4_194_304,
      16_777_216,
      67_108_864,
      268_435_456,
      1_073_741_824
    ],
    "" => [0, 5, 10, 25, 50, 75, 100, 250, 500, 750, 1000, 2500, 5000, 7500, 10_000]
  }

  @scale 1_000_000_000_000
  # from here up, a floating-point number has no decimal places left
  @whole 9_007_199_254_740_992
  @max_float 1.797_693_134_862_315_7e308

  # The positions of a `data` row: {{id, part}, info, sum, count, bucket 0, bucket 1, ...}. In the gauge,
  # the value and its time: among the parts, the newest wins.
  @value 3
  @count 4
  @shards 16

  @type kind :: :gauge | :counter | :histogram
  @type mode :: :all | :app | :off
  @type t :: %{
          data: :ets.table(),
          seen: :ets.table(),
          index: :ets.table(),
          policy: Redact.t(),
          limits: map()
        }
  @type point :: %{
          required(:name) => String.t(),
          required(:kind) => kind(),
          required(:unit) => String.t(),
          required(:labels) => [{String.t(), String.t()}],
          required(:value) => number(),
          optional(:count) => pos_integer(),
          optional(:counts) => [non_neg_integer()],
          optional(:bounds) => [number()]
        }

  @doc "How often the period closes, in ms."
  def interval, do: @interval

  @doc "The limits."
  def limits, do: @limits

  @doc "The histogram buckets for a unit."
  @spec bounds(String.t()) :: [number()]
  def bounds(unit), do: Map.fetch!(@bounds, scale_of(unit))

  defp scale_of(unit) when unit in ["s", "By"], do: unit
  defp scale_of(_unit), do: ""

  @doc """
  What is on, with the warnings: `FITA_METRICS` wins over the option, and the public key doesn't send
  metrics.
  """
  @spec mode(term(), String.t() | nil, boolean()) :: {mode(), [String.t()]}
  def mode(_option, _from_env, true), do: {:off, []}

  def mode(option, from_env, false) do
    Enum.reduce_while([from_env, option], {:all, []}, fn value, {_mode, notes} ->
      case mode_of(value) do
        nil -> {:cont, {:all, notes}}
        :unknown -> {:cont, {:all, notes ++ [unknown(value)]}}
        mode -> {:halt, {mode, notes}}
      end
    end)
  end

  defp mode_of(nil), do: nil
  defp mode_of(value) when is_atom(value), do: mode_of(Atom.to_string(value))

  defp mode_of(value) when is_binary(value) do
    case value |> String.trim() |> String.downcase() do
      "" -> nil
      all when all in ["all", "true"] -> :all
      off when off in ["off", "false"] -> :off
      "app" -> :app
      _other -> :unknown
    end
  end

  defp mode_of(_value), do: :unknown

  defp unknown(value),
    do:
      "metrics #{inspect(value)} doesn't exist: use all, app (only those from FitaSh.metric) or off."

  # ----- the tables -----

  @doc "A new aggregator. The tables belong to the calling process."
  @spec new(Redact.t(), map()) :: t()
  def new(policy, limits \\ %{}) do
    m = %{
      data: :ets.new(:fita_sh_metrics_data, [:set, :public, write_concurrency: true]),
      # read on every call, and written only on the first of each combination
      seen: :ets.new(:fita_sh_metrics_seen, [:set, :public, read_concurrency: true]),
      index: :ets.new(:fita_sh_metrics_index, [:set, :public, read_concurrency: true]),
      policy: policy,
      limits: Map.merge(@limits, limits)
    }

    Series.start(m.index)
    m
  end

  @doc "The tables of the app's aggregator. They belong to the calling process, the application's, and serve for its whole life."
  @spec tables() :: :ok
  def tables, do: :persistent_term.put(@tables, new(Redact.policy()))

  @doc "Turns the app's aggregator on."
  @spec start(FitaSh.Config.t()) :: :ok
  def start(config) do
    if config.metrics != :off do
      m = %{:persistent_term.get(@tables) | policy: config.policy}
      clear(m)
      Series.start(m.index)
      :persistent_term.put(@key, m)
    end

    :ok
  end

  @doc "Turns it off. Calls from now on do nothing."
  @spec stop() :: :ok
  def stop do
    case running() do
      nil ->
        :ok

      m ->
        :persistent_term.erase(@key)
        # emptied, not deleted: whoever was already adding still writes to them, without an error
        clear(m)
    end
  end

  defp clear(m), do: Enum.each([m.data, m.seen, m.index], &:ets.delete_all_objects/1)

  @doc "The running aggregator, or `nil`."
  @spec running() :: t() | nil
  def running, do: :persistent_term.get(@key, nil)

  # ----- adding up -----

  @doc """
  Adds a number. `labels` is a map or a keyword list; the options are `:type`, `:unit` and `:times` (how
  many equal measurements there are).
  """
  @spec record(t(), term(), term(), term(), keyword()) :: :ok
  def record(m, name, value, labels, opts) do
    cond do
      not name?(name) ->
        :ok

      not finite?(value) ->
        Guard.warn(
          "metric:value",
          ~s(the metric "#{short(name)}" came without a number, and wasn't sent.)
        )

      true ->
        unit = if is_binary(opts[:unit]) and opts[:unit] != "", do: opts[:unit]
        add(m, {name, labels}, value, kind_of(opts[:type]), unit, opts[:times] || 1)
    end
  end

  @doc "Adds the duration of a request, in seconds (`FitaSh.Requests` has the labels)."
  @spec record_request(t(), String.t(), String.t() | nil, integer() | nil, float()) :: :ok
  def record_request(m, method, route, status, seconds),
    do: add(m, {:request, method, route, status}, seconds, :histogram, "s", 1)

  defp name?(name) when is_binary(name), do: name != ""
  defp name?(name) when is_atom(name), do: name not in [nil, true, false]
  defp name?(_name), do: false

  defp finite?(value) when is_float(value), do: true
  defp finite?(value) when is_integer(value), do: abs(value) <= @max_float
  defp finite?(_value), do: false

  defp kind_of(kind) when kind in [:gauge, :counter, :histogram], do: kind
  defp kind_of("gauge"), do: :gauge
  defp kind_of("counter"), do: :counter
  defp kind_of("histogram"), do: :histogram
  defp kind_of(_other), do: nil

  # The path of almost every call: the shortcut gives the series, and its row adds up. The long way is for
  # the first call of each combination in the period, and for one that has something to warn about or to
  # store (a changed kind, a missing unit, a negative value).
  defp add(m, key, value, kind, unit, times) do
    case :ets.lookup_element(m.seen, key, 2, nil) do
      {id, known, unit?, scale}
      when kind in [nil, known] and (unit == nil or unit?) and (known == :gauge or value >= 0) ->
        if bump(m, id, known, scale, value, times),
          do: :ok,
          else: add_slowly(m, key, value, kind, unit, times)

      :out ->
        :ok

      _first_or_odd ->
        add_slowly(m, key, value, kind, unit, times)
    end
  end

  # `false` if the row doesn't exist: its period has just closed
  defp bump(m, id, :gauge, _scale, value, _times),
    do: :ets.update_element(m.data, row_key(id), [{@value, value}, {@count, stamp()}])

  defp bump(m, id, kind, scale, value, times) do
    :ets.update_counter(m.data, row_key(id), operations(kind, scale, value, times))
    true
  rescue
    ArgumentError -> false
  end

  defp row_key(id), do: {id, rem(:erlang.system_info(:scheduler_id), @shards)}

  defp stamp, do: :erlang.monotonic_time()

  defp operations(:counter, _scale, value, _times), do: [{@value, scaled(value)}, {@count, 1}]

  defp operations(:histogram, scale, value, times) do
    bucket = @count + bucket(Map.fetch!(@bounds, scale), value, 1)
    [{@value, scaled(value) * times}, {@count, times}, {bucket, times}]
  end

  # the upper bound belongs to the bucket
  defp bucket([bound | rest], value, i) when value > bound, do: bucket(rest, value, i + 1)
  defp bucket(_bounds, _value, i), do: i

  defp scaled(value) when is_integer(value), do: value * @scale
  defp scaled(value) when abs(value) < @whole, do: round(value * @scale)
  defp scaled(value), do: trunc(value) * @scale

  defp add_slowly(m, key, value, kind, unit, times) do
    {name, labels} = clean(m, key)

    with true <- name != "", {id, known, labels} <- Series.find(m, name, labels, kind) do
      if kind not in [nil, known], do: warn_kind(name, known, kind)
      unit = Series.unit(m, name, unit)

      if known == :gauge or value >= 0 do
        scale = period_scale(m, id, scale_of(unit))
        create(m, id, {known, name, labels, scale}, value, times)
        remember(m, key, {id, known, unit != "", scale})
      else
        warn_negative(name, known)
      end
    else
      _out -> remember(m, key, :out)
    end
  end

  defp warn_kind(name, known, asked) do
    Guard.warn(
      "metric:type:#{name}",
      ~s(the metric "#{name}" is a #{known}, and a call asked for #{asked}: #{known} stands.)
    )
  end

  defp warn_negative(name, known) do
    Guard.warn(
      "metric:negative:#{name}",
      ~s(the metric "#{name}" \(#{known}\) doesn't accept a negative value: the call wasn't counted.)
    )
  end

  # The buckets are those of the first call of the series in the period, even if the unit arrives halfway
  # through it: the rows the end of the period joins have the same ones.
  defp period_scale(m, id, scale) do
    :ets.insert_new(m.index, {{:scale, id}, scale})
    :ets.lookup_element(m.index, {:scale, id}, 2, scale)
  end

  # Adds to the series' row, and creates it if this period doesn't have it yet, in a single ETS operation.
  defp create(m, id, {:gauge, _name, _labels, _scale} = info, value, _times),
    do: :ets.insert(m.data, {row_key(id), info, value, stamp()})

  defp create(m, id, {kind, _name, _labels, scale} = info, value, times) do
    buckets =
      if kind == :histogram, do: List.duplicate(0, length(Map.fetch!(@bounds, scale)) + 1), else: []

    key = row_key(id)
    row = List.to_tuple([key, info, 0, 0 | buckets])
    :ets.update_counter(m.data, key, operations(kind, scale, value, times), row)
  end

  defp remember(m, key, what) do
    if :ets.info(m.seen, :size) < @max_seen and small?(key), do: :ets.insert(m.seen, {key, what})
    :ok
  end

  defp small?({:request, _method, _route, _status}), do: true
  defp small?(key), do: :erlang.external_size(key) <= @max_seen_bytes

  # ----- the redaction -----

  defp clean(m, {:request, method, route, status}),
    do: {"http.server.request.duration", labels(m, FitaSh.Requests.labels(method, route, status))}

  defp clean(m, {name, labels}) do
    name = name |> to_string() |> Text.valid() |> String.trim() |> Redact.redact(m.policy)
    {String.slice(name, 0, m.limits.name_length), labels(m, Fields.new(labels))}
  end

  # The labels as they go out: redacted, as text, cut, up to the limit, in name order.
  defp labels(m, raw) do
    raw
    |> Enum.filter(fn {name, value} -> name != "" and label_value?(value) end)
    |> Map.new(fn {name, value} ->
      # one by one, and not the whole map: the redaction keeps only the first 200 fields
      # and the number as text: a CPF given as a number is hidden like a written one
      [{name, clean}] = Map.to_list(Redact.redact(%{name => to_string(value)}, m.policy))

      {String.slice(name, 0, m.limits.label_name_length),
       clean |> to_string() |> String.slice(0, m.limits.label_value_length)}
    end)
    |> Enum.sort()
    |> Enum.take(m.limits.labels)
  end

  # a text, a number, true, false or an atom (:pix); nil, a list, a map and a struct, no
  defp label_value?(nil), do: false
  defp label_value?(value), do: is_binary(value) or is_number(value) or is_atom(value)

  defp short(name), do: name |> to_string() |> String.slice(0, 60)

  # ----- closing the period -----

  @doc "The points of the period, one per series, and the period starts over."
  @spec drain(t()) :: [point()]
  def drain(m) do
    keys = :ets.select(m.data, [{:"$1", [], [{:element, 1, :"$1"}]}])
    rows = Enum.flat_map(keys, &:ets.take(m.data, &1))
    :ets.match_delete(m.index, {{:scale, :_}, :_})
    :ets.delete_all_objects(m.seen)
    Series.forget(m)

    # the rows of each series, one per scheduler that added to it
    rows
    |> Enum.group_by(fn row -> {elem(elem(row, 0), 0), elem(row, 1)} end)
    |> Enum.map(fn {{_id, info}, rows} ->
      point(m, info, Enum.map(rows, &(&1 |> Tuple.to_list() |> Enum.drop(2))))
    end)
  end

  defp point(m, {kind, name, labels, scale}, rows) do
    point = %{name: name, kind: kind, unit: Series.unit(m, name), labels: labels, value: 0}

    case kind do
      :gauge ->
        [value, _at] = Enum.max_by(rows, fn [_value, at] -> at end)
        %{point | value: value}

      :counter ->
        [sum, _count] = add_up(rows)
        %{point | value: unscaled(sum)}

      :histogram ->
        [sum, count | counts] = add_up(rows)

        Map.merge(point, %{
          value: unscaled(sum),
          count: count,
          counts: counts,
          bounds: Map.fetch!(@bounds, scale)
        })
    end
  end

  defp add_up(rows), do: Enum.zip_with(rows, &Enum.sum/1)

  defp unscaled(sum) when sum < @whole * @scale and rem(sum, @scale) != 0, do: sum / @scale
  # whole, or so large that it has no decimal places left; and JSON has no infinity
  defp unscaled(sum), do: min(div(sum, @scale), @max_float)
end
