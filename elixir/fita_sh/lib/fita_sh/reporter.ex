defmodule FitaSh.Reporter do
  @moduledoc """
  The clock of the metrics: every minute, it reads the app's numbers (`FitaSh.Runtime`), closes the
  aggregator's period (`FitaSh.Metrics`) and puts an item in the queue for every 500 points.

  Nobody waits for this process to add up: it only closes the period. If it goes down, the supervision
  starts it again, and what was added stays in the tables, which aren't its own.
  """

  use GenServer

  alias FitaSh.{Client, Guard, Lane, Metrics, Runtime, Text}
  alias FitaSh.Metrics.Otlp

  @points_per_item 500

  @doc "What this process keeps of the configuration: without the key, which would show in the text of its crash."
  def config(config),
    do:
      Map.take(config, [:service, :env, :release, :hostname, :dry_run, :metrics, :metrics_interval])

  @doc "Starts the clock. `config` is the one from `config/1`."
  def start_link(config), do: GenServer.start_link(__MODULE__, config, name: __MODULE__)

  @doc """
  Closes the period now. `:app` doesn't read the app's numbers (the app's own `flush`: in a function
  that calls it on every request, they would go out on each one); `:last` reads them for the last time,
  only once.
  """
  @spec send_now(:app | :last, timeout()) :: :ok
  def send_now(reading, timeout) do
    GenServer.call(__MODULE__, {:send, reading}, timeout)
  catch
    # off, or too busy: what has been added goes out in the next send
    :exit, _reason -> :ok
  end

  @impl true
  def init(config) do
    Guard.enter()
    Guard.quiet()
    watched? = config.metrics == :all and not Runtime.serverless?()
    schedule(config)

    {:ok,
     %{
       config: config,
       started: System.os_time(:nanosecond),
       runtime: if(watched?, do: Runtime.start()),
       last_read?: false
     }}
  end

  @impl true
  def handle_call({:send, :app}, _from, s), do: {:reply, :ok, close_period(s)}

  def handle_call({:send, :last}, _from, %{last_read?: true} = s),
    do: {:reply, :ok, close_period(s)}

  def handle_call({:send, :last}, _from, s),
    do: {:reply, :ok, close_period(%{read(s) | last_read?: true})}

  @impl true
  def handle_info(:tick, s) do
    schedule(s.config)
    {:noreply, s |> read() |> close_period()}
  end

  def handle_info(_other, s), do: {:noreply, s}

  defp schedule(config), do: Process.send_after(self(), :tick, config.metrics_interval)

  defp read(%{runtime: nil} = s), do: s

  defp read(s) do
    {numbers, runtime} = Runtime.read(s.runtime)

    with %{} = m <- Metrics.running() do
      for {name, value, unit, labels} <- numbers,
          do: Metrics.record(m, name, value, labels, type: :gauge, unit: unit)
    end

    %{s | runtime: runtime}
  catch
    kind, reason -> failed(s, kind, reason)
  end

  defp close_period(s) do
    ended = System.os_time(:nanosecond)

    case Metrics.running() do
      nil -> :ok
      m -> m |> Metrics.drain() |> push(s, ended)
    end

    %{s | started: ended}
  catch
    kind, reason -> failed(s, kind, reason)
  end

  defp failed(s, kind, reason) do
    Guard.failed(:metrics, "in the metrics", kind, reason)
    s
  end

  defp push([], _s, _ended), do: :ok

  defp push(points, %{config: %{dry_run: true}}, _ended) do
    n = length(points)
    IO.puts("[fita] (development, not sent) #{n} #{if n == 1, do: "metric", else: "metrics"}")
  end

  defp push(points, s, ended) do
    resource = %{"attributes" => Otlp.attributes(resource(s.config))}

    for chunk <- Enum.chunk_every(points, @points_per_item) do
      item = %{
        "resource" => resource,
        "scopeMetrics" => [
          %{"scope" => Client.sdk(), "metrics" => Otlp.metrics(chunk, s.started, ended)}
        ]
      }

      Lane.push(:fita_sh_metrics, Text.encode!(item), 1)
    end

    :ok
  end

  # Who the metrics belong to: the service, the environment, the release and the machine (in a function,
  # without the machine: each instance would be a series).
  defp resource(config) do
    for {key, value} <- [
          {"service.name", config.service},
          {"deployment.environment.name", config.env},
          {"service.version", config.release},
          {"host.name", if(not Runtime.serverless?(), do: config.hostname)}
        ],
        is_binary(value),
        do: {key, value}
  end
end
