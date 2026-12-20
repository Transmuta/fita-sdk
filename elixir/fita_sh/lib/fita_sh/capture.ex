defmodule FitaSh.Capture do
  @moduledoc """
  An error on its way to Fita: the whole event (the exception in the format of `FitaSh.Errors`, the
  user, the variants and the active span) and the memory of the errors already sent.

  **The same error goes out only once.** It arrives by more than one path: `FitaSh.capture_error/3`
  before a `reraise`, the Oban job, the crash report of the process. What the SDK catches on its own
  (`automatic/4`) doesn't go out again when it already went out from this process in the last 10 s (16
  remembered at most), or through `FitaSh.capture_error/3` in any process in the last 5 s. The latter
  is for a server that logs the crash of the request in another process (Cowboy logs it in the
  connection's), and applies only to a process with no user and no trace, which is that case: this way,
  two equal errors from two requests don't become one.
  """

  alias FitaSh.{Bridge, Client, Errors, Fields, Outbox, Scope}

  @seen :"$fita_sh_seen"
  @seen_ttl 10_000
  @seen_here 16
  @seen_anywhere_ttl 5_000
  # how many rows the state table can have before it forgets the errors already seen
  @max_state 50_000

  @doc "The error the app sent. Returns the event id, or `nil` with the SDK off."
  @spec explicit(term(), term(), Exception.stacktrace()) :: String.t() | nil
  def explicit(error, fields, stacktrace) do
    with %{} = config <- Client.config() do
      exception = Errors.normalize(error)
      id = Errors.event_id()
      remember_anywhere(hash(exception), id)
      mechanism = %{"type" => "generic", "handled" => true}
      deliver(config, id, exception, fields, stacktrace, mechanism, %{})
    end
  end

  @doc """
  The error the SDK caught on its own (the process that crashed, the Oban job). Options: `tags:` (a map
  of extra tags) and `mechanism:` (where it came from). Returns the event id, or the one from the first
  send if the same error already went out by another path.
  """
  @spec automatic(term(), term(), Exception.stacktrace(), keyword()) :: String.t() | nil
  def automatic(error, fields, stacktrace, opts \\ []) do
    with %{} = config <- Client.config() do
      exception = Errors.normalize(error)
      mechanism = %{"type" => opts[:mechanism] || "onuncaughtexception", "handled" => false}
      tags = opts[:tags] || %{}

      already_sent(hash(exception)) ||
        deliver(config, Errors.event_id(), exception, fields, stacktrace, mechanism, tags)
    end
  end

  @doc """
  The start and the end of a request in a process that serves several (Bandit's connection): without
  the previous one's automatic user and without the list of errors already sent.
  """
  @spec request_boundary() :: :ok
  def request_boundary do
    Scope.clear_auto()
    forget_seen()
  end

  @doc "The start of a job: a process that runs several (Oban's testing mode) sends the error of each one."
  @spec forget_seen() :: :ok
  def forget_seen do
    Process.delete(@seen)
    :ok
  end

  defp deliver(config, id, exception, fields, stacktrace, mechanism, tags) do
    remember_here(hash(exception), id)
    event = event(config, id, exception, fields, stacktrace, mechanism, tags)
    Bridge.call(:on_error, [exception, stacktrace])

    Outbox.push(config, :fita_sh_errors, :error, event, 3, fn data ->
      # the id is the one the app got, even if before_send changes it
      Errors.envelope(Map.put(data, "event_id", id), Client.sdk())
    end)

    id
  end

  defp event(config, id, exception, fields, stacktrace, mechanism, tags) do
    scope = Scope.get()

    values =
      exception
      |> Errors.exception_values(stacktrace, config.policy)
      |> List.update_at(-1, &Map.put(&1, "mechanism", mechanism))

    %{
      "event_id" => id,
      "timestamp" => System.os_time(:millisecond) / 1000,
      "platform" => "elixir",
      "level" => "error",
      "environment" => config.env,
      "server_name" => config.hostname,
      "exception" => %{"values" => values},
      "tags" =>
        %{"service" => config.service} |> Map.merge(Scope.flag_fields(scope)) |> Map.merge(tags),
      "extra" => Fields.new(fields),
      "contexts" => contexts(),
      "sdk" => Client.sdk()
    }
    |> Fields.put_if("release", config.release)
    |> Fields.put_if("user", user(scope))
  end

  defp contexts do
    %{
      "runtime" => %{"name" => "elixir", "version" => System.version()},
      "os" => %{"name" => :os.type() |> elem(1) |> Atom.to_string()}
    }
    |> Fields.put_if("trace", Bridge.trace_fields())
  end

  defp user(nil), do: nil

  defp user(%{user: %{id: id, email: email}}) when is_binary(email) and email != "",
    do: %{"id" => id, "email" => email}

  defp user(%{user: %{id: id}}), do: %{"id" => id}

  # ----- the ones already sent -----

  defp hash(exception), do: :erlang.phash2(exception)

  defp already_sent(hash) do
    sent_here(hash) ||
      if(Scope.get() == nil and Bridge.trace_fields() == nil, do: sent_anywhere(hash))
  end

  defp sent_here(hash) do
    now = now()

    Enum.find_value(Process.get(@seen, []), fn {seen, id, at} ->
      if seen == hash and at > now - @seen_ttl, do: id
    end)
  end

  defp sent_anywhere(hash) do
    case :ets.lookup(:fita_sh_state, {:seen, hash}) do
      [{_key, id, at}] -> if at > now() - @seen_anywhere_ttl, do: id
      [] -> nil
    end
  end

  defp remember_here(hash, id) do
    now = now()

    kept =
      @seen
      |> Process.get([])
      |> Enum.filter(fn {_hash, _id, at} -> at > now - @seen_ttl end)
      |> Enum.take(@seen_here - 1)

    Process.put(@seen, [{hash, id, now} | kept])
  end

  defp remember_anywhere(hash, id) do
    if :ets.info(:fita_sh_state, :size) > @max_state,
      do: :ets.match_delete(:fita_sh_state, {{:seen, :_}, :_, :_})

    :ets.insert(:fita_sh_state, {{:seen, hash}, id, now()})
  end

  defp now, do: System.monotonic_time(:millisecond)
end
