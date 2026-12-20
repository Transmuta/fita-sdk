defmodule FitaSh.Running do
  @moduledoc """
  The processes of the running SDK: the queues, the clock of the metrics, the fetching of the rules and
  the one that watches the script. `FitaSh.Client` starts them in `init` and stops them in `close`; what
  goes down on its own comes back from here.
  """

  use DynamicSupervisor

  alias FitaSh.Application, as: App

  @doc "Starts the supervisor, empty. Called by the application."
  def start_link(_opts), do: DynamicSupervisor.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(nil), do: DynamicSupervisor.init([strategy: :one_for_one] ++ App.never_give_up())

  @doc """
  Starts an SDK process, if it isn't up already. Raises if its name belongs to another one.
  """
  @spec start_child(Supervisor.child_spec() | {module(), term()} | module()) :: :ok
  def start_child(spec) do
    case DynamicSupervisor.start_child(__MODULE__, spec) do
      {:ok, _pid} -> :ok
      {:error, {:already_started, pid}} -> if not child?(pid), do: replace(pid, spec)
    end

    :ok
  end

  defp child?(pid),
    do: Enum.any?(DynamicSupervisor.which_children(__MODULE__), &match?({_, ^pid, _, _}, &1))

  # The owner of the name belongs to an earlier supervisor, which died, and is dying with it.
  defp replace(pid, spec) do
    ref = Process.monitor(pid)

    receive do
      {:DOWN, ^ref, :process, ^pid, _reason} -> start_child(spec)
    after
      1000 -> raise "there is already another process with the name of one of the SDK's"
    end
  end

  @doc "Stops them all."
  @spec stop_children() :: :ok
  def stop_children do
    for {_id, pid, _type, _modules} <- DynamicSupervisor.which_children(__MODULE__),
        do: DynamicSupervisor.terminate_child(__MODULE__, pid)

    :ok
  end
end
