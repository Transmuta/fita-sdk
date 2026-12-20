defmodule FitaSh.Cohorts do
  @moduledoc """
  The "cohort" rule of a flag, which only the api can answer (`POST /v1/flags`).

  Nobody waits for it: the question goes out in a task, and until the answer arrives the flag decides
  without the cohort. An answer for a user is good for 60 s; once expired, it still serves while the new
  one doesn't arrive. With the SDK off (no configuration), nobody asks anything, and what has already
  arrived stands.
  """

  alias FitaSh.{Flags, Guard, Http, Lanes, Text}

  @ttl 60_000
  # the pending questions and the remembered answers are capped: each new user is one
  @max_pending 100
  @max_known 10_000

  @doc "What the api answered about the flag `key` for the user in the context, or `nil` if not known yet."
  @spec answer(FitaSh.Config.t() | nil, String.t(), map()) :: Flags.decision() | nil
  def answer(config, key, %{"id" => id} = context) when is_binary(id) and id != "" do
    case :ets.lookup(:fita_sh_state, {:cohort, id}) do
      [{_key, at, flags}] ->
        if at <= now() - @ttl, do: ask(config, id, context)
        decision(flags[key])

      [] ->
        ask(config, id, context)
        nil
    end
  end

  def answer(_config, _key, _without_id), do: nil

  defp decision(%{"variant" => variant} = answer) when is_binary(variant),
    do: %{variant: variant, value: Flags.text(answer["value"])}

  defp decision(_none), do: nil

  defp ask(nil, _id, _context), do: :ok

  # one question per user at a time
  defp ask(config, id, context) do
    if count({{:cohort_pending, :_}, :_}) < @max_pending and
         :ets.insert_new(:fita_sh_state, {{:cohort_pending, id}, true}) do
      Task.Supervisor.start_child(FitaSh.Tasks, fn ->
        Guard.quiet()
        Guard.enter()

        try do
          with %{} = flags <- fetch(config, context), do: remember(id, flags)
        catch
          kind, reason -> Guard.failed(:cohort, "when asking for the cohort", kind, reason)
        after
          :ets.delete(:fita_sh_state, {:cohort_pending, id})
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

  defp remember(id, flags) do
    if count({{:cohort, :_}, :_, :_}) > @max_known,
      do: :ets.match_delete(:fita_sh_state, {{:cohort, :_}, :_, :_})

    :ets.insert(:fita_sh_state, {{:cohort, id}, now(), flags})
  end

  defp count(pattern), do: :ets.select_count(:fita_sh_state, [{pattern, [], [true]}])

  defp now, do: System.monotonic_time(:millisecond)
end
