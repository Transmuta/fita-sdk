defmodule FitaSh.Tracing.Sweeper do
  @moduledoc """
  Every 5 s, decides the unsampled traces that have been waiting more than 60 s for the root span (the
  time limit of `FitaSh.Tracing.Tail`).
  """

  use GenServer

  alias FitaSh.Tracing.Tail

  @every 5_000

  @doc "Starts the clock. Called by the supervisor."
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    FitaSh.Guard.quiet()
    schedule()
    {:ok, nil}
  end

  @impl true
  def handle_info(:sweep, state) do
    Tail.sweep()
    schedule()
    {:noreply, state}
  end

  def handle_info(_other, state), do: {:noreply, state}

  defp schedule, do: Process.send_after(self(), :sweep, @every)
end
