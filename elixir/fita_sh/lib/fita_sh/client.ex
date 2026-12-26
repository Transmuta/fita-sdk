defmodule FitaSh.Client do
  @moduledoc """
  The life of the SDK: turns it on, keeps the configuration, waits for the sends and turns it off.
  `FitaSh` is the outside door; what each call does is in its own module (`FitaSh.Logs`,
  `FitaSh.Capture`, `FitaSh.Analytics`, `FitaSh.Decisions`, `FitaSh.Metrics`).

  The rules that hold for everything:

    * **it never takes the app down.** Every public call swallows its own error (`FitaSh.Guard`);
    * **nothing goes out without passing through the redaction** (`FitaSh.Outbox` and `FitaSh.Redact`);
    * **the key only travels over HTTPS** and in the header, never in the URL (`FitaSh.Keys` and
      `FitaSh.Lanes`).

  The configuration lives in `:persistent_term` (read on every call, written only when turning on and
  off), and the rest in two ETS tables of the application (`tables/0`). This process holds nothing: if
  it goes down, the one that takes its place finds the configuration and starts whatever is missing
  (`FitaSh.Application`).
  """

  use GenServer

  alias FitaSh.{Bridge, Burst, Config, Guard, Integrations, KeyFilter, Keys}
  alias FitaSh.{Lanes, Logs, Metrics, Redact, Reporter, Rules, Running}

  @version Mix.Project.config()[:version]
  @sdk %{"name" => "fita-sh.elixir", "version" => @version}
  @user_agent "fita-sh-elixir/#{@version}"
  @config_key {__MODULE__, :config}
  @asked {__MODULE__, :asked}

  @doc "The SDK version."
  def version, do: @version

  @doc "The `User-Agent` of the requests."
  def user_agent, do: @user_agent

  @doc "The SDK name and version, as they go in errors and metrics."
  def sdk, do: @sdk

  @doc "The running configuration, or `nil`."
  @spec config() :: Config.t() | nil
  def config, do: :persistent_term.get(@config_key, nil)

  @doc """
  Warns once that a call came before `FitaSh.init/1`, or with the application stopped: what it gave Fita is lost. With
  the SDK on it costs a read; once `init` ran, even if it left the SDK off, silence is what the app chose or was
  warned about.
  """
  @spec early(String.t()) :: :ok
  def early(what) do
    if config() == nil and not asked?() do
      Guard.warn(
        "early",
        "#{what} was used before FitaSh.init (or before the :fita_sh application started): until it runs, nothing is sent and flags answer the fallback."
      )
    end

    :ok
  end

  # the table goes away with the application: one that has already run and stopped is an app that is ending
  defp asked?, do: :persistent_term.get(@asked, false)

  @doc "The running redaction policy, or the default one with the SDK off."
  @spec policy() :: Redact.t()
  def policy do
    case config() do
      nil -> Redact.policy()
      config -> config.policy
    end
  end

  @doc "Starts the process that turns the SDK on and off. Called by the application."
  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc """
  The tables of the flag rules and of the state (the exposures, the cohorts, the warnings already given,
  the errors already sent). They belong to the calling process, the application's.
  """
  @spec tables() :: :ok
  def tables do
    for table <- [:fita_sh_rules, :fita_sh_state],
        do: :ets.new(table, [:set, :named_table, :public, read_concurrency: true])

    :ok
  end

  # ----- turning on and off -----

  @doc "Turns the SDK on. Returns `:ok` (on, or off with a warning) and never raises."
  @spec start(keyword() | map()) :: :ok
  def start(opts) do
    # the key goes sealed in the message: the message shows up in the receiver's crash report
    GenServer.call(__MODULE__, {:start, opts |> Map.new() |> Keys.seal_option()}, 30_000)
  catch
    # the exit reason and the error of the options carry the options, and those have the key
    :exit, _reason ->
      Guard.warn(
        "internal:init",
        "internal error in init (the SDK didn't answer), the app carries on."
      )

    _kind, _reason ->
      Guard.warn("internal:init", "the init options aren't a list of pairs: the SDK won't start.")
  end

  @doc "Sends what is left, waits up to `timeout` ms and turns off. `true` if everything was sent."
  @spec stop(non_neg_integer()) :: boolean()
  def stop(timeout) do
    GenServer.call(__MODULE__, {:stop, timeout}, timeout + 5000)
  catch
    # the application stopped, or a timeout that isn't a number
    _kind, _reason -> false
  end

  @impl true
  def init(nil) do
    Guard.enter()
    {:ok, %{}, {:continue, :recover}}
  end

  # The first time there is nothing to do. After a crash, the SDK was on: the processes that went down
  # with it come back, and the ones still up stay as they are.
  @impl true
  def handle_continue(:recover, state) do
    # the cohort request that died halfway never said goodbye
    :ets.match_delete(:fita_sh_state, {{:cohort_pending, :_}, :_})

    case config() do
      nil -> Running.stop_children()
      config -> start_children(config)
    end

    {:noreply, state}
  catch
    kind, reason ->
      turn_off()

      Guard.warn(
        "internal:recover",
        "the SDK went down and didn't come back: #{Guard.banner(kind, reason)}"
      )

      {:noreply, state}
  end

  @impl true
  def handle_call({:start, opts}, _from, state) do
    # only the first time: writing here makes every process collect its garbage
    if not asked?(), do: :persistent_term.put(@asked, true)

    if config() != nil or :ets.member(:fita_sh_state, :closed),
      do: Guard.warn("init:twice", "FitaSh.init was called again; the first configuration stands."),
      else: turn_on(opts)

    {:reply, :ok, state}
  catch
    kind, reason ->
      turn_off()

      Guard.warn(
        "internal:init",
        "internal error in init, the SDK won't start: #{Guard.banner(kind, reason)}"
      )

      {:reply, :ok, state}
  end

  def handle_call({:stop, timeout}, _from, state) do
    if config() == nil do
      {:reply, true, state}
    else
      done = last_flush(timeout)
      Lanes.close()
      :ets.insert(:fita_sh_state, {:closed, true})
      turn_off()
      {:reply, done, state}
    end
  end

  # the end of a process this one was waiting for, arriving late: without this, OTP logs an error in the app's name
  @impl true
  def handle_info(_late, state), do: {:noreply, state}

  defp turn_on(opts) do
    case Config.resolve(opts) do
      :disabled ->
        :ok

      {:error, topic, message} ->
        Guard.warn("init:#{topic}", message)

      {:ok, config, warnings} ->
        # each warning is its own topic: with a shared one, only the first would go out
        for warning <- warnings, do: Guard.warn("init:#{:erlang.phash2(warning)}", warning)
        if config.release == nil and not config.dry_run, do: warn_release()
        start_running(config)
    end
  end

  defp warn_release do
    Guard.warn(
      "init:release",
      "no release: set FITA_RELEASE to this deploy's commit (or `release:` in the config), so Fita can tell " <>
        "which deploy an error started in. In Kubernetes, which reports no commit, put it in the image at " <>
        "build time or in the pod's env from a label: https://fita.sh/docs/sdk#release"
    )
  end

  # The order matters: the configuration only applies (and the app's calls only get in) once the
  # processes are up, and what brings data on its own (the Logger, :telemetry) is attached last.
  defp start_running(config) do
    KeyFilter.install(config.key)
    # only once: asking opens a system port, and it would do so on every error
    config = Map.merge(config, %{hostname: hostname(), burst: Burst.new(config.burst)})
    start_children(config)
    Metrics.start(config)
    :persistent_term.put(@config_key, config)

    if config.logger,
      do: :logger.add_handler(:fita_sh, FitaSh.LoggerHandler, %{level: :all})

    Integrations.attach(config)
  end

  # The ones already up stay.
  defp start_children(config) do
    Lanes.start(config)
    if config.metrics != :off, do: Running.start_child({Reporter, Reporter.config(config)})
    if not config.dry_run, do: Running.start_child({Rules, config})
    if config.capture_crashes, do: Running.start_child(FitaSh.Exit)
  end

  defp turn_off do
    disconnect()
    Running.stop_children()
  end

  @doc """
  Detaches the SDK from the app: without a configuration, the calls do nothing, and nothing else arrives
  from the `Logger` or `:telemetry`. Each step stands alone: it also undoes whatever an init that failed
  halfway managed to attach.
  """
  @spec disconnect() :: :ok
  def disconnect do
    :persistent_term.erase(@config_key)
    Guard.safe(fn -> :logger.remove_handler(:fita_sh) end)
    Guard.safe(&Integrations.detach/0)
    Guard.safe(&Metrics.stop/0)
    :ok
  end

  defp hostname do
    case :inet.gethostname() do
      {:ok, name} -> List.to_string(name)
      _unknown -> "unknown"
    end
  end

  # ----- waiting for the sends -----

  @doc """
  Sends what is in the queue and waits up to `timeout` ms. `true` if everything was sent. With `:last`,
  the app is ending, and the process numbers go for the last time (`FitaSh.Reporter`).
  """
  @spec flush(non_neg_integer(), :app | :last) :: boolean()
  def flush(timeout, reading \\ :app) do
    case config() do
      nil -> true
      config -> flush(config, timeout, reading)
    end
  end

  # The metrics and the spans enter the queue before it empties, with half the timeout at most: whatever
  # hangs there doesn't use up the time of the logs and the errors.
  defp flush(config, timeout, reading) do
    started = now()
    left = fn -> max(0, started + timeout - now()) end
    half = max(50, div(timeout, 2))
    dropped = Burst.drain(config.burst)
    if dropped > 0, do: Logs.say_dropped(config, dropped)

    if config.metrics != :off, do: Reporter.send_now(reading, min(half, left.()))

    # the spans still in OpenTelemetry's batch
    task = Task.async(fn -> Bridge.call(:flush, [half]) end)
    _ = Task.yield(task, min(half, left.())) || Task.shutdown(task, :brutal_kill)

    done = Lanes.flush(left.())
    if not done, do: :ets.insert(:fita_sh_state, {:waited, now(), now() - started})
    done
  end

  @doc """
  The `flush` at the end of the app, minus what the app itself has just waited. With Fita silent, the
  `FitaSh.flush/1` at the end of a script and this one, right after it, would wait the 2 s twice.
  """
  @spec last_flush(non_neg_integer()) :: boolean()
  def last_flush(timeout \\ 2000) do
    waited =
      case :ets.lookup(:fita_sh_state, :waited) do
        [{_key, at, ms}] -> if now() - at < 1000, do: ms, else: 0
        [] -> 0
      end

    flush(max(0, timeout - waited), :last)
  end

  defp now, do: System.monotonic_time(:millisecond)
end
