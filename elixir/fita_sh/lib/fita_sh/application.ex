defmodule FitaSh.Application do
  @moduledoc """
  The `:fita_sh` application: starts the SDK's supervision and turns the SDK on with the configuration
  (`config :fita_sh, key: ..., service: ...`), with the environment variables on top. With no key at
  all, it warns once and stays off: `FitaSh.init/1` can still turn it on later.

  Nothing here takes the host app down: an error while starting becomes a warning, and the application
  starts anyway, with calls that do nothing.

  **An SDK process that goes down comes back, and the whole SDK comes back with it:**

    * the tables (the flag rules, the state and the metrics) belong to this application's process, and
      not to one that could go down: what was in memory is still there;
    * the order of the children follows the dependency (`:rest_for_one`): if `FitaSh.Running` goes
      down, `FitaSh.Client` starts again after it and puts back the processes it had;
    * the supervision never gives up (`never_give_up/0`). Only what was in the queue that went down is
      lost.
  """

  use Application

  @impl true
  def start(_type, _args) do
    _ = FitaSh.Http.start_profile()
    FitaSh.Client.tables()
    FitaSh.Metrics.tables()

    children = [FitaSh.Running, {Task.Supervisor, name: FitaSh.Tasks}, FitaSh.Client]
    opts = [strategy: :rest_for_one, name: FitaSh.Supervisor] ++ never_give_up()

    with {:ok, pid} <- Supervisor.start_link(children, opts) do
      if Application.get_env(:fita_sh, :autostart, true) do
        FitaSh.Client.start(Application.get_all_env(:fita_sh))
      end

      {:ok, pid}
    end
  end

  @doc """
  The restart limit of an SDK supervisor: one that can't be reached. A supervisor that gives up takes
  down the one above it, all the way to the application, and in a release an application that goes down
  takes the whole VM with it, host app included. It doesn't become a loop: starting an SDK process does
  nothing that could fail.
  """
  @spec never_give_up() :: keyword()
  def never_give_up, do: [max_restarts: 1_000_000, max_seconds: 1]

  # Also when the supervision goes down for good: nothing stays attached to the app's `Logger` or
  # `:telemetry`, and an application that starts again doesn't find the old configuration.
  @impl true
  def stop(_state) do
    FitaSh.Client.disconnect()
    FitaSh.KeyFilter.remove()
  end

  # The end of the VM (System.stop, SIGTERM): waits up to 2 s for the rest to be sent, before the
  # supervision stops. The applications that depend on this one have already stopped, and what they
  # wrote while stopping goes too.
  @impl true
  def prep_stop(state) do
    case FitaSh.Client.config() do
      %{flush_on_exit: true} -> FitaSh.Client.last_flush()
      _other -> :ok
    end

    state
  catch
    _kind, _reason -> state
  end
end
