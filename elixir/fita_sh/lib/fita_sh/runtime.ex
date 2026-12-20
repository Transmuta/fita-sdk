defmodule FitaSh.Runtime do
  @moduledoc """
  The app's numbers, with OpenTelemetry's names: the CPU and the memory of the system process, and the
  BEAM's (the processes, the memory by type and the schedulers' queue). Only what the standard library
  already measures, read once per send.

  The machine's (`system.*`) are left out: inside a container, the app sees the host's CPU and memory,
  and each one would send the numbers of the whole machine as if they were its own. The collector, which
  runs on the machine, sends those.

  The CPU and the memory come from Linux's `/proc`. Elsewhere, the memory is the BEAM's
  (`:erlang.memory(:total)`), and the CPU, only that of user code, without the system's
  (`:erlang.statistics(:runtime)`).
  """

  alias FitaSh.Config

  # how many ms a /proc tick is worth: Linux counts the CPU at 100 per second for whoever reads it from
  # here
  @tick 10
  @memory_types [:processes, :binary, :ets, :atom, :code]

  @type t :: %{cpu: non_neg_integer(), at: integer()}
  @type number_read :: {String.t(), number(), String.t(), map()}

  @doc "Starts measuring: the CPU comes from the difference between two readings."
  @spec start() :: t()
  def start, do: %{cpu: cpu_ms(), at: now()}

  @doc "The current numbers, `{name, value, unit, labels}`."
  @spec read(t()) :: {[number_read()], t()}
  def read(before) do
    current = start()

    {cpu(before, current) ++
       [
         {"process.memory.usage", resident() || :erlang.memory(:total), "By", %{}},
         {"beam.process.count", :erlang.system_info(:process_count), "", %{}},
         {"beam.run_queue.length", :erlang.statistics(:total_run_queue_lengths), "", %{}}
       ] ++ beam_memory(), current}
  end

  # from 0 to 1, over the cores the BEAM can use (the schedulers already follow the container's limit)
  defp cpu(before, current) do
    available = (current.at - before.at) * :erlang.system_info(:schedulers_online)

    if available > 0 do
      used = (current.cpu - before.cpu) / available
      [{"process.cpu.utilization", used |> max(0.0) |> min(1.0), "1", %{}}]
    else
      []
    end
  end

  # the types don't overlap, and add up to the total
  defp beam_memory do
    memory = :erlang.memory()
    known = Enum.map(@memory_types, &{&1, memory[&1]})
    other = memory[:total] - Enum.sum(Keyword.values(known))

    for {type, bytes} <- known ++ [other: max(0, other)],
        do: {"beam.memory.used", bytes, "By", %{"beam.memory.type" => Atom.to_string(type)}}
  end

  defp cpu_ms do
    with {:ok, text} <- File.read("/proc/self/stat"),
         # the program's name, in parentheses, can have a space
         [_, rest] <- String.split(text, ") ", parts: 2),
         fields = String.split(rest, " "),
         {user, ""} <- Integer.parse(Enum.at(fields, 11, "")),
         {system, ""} <- Integer.parse(Enum.at(fields, 12, "")) do
      (user + system) * @tick
    else
      _not_linux -> :runtime |> :erlang.statistics() |> elem(0)
    end
  end

  defp resident do
    with {:ok, text} <- File.read("/proc/self/status"),
         [_, kb] <- Regex.run(~r/^VmRSS:\s+(\d+) kB/m, text) do
      String.to_integer(kb) * 1024
    else
      _not_linux -> nil
    end
  end

  defp now, do: System.monotonic_time(:millisecond)

  # where the process is a function that freezes between calls, and each instance has a machine name
  @serverless ~w(AWS_LAMBDA_FUNCTION_NAME VERCEL K_SERVICE FUNCTIONS_WORKER_RUNTIME NETLIFY)

  @doc "Is the app running in a function (Lambda, Cloud Run…)?"
  @spec serverless?() :: boolean()
  def serverless?, do: Enum.any?(@serverless, &(Config.env(&1) != nil))
end
