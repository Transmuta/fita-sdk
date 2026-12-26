defmodule FitaSh.Tracing.Tail do
  @moduledoc """
  The wait of a trace that wasn't sampled, until it is known whether it had an error.

  The finished spans are kept until the root span they are under ends (the request's or the job's). If any
  had an error, they all go (the ones waiting and the ones that end later); if none had, they leave memory
  without being sent. Each root decides for its own part of the trace: a request that went well doesn't take
  with it the error of the job it queued, which runs after it. A span that starts after its root ended
  follows the last decision of the trace.

  With limits, the same in every language: 1,000 spans per trace, 1,000 traces waiting, 50,000 spans
  kept in all and a 60 s wait, and the decision on the last 10,000 traces remembered, for a span that
  ends after it. Past one of them, the trace is decided by what has been seen so far (it goes, if it
  already had an error; otherwise, it is left out), with one warning per limit.

  It runs in the process of whoever ends the span, over ETS tables: nobody waits for another process.
  """

  alias FitaSh.Guard
  alias FitaSh.Tracing.Delivery

  @typedoc "The trace and the root span in it, or `nil` for the spans whose root isn't known."
  @type part :: {non_neg_integer(), non_neg_integer() | nil}
  @type item :: {tuple(), map()}

  @held :fita_sh_tracing_held
  @traces :fita_sh_tracing_traces
  @decided :fita_sh_tracing_decided
  @decided_order :fita_sh_tracing_decided_order
  # the tests lower them with `config :fita_sh_tracing, limits: %{held: 3}`
  @limits %{spans: 1000, traces: 1000, held: 50_000, decided: 10_000}
  @max_wait 60_000

  @doc "The tables of this module: `{name, type}`."
  def tables,
    do: [{@held, :ordered_set}, {@traces, :set}, {@decided, :set}, {@decided_order, :ordered_set}]

  @doc """
  An unsampled span that ended, in a trace without a decision. One with an error decides for the trace,
  and so does the root without an error; the others wait.
  """
  @spec hold(part(), item(), boolean(), boolean()) :: any()
  def hold(part, item, error?, root?)

  def hold(part, item, true, _root?) do
    release(part, :send)
    Delivery.deliver([item])
  end

  def hold(part, _item, false, true), do: release(part, :drop)

  def hold(part, item, false, false) do
    known = :ets.member(@traces, part)

    cond do
      not known and :ets.info(@traces, :size) >= limit(:traces) ->
        warn_once(
          :traces,
          "more than #{limit(:traces)} unsampled traces waiting to end: the new ones aren't sent, and an error in them only brings what comes after it."
        )

        release(part, :drop)

      :ets.info(@held, :size) >= limit(:held) ->
        warn_once(
          :held,
          "more than #{limit(:held)} spans kept waiting for their traces to end: the trace that went over isn't sent (it wasn't sampled)."
        )

        release(part, :drop)

      true ->
        wait(part, item)
    end
  end

  defp wait(part, item) do
    count = :ets.update_counter(@traces, part, {2, 1}, {part, 0, mono()})

    if count > limit(:spans) do
      warn_once(
        :spans,
        "a trace went over #{limit(:spans)} spans waiting to end: it isn't sent (it wasn't sampled)."
      )

      release(part, :drop)
    else
      :ets.insert(@held, {{part, System.unique_integer([:monotonic])}, item})

      # whoever decided while this one was coming in has already taken the others: this one follows the
      # decision
      if decision = decided(part), do: release(part, decision)
    end
  end

  defp release(part, decision) do
    items = :ets.select(@held, [{{{part, :_}, :"$1"}, [], [:"$1"]}])
    :ets.match_delete(@held, {{part, :_}, :_})
    :ets.delete(@traces, part)
    remember(part, decision)
    with {trace_id, root} when root != nil <- part, do: remember({trace_id, nil}, decision)
    if decision == :send and items != [], do: Delivery.deliver(items)
    :ok
  end

  # The decision on the latest traces, for a span that ends after it. Past the limit, it forgets the
  # oldest ones, one by one: never all at once, which would send to the wait (and out) the rest of a
  # trace that already had an error.
  defp remember(part, decision) do
    order = System.unique_integer([:monotonic])

    if :ets.insert_new(@decided, {part, decision, order}) do
      :ets.insert(@decided_order, {order, part})
      # two of each trace: the root's and the last one
      forget(:ets.info(@decided, :size) - 2 * limit(:decided))
    else
      :ets.update_element(@decided, part, {2, decision})
    end
  end

  defp forget(n) when n <= 0, do: :ok

  defp forget(n) do
    case :ets.first(@decided_order) do
      :"$end_of_table" ->
        :ok

      order ->
        for {_, part} <- :ets.take(@decided_order, order),
            do: :ets.match_delete(@decided, {part, :_, order})

        forget(n - 1)
    end
  end

  @doc "What has already been decided about this trace: `:send`, `:drop` or `nil`."
  @spec decided(part()) :: :send | :drop | nil
  def decided(part) do
    case :ets.lookup(@decided, part) do
      [{_, decision, _order}] -> decision
      [] -> nil
    end
  end

  defp limit(name) do
    case Application.get_env(:fita_sh_tracing, :limits) do
      %{^name => value} -> value
      _ -> Map.fetch!(@limits, name)
    end
  end

  @doc """
  The unsampled traces that have been waiting more than `max_wait` ms: they are left out (one with an
  error has already gone), with a warning. Called from time to time by `FitaSh.Tracing.Sweeper`.
  """
  @spec sweep(non_neg_integer()) :: :ok
  def sweep(max_wait \\ @max_wait) do
    limit = mono() - max_wait
    stale = :ets.select(@traces, [{{:"$1", :_, :"$2"}, [{:"=<", :"$2", limit}], [:"$1"]}])

    if stale != [] do
      warn_once(
        :wait,
        "an unsampled trace went over #{div(max_wait, 1000)} s without its root span ending: it isn't sent (it wasn't sampled)."
      )

      Enum.each(stale, &release(&1, :drop))
    end

    :ok
  catch
    _kind, _reason -> :ok
  end

  defp warn_once(topic, message) do
    key = {__MODULE__, :warned, topic}

    if not :persistent_term.get(key, false) do
      :persistent_term.put(key, true)
      Guard.warn("tracing:#{topic}", message)
    end
  end

  defp mono, do: System.monotonic_time(:millisecond)
end
