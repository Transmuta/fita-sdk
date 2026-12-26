defmodule FitaSh.Heartbeats do
  @moduledoc """
  "The job ran" (or failed), for the heartbeat with this slug in Fita's Monitors (`contract/heartbeats.json`). It goes
  as the Sentry check-in, in the errors' queue. Fita only marks a heartbeat that accepts the Sentry check-in (an option
  in it, off by default): a leaked key alone can't silence the alert of a backup.
  """

  alias FitaSh.{Client, Errors, Fields, Guard, Lane, Text}

  @max_slug 128

  @doc "Says how the job went. A slug that won't do sends nothing, with a warning."
  @spec send(term(), :ok | :error, term()) :: :ok
  def send(slug, status, duration_ms) do
    with %{} = config <- Client.config() do
      case name(slug) do
        nil ->
          Guard.warn(
            "heartbeat",
            "heartbeat needs the heartbeat's slug, as text of up to #{@max_slug} characters: nothing was sent."
          )

        name ->
          deliver(config, name, body(config, name, status, duration_ms))
      end
    end

    :ok
  end

  defp name(slug) when is_atom(slug) and slug not in [nil, true, false],
    do: slug |> Atom.to_string() |> name()

  defp name(slug) when is_binary(slug) do
    name = slug |> Text.valid() |> String.trim()
    if name != "" and String.length(name) <= @max_slug, do: name
  end

  defp name(_other), do: nil

  defp body(config, name, status, duration_ms) do
    %{
      "check_in_id" => Errors.event_id(),
      "monitor_slug" => name,
      "status" => if(status == :error, do: "error", else: "ok"),
      "environment" => config.env
    }
    |> Fields.put_if("release", config.release)
    |> Fields.put_if("duration", seconds(duration_ms))
  end

  defp seconds(ms) when is_number(ms) and ms >= 0, do: round(ms) / 1000
  defp seconds(_none), do: nil

  defp deliver(%{dry_run: true}, name, body),
    do: IO.puts("[fita] (development, not sent) check-in #{name} #{body["status"]}")

  defp deliver(_config, _name, body) do
    header = %{"sent_at" => DateTime.to_iso8601(DateTime.utc_now()), "sdk" => Client.sdk()}
    lines = Enum.map([header, %{"type" => "check_in"}, body], &[Text.encode!(&1), "\n"])
    Lane.push(:fita_sh_errors, lines, 3)
  end

  @doc """
  Runs `fun` and says how it went, with how long it took. It fails when it raises, throws or exits, and when it
  returns `:error` or `{:error, reason}`, which is how an Oban job says it failed. Anything else is a success,
  `{:cancel, _}` and `{:snooze, _}` included: the job ran and decided so.
  """
  @spec run(term(), (-> result)) :: result when result: term()
  def run(slug, fun) do
    started = System.monotonic_time()

    try do
      fun.()
    catch
      kind, reason ->
        say(slug, if({kind, reason} == {:exit, :normal}, do: :ok, else: :error), started)
        :erlang.raise(kind, reason, __STACKTRACE__)
    else
      result ->
        say(slug, outcome(result), started)
        result
    end
  end

  defp outcome(:error), do: :error
  defp outcome(result) when is_tuple(result) and elem(result, 0) == :error, do: :error
  defp outcome(_result), do: :ok

  defp say(slug, status, started) do
    took = System.convert_time_unit(System.monotonic_time() - started, :native, :microsecond)
    Guard.run(:heartbeat, :ok, fn -> __MODULE__.send(slug, status, took / 1000) end)
  end
end
