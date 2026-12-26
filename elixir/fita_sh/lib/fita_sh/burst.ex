defmodule FitaSh.Burst do
  @moduledoc """
  The burst cap on logs (`contract/burst.json`): a loop that logs without stopping spends the plan's GB before
  anyone sees it. Within a window of `:period` ms, at most `:max` logs go out; the window starts with the first log
  after the previous one ended. What was dropped is said once, in a log of the SDK's own, before the next window's
  first log or at the flush. Logs at `warn` and above count apart: a flood of `info` can't bury them.

  It counts in the process that logs, over `:atomics`: nobody waits for another process.
  """

  import Bitwise

  @default %{max: 10_000, period: 5000}

  # one number holds the window's start (in ms, from the count's creation, plus 1: 0 is "no window yet") and how
  # many logs went out in it, so that both change together
  @count_bits 24
  @most (1 <<< @count_bits) - 2
  @window 1
  @dropped 2

  @type limits :: %{max: non_neg_integer(), period: pos_integer()}
  @type t :: %{
          limits: limits(),
          since: integer(),
          low: :atomics.atomics_ref(),
          high: :atomics.atomics_ref()
        }

  @doc "The `burst` option: `{limits, warnings}`. `false` turns it off, and what can't be read is the default."
  @spec limits(term()) :: {limits(), [String.t()]}
  def limits(option) when option in [nil, true], do: {@default, []}
  def limits(false), do: {%{@default | max: 0}, []}

  def limits(option) do
    with true <- is_map(option) or Keyword.keyword?(option),
         o = Map.merge(@default, Map.new(option)),
         %{max: max, period: period} when map_size(o) == 2 <- o,
         true <- is_integer(max) and max >= 0 and is_integer(period) and period >= 1 do
      {o, []}
    else
      _wrong ->
        {@default,
         [
           "burst must be false or [max: ..., period: ...] with whole numbers: using #{@default.max} logs per #{@default.period} ms."
         ]}
    end
  end

  @doc "A new count. `now` is the moment it starts, in ms."
  @spec new(limits(), integer()) :: t()
  def new(limits, now \\ now()) do
    %{
      limits: %{limits | max: min(limits.max, @most)},
      since: now,
      low: :atomics.new(2, signed: false),
      high: :atomics.new(2, signed: false)
    }
  end

  @doc """
  Does the log written at `now` go out? And how many the window before it dropped (0 for none), to say first.
  `high?` is a log at `warn` or above.
  """
  @spec admit(t(), boolean(), integer()) :: {boolean(), non_neg_integer()}
  def admit(burst, high?, now \\ now())
  def admit(%{limits: %{max: 0}}, _high?, _now), do: {true, 0}

  def admit(%{limits: limits, since: since} = burst, high?, now) do
    ref = if high?, do: burst.high, else: burst.low
    count(ref, limits, max(0, now - since) + 1)
  end

  defp count(ref, %{max: max, period: period} = limits, now) do
    packed = :atomics.get(ref, @window)
    start = packed >>> @count_bits

    cond do
      start == 0 or now >= start + period ->
        case :atomics.compare_exchange(ref, @window, packed, (now <<< @count_bits) + 1) do
          :ok -> {true, :atomics.exchange(ref, @dropped, 0)}
          # somebody else opened the window: this log is one more in it
          _other -> count(ref, limits, now)
        end

      (packed &&& @most + 1) < max ->
        case :atomics.compare_exchange(ref, @window, packed, packed + 1) do
          :ok -> {true, 0}
          _other -> count(ref, limits, now)
        end

      true ->
        :atomics.add(ref, @dropped, 1)
        {false, 0}
    end
  end

  @doc "How many were dropped and not said yet (at the flush). The window goes on, counting drops from zero."
  @spec drain(t()) :: non_neg_integer()
  def drain(%{low: low, high: high}),
    do: :atomics.exchange(low, @dropped, 0) + :atomics.exchange(high, @dropped, 0)

  @doc "The text of the SDK's own log that says what was dropped."
  @spec message(pos_integer()) :: String.t()
  def message(n), do: "fita: #{n} logs dropped by the burst cap"

  defp now, do: System.monotonic_time(:millisecond)
end
