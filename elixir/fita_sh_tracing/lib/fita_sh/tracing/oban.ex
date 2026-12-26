defmodule FitaSh.Tracing.Oban do
  @moduledoc """
  Each run of an Oban job becomes a trace, through the `[:oban, :job, *]` events: a consumer span
  (`MyApp.Charge process`) with the queue, the worker, the job id and the attempt. The job's arguments
  aren't sent: they are the data of the work, and of the user. The job's database queries and HTTP calls
  join the same trace, and its logs and error carry the `trace_id`.

  **The job goes on in the trace of whoever queued it**: the request, the page or the job that inserted it. In the
  node that inserted it, by itself: this module keeps, in memory, which trace each job came from (the last 10,000).
  When the job can run in another node, or after a restart, the trace has to go in the job, in its `meta`, which is
  what `trace/1` does:

      %{order: order.id} |> MyApp.Charge.new() |> FitaSh.Tracing.Oban.trace() |> Oban.insert()

  A job nobody queued from inside a trace (a cron's, a loose script's) is a trace of its own.

  A job that fails sends the error (through `:fita_sh`) before the span closes, so that the error goes out
  with the trace and the trace with the error: the trace of a job with an error goes whole, even when it
  isn't sampled.
  """

  alias FitaSh.Tracing.{Routine, SpanRecord, Spans}

  @events [
    [:oban, :job, :start],
    [:oban, :job, :stop],
    [:oban, :job, :exception],
    [:oban, :engine, :insert_job, :stop],
    [:oban, :engine, :insert_all_jobs, :stop]
  ]

  @table :fita_sh_tracing_jobs
  @max_jobs 10_000

  @doc "The tables of this module: `{name, type}`."
  def tables, do: [{@table, :set}]

  @doc "Attaches the events."
  def setup, do: Spans.attach({__MODULE__, :jobs}, @events, &__MODULE__.handle/4)

  @doc """
  The job (the changeset of `MyWorker.new/2`, or a list of them) with the active trace in its `meta`, as
  `"traceparent"`. Without a trace, as it came.
  """
  @spec trace(changeset) :: changeset when changeset: term()
  def trace(jobs) when is_list(jobs), do: Enum.map(jobs, &trace/1)

  def trace(%{changes: %{} = changes} = changeset) do
    case origin() do
      nil ->
        changeset

      _origin ->
        meta = Map.put(changes[:meta] || %{}, "traceparent", FitaSh.Tracing.traceparent())
        %{changeset | changes: Map.put(changes, :meta, meta)}
    end
  catch
    _kind, _reason -> changeset
  end

  def trace(other), do: other

  @doc false
  def handle(event, _measurements, meta, _config) do
    if not Spans.instrumented_elsewhere?(event), do: on(event, meta)
    :ok
  catch
    _kind, _reason -> :ok
  end

  defp on([:oban, :job, :start], %{job: job} = meta) do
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

    # the trace is the one of whoever queued it, and not of where it runs (Oban's testing mode)
    opts = %{kind: :consumer, attributes: attributes}
    Spans.put(:job, Spans.start(parent(meta, job), "#{worker} process", opts))
  end

  defp on([:oban, :engine, :insert_job, :stop], %{job: job} = meta), do: remember(meta, [job])

  defp on([:oban, :engine, :insert_all_jobs, :stop], %{jobs: jobs} = meta) when is_list(jobs),
    do: remember(meta, jobs)

  defp on([:oban, :engine, _insert, :stop], _meta), do: :ok

  defp on([:oban, :job, :stop], meta) do
    # a job that failed keeps it, for the next attempt
    :ets.delete(@table, key(meta, meta[:job]))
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

  # ----- where the job came from -----

  # The active span, if it goes to Fita: a pass of Oban's Cron or a health probe that queues a job is left out of the
  # traces, and would take the job with it.
  defp origin do
    ctx = Spans.active()

    if Spans.valid?(ctx) and not Routine.left_out?(:otel_span.span_id(ctx)),
      do:
        {:otel_span.trace_id(ctx), :otel_span.span_id(ctx),
         if(SpanRecord.sampled?(ctx), do: 1, else: 0)}
  end

  # a unique job that already existed came from another request
  defp remember(meta, jobs) do
    with {_trace_id, _span_id, _flags} = origin <- origin() do
      if :ets.info(@table, :size) + length(jobs) > @max_jobs,
        do: :ets.delete_all_objects(@table)

      for job <- jobs,
          Map.get(job, :id) != nil and Map.get(job, :conflict?) != true,
          do: :ets.insert(@table, {key(meta, job), origin})
    end
  end

  defp key(meta, job), do: {meta[:conf] && Map.get(meta.conf, :name), job && Map.get(job, :id)}

  defp parent(meta, job) do
    context = :otel_ctx.new()

    case written(job) || :ets.lookup_element(@table, key(meta, job), 2, nil) do
      {trace_id, span_id, flags} ->
        remote = :otel_tracer.from_remote_span(trace_id, span_id, flags)
        :otel_tracer.set_current_span(context, remote)

      nil ->
        context
    end
  end

  # the `traceparent` in the job's meta, as `trace/1` and OpenTelemetry's own instrumentation write it
  defp written(%{meta: %{"traceparent" => text}}) when is_binary(text) do
    with [<<_version::16>>, <<_::256>> = trace, <<_::128>> = span, <<_::16>> = flags] <-
           String.split(text, "-"),
         {trace_id, ""} when trace_id > 0 <- Integer.parse(trace, 16),
         {span_id, ""} when span_id > 0 <- Integer.parse(span, 16),
         {flags, ""} <- Integer.parse(flags, 16) do
      {trace_id, span_id, rem(flags, 2)}
    else
      _not_one -> nil
    end
  end

  defp written(_job), do: nil

  defp put_state(span, meta) do
    if meta[:state],
      do: :otel_span.set_attribute(span, "oban.job.state", to_string(meta[:state]))
  end
end
