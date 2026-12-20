defmodule FitaSh.Tracing.Bandit do
  @moduledoc """
  Each request that Bandit (Phoenix's default HTTP server) receives becomes a server span
  (`FitaSh.Tracing.ServerSpan`), through the `[:bandit, :request, *]` events of `:telemetry`, in the
  process that serves the request.
  """

  alias FitaSh.Tracing.{ServerSpan, Spans}

  @events [[:bandit, :request, :start], [:bandit, :request, :stop], [:bandit, :request, :exception]]

  @doc "Attaches the instrumentation. Without `:telemetry` (without Bandit), does nothing."
  def setup, do: Spans.attach({__MODULE__, :requests}, @events, &__MODULE__.handle/4)

  @doc false
  def handle([:bandit, :request, stage] = event, _measurements, meta, _config) do
    if stage != :start or not Spans.instrumented_elsewhere?(event), do: on(stage, meta)
    :ok
  catch
    _kind, _reason -> :ok
  end

  defp on(:start, %{telemetry_span_context: ref} = meta) do
    # the context left by the previous request with an error (see :exception) goes away first
    with token when token != nil <- Spans.take(:stale), do: :otel_ctx.detach(token)
    Spans.put({:request, ref}, ServerSpan.open(meta[:conn]))
  end

  defp on(:stop, %{telemetry_span_context: ref} = meta) do
    with {_span, _token} = open <- Spans.take({:request, ref}) do
      ServerSpan.forget()

      Spans.finish(open, fn span ->
        if meta[:conn], do: ServerSpan.respond(span, meta[:conn])
        if meta[:error], do: :otel_span.set_status(span, :error, to_string(meta[:error]))
      end)
    end
  end

  # Bandit logs the crash (the error the SDK sends) right after this event, in the same process: the
  # context stays until the next request, so that the error carries the trace.
  defp on(:exception, %{telemetry_span_context: ref} = meta) do
    with {span, token} <- Spans.take({:request, ref}) do
      ServerSpan.forget()
      Spans.put(:stale, token)

      try do
        ServerSpan.fail(span, meta[:kind] || :error, meta[:exception])
      after
        :otel_span.end_span(span)
      end
    end
  end
end
