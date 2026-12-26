defmodule FitaSh.Cohorts do
  @moduledoc """
  The "cohort" rule of a flag, which only the api can answer (`POST /v1/flags`).

  Nobody waits for it: the question goes out in a task, and until the answer arrives the flag decides
  without the cohort. An answer is for the whole context (the same user on another plan or device may get
  another one) and is good for 60 s; once expired, it still serves while the new
  one doesn't arrive. With the SDK off (no configuration), nobody asks anything, and what has already
  arrived stands.
  """

  alias FitaSh.{Flags, Guard, Http, Lanes, Text}

  @ttl 60_000
  # the pending questions and the remembered answers are capped: each new user is one
  @max_pending 100
  @max_known 10_000

  @doc """
  What the api answered about the flag `key` for the user in the context: `{:known, decision}` (`nil` when the answer
  doesn't bring it) or `{:unknown, nil}` while it hasn't arrived. Without a user there is no cohort to ask about.
  """
  @spec answer(FitaSh.Config.t() | nil, String.t(), map()) ::
          {:known, Flags.decision() | nil} | {:unknown, nil}
  def answer(config, key, %{"id" => id} = context) when is_binary(id) and id != "" do
    who = {id, :erlang.phash2(context, 4_294_967_296)}

    case :ets.lookup(:fita_sh_state, {:cohort, who}) do
      [{_key, at, flags}] ->
        if at <= now() - @ttl, do: ask(config, who, context)
        {:known, decision(flags[key])}

      [] ->
        ask(config, who, context)
        {:unknown, nil}
    end
  end

  def answer(_config, _key, _without_id), do: {:known, nil}

  defp decision(%{"variant" => variant} = answer) when is_binary(variant),
    do: %{variant: variant, value: Flags.text(answer["value"])}

  defp decision(_none), do: nil

  defp ask(nil, _who, _context), do: :ok

  # one question per user (and context) at a time
  defp ask(config, who, context) do
    if count({{:cohort_pending, :_}, :_}) < @max_pending and
         :ets.insert_new(:fita_sh_state, {{:cohort_pending, who}, true}) do
      Task.Supervisor.start_child(FitaSh.Tasks, fn ->
        Guard.quiet()
        Guard.enter()

        try do
          with %{} = flags <- fetch(config, context), do: remember(who, flags)
        catch
          kind, reason -> Guard.failed(:cohort, "when asking for the cohort", kind, reason)
        after
          :ets.delete(:fita_sh_state, {:cohort_pending, who})
        end
      end)
    end
  end

  defp fetch(config, context) do
    body = Text.encode!(%{"env" => config.env, "context" => context})
    headers = fn -> Lanes.auth_headers(config.key) end

    with {:ok, 200, _headers, response} <-
           Http.post_json(config.host <> "/v1/flags", headers, body) do
      case JSON.decode(response) do
        {:ok, %{"flags" => %{} = flags}} -> flags
        # an answer without flags is also good for the 60 s: asking again right away won't fix it
        _other -> %{}
      end
    end
  end

  defp remember(who, flags) do
    if count({{:cohort, :_}, :_, :_}) > @max_known,
      do: :ets.match_delete(:fita_sh_state, {{:cohort, :_}, :_, :_})

    :ets.insert(:fita_sh_state, {{:cohort, who}, now(), flags})
  end

  defp count(pattern), do: :ets.select_count(:fita_sh_state, [{pattern, [], [true]}])

  defp now, do: System.monotonic_time(:millisecond)
end
