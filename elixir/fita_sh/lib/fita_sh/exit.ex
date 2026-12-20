defmodule FitaSh.Exit do
  @moduledoc """
  The end of the process and the error nobody handles in a script.

  In a real app (a release, `mix phx.server`), a process that goes down produces a crash report in
  `:logger`, and `FitaSh.LoggerHandler` sends it. At the end (`System.stop/1`, or `SIGTERM`, which the
  runtime itself turns into `System.stop/0`), the `:fita_sh` application stops after the ones that
  depend on it and waits up to 2 s for the sends in `prep_stop`, without changing how the VM ends.

  In a script (`elixir script.exs`, `mix run script.exs`), the error that escapes doesn't go through
  `:logger`: Elixir writes it to stderr, exits with 1 and halts the VM right away (`System.halt/1`),
  after running the `System.at_exit/1` hooks. That is why this process watches the script's process (the
  one of Elixir's command line, found by its stacktrace) and sends the error it goes down with; and a
  `System.at_exit/1` hook waits for that error and for the send, up to 2 s, before Elixir goes on to
  exit with the same code.
  """

  use GenServer

  alias FitaSh.{Capture, Client, Errors, Guard}

  @hook {__MODULE__, :at_exit}

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "Waits up to `timeout` ms for the script's error, if it went down."
  def await_down(timeout) do
    GenServer.call(__MODULE__, {:await_down, timeout}, timeout + 1000)
  catch
    :exit, _ -> :ok
  end

  @doc false
  # The `System.at_exit/1` hook: it never raises, so as not to change the exit code.
  def at_exit(_status) do
    if Client.config() && Client.config().flush_on_exit do
      await_down(300)
      Client.last_flush()
    end

    :ok
  catch
    _kind, _reason -> :ok
  end

  @impl true
  def init(nil) do
    Guard.enter()

    if not :persistent_term.get(@hook, false) do
      :persistent_term.put(@hook, true)
      System.at_exit(&__MODULE__.at_exit/1)
    end

    watched =
      case script_process() do
        nil -> nil
        pid -> {pid, Process.monitor(pid)}
      end

    {:ok, %{watched: watched, waiters: []}}
  end

  @impl true
  def handle_call({:await_down, timeout}, from, %{watched: {_pid, _ref}} = s) do
    # already dead or still up, it makes no difference: the monitor's message always arrives, and it is
    # the one that answers
    timer = Process.send_after(self(), {:await_timeout, from}, timeout)
    {:noreply, %{s | waiters: [{from, timer} | s.waiters]}}
  end

  def handle_call({:await_down, _timeout}, _from, s), do: {:reply, :ok, s}

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, reason}, s), do: {:noreply, down(s, ref, reason)}

  def handle_info({:await_timeout, from}, s) do
    case List.keytake(s.waiters, from, 0) do
      {{^from, _timer}, rest} ->
        GenServer.reply(from, :ok)
        {:noreply, %{s | waiters: rest}}

      nil ->
        {:noreply, s}
    end
  end

  def handle_info(_other, s), do: {:noreply, s}

  defp down(%{watched: {_pid, ref}} = s, ref, reason) do
    capture(reason)

    for {from, timer} <- s.waiters do
      Process.cancel_timer(timer)
      GenServer.reply(from, :ok)
    end

    %{s | watched: nil, waiters: []}
  end

  defp down(s, _ref, _reason), do: s

  defp capture(reason) when reason in [:normal, :shutdown, :noproc], do: :ok
  defp capture({:shutdown, _}), do: :ok

  defp capture(reason) do
    {error, stack} = Errors.from_exit(reason) || {%ErlangError{original: {:exit, reason}}, []}
    # the error is the app's: this process only carries it, and for a moment stops being the SDK's
    Guard.leave()
    Guard.run(:exit, nil, fn -> Capture.automatic(error, %{}, stack) end)
    Guard.enter()
  end

  # The process of Elixir's command line that runs the script (`Kernel.CLI`): its stacktrace goes through
  # the function that runs the script and writes the error that escapes. In a release there is none.
  defp script_process do
    Enum.find(Process.list(), fn pid ->
      pid != self() and
        match?({:initial_call, {:erlang, :apply, 2}}, Process.info(pid, :initial_call)) and
        case Process.info(pid, :backtrace) do
          {:backtrace, text} -> String.contains?(text, "'Elixir.Kernel.CLI':'-exec_fun/")
          _ -> false
        end
    end)
  catch
    _kind, _reason -> nil
  end
end
