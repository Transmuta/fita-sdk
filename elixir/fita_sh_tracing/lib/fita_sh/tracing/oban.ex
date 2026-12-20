defmodule FitaSh.Tracing.Oban do
  @moduledoc """
  Each run of an Oban job becomes a trace, through the `[:oban, :job, *]` events: a consumer span
  (`MyApp.Charge process`) with the queue, the worker, the job id and the attempt. The job's arguments
  aren't sent: they are the data of the work, and of the user. The job's database queries and HTTP calls
  join the same trace, and its logs and error carry the `trace_id`.

  A job that fails sends the error (through `:fita_sh`) before the span closes, so that the error goes out
  with the trace and the trace with the error: the trace of a job with an error goes whole, even when it
  isn't sampled.
  """

  alias FitaSh.Tracing.Spans

  @events [[:oban, :job, :start], [:oban, :job, :stop], [:oban, :job, :exception]]

  @doc "Attaches the events."
  def setup, do: Spans.attach({__MODULE__, :jobs}, @events, &__MODULE__.handle/4)

  @doc false
  def handle(event, _measurements, meta, _config) do
    if not Spans.instrumented_elsewhere?(event), do: on(event, meta)
    :ok
  catch
    _kind, _reason -> :ok
  end

  defp on([:oban, :job, :start], %{job: job}) do
    worker = Map.get(job, :worker)
    id = Map.get(job, :id)

    attributes =
      %{
        "messaging.system" => "oban",
        "messaging.operation.type" => "process",
        "messaging.message.id" => id && to_string(id),
        "messaging.destination.name" => Map.get(job, :queue),
        "oban.job.worker" => worker,
        "oban.job.attempt" => Map.get(job, :attempt),
        "oban.job.max_attempts" => Map.get(job, :max_attempts),
        "oban.job.priority" => Map.get(job, :priority)
      }
      |> Map.reject(fn {_name, value} -> is_nil(value) end)

    # the job is a trace of its own, even when it runs inside another (Oban's testing mode)
    opts = %{kind: :consumer, attributes: attributes}
    Spans.put(:job, Spans.start(:otel_ctx.new(), "#{worker} process", opts))
  end

  defp on([:oban, :job, :stop], meta) do
    with {_span, _token} = open <- Spans.take(:job), do: Spans.finish(open, &put_state(&1, meta))
  end

  defp on([:oban, :job, :exception], meta) do
    case Spans.take(:job) do
      {_span, _token} = open ->
        Spans.finish(open, fn span ->
          # the error goes out with the span still open (only once, whether from here or from :fita_sh)
          FitaSh.Integrations.report_oban(meta)

          # with the SDK on, sending the error has already put the event and the error status on the span
          if FitaSh.Client.config() == nil,
            do: Spans.error(span, meta[:kind] || :error, meta[:reason])

          put_state(span, meta)
        end)

      nil ->
        FitaSh.Integrations.report_oban(meta)
    end
  end

  defp put_state(span, meta) do
    if meta[:state],
      do: :otel_span.set_attribute(span, "oban.job.state", to_string(meta[:state]))
  end
end
