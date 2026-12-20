defmodule FitaSh.Tracing do
  @moduledoc """
  The traces of the Fita SDK for Elixir (`:fita_sh_tracing`), through OpenTelemetry.

  OpenTelemetry belongs to the app, which delivers the spans to Fita through OpenTelemetry's public
  configuration (`FitaSh.Tracing.Processor` and `FitaSh.Tracing.Sampler`). Each request Bandit receives
  becomes a span (`FitaSh.Tracing.Bandit`), and whatever the app has of Phoenix, LiveView, Ecto, Oban,
  Finch (and Req, which uses Finch) and Tesla joins the same trace through the `:telemetry` events those
  libraries already emit (`FitaSh.Tracing.Phoenix`, `FitaSh.Tracing.Ecto`, `FitaSh.Tracing.Oban`,
  `FitaSh.Tracing.Http`), with no new dependency. A library the app already instruments with one from
  OpenTelemetry (`opentelemetry_ecto`…) keeps that one. Inside the trace, `:fita_sh` connects the rest:
  the logs and errors carry the `trace_id`, and the active span and the root span of the request carry
  the user of `FitaSh.with_user/2` (`enduser.id`) and the variant of each flag checked (`flag.<name>`),
  which is what lets Fita compare errors and slowness by variant.

  The spans go out through the main package's queue, key and redaction, without a second network path.
  This module is the bridge `:fita_sh` calls; nothing here raises into the app.
  """

  @behaviour FitaSh.Bridge

  alias FitaSh.Tracing.{Processor, Spans}

  @impl true
  def current do
    ctx = Spans.active()
    if Spans.valid?(ctx), do: {:otel_span.hex_trace_id(ctx), :otel_span.hex_span_id(ctx)}
  end

  @impl true
  def on_flag(name, variant), do: on_active(fn ctx -> set(ctx, "flag." <> name, variant) end)

  @impl true
  def on_user(id), do: on_active(fn ctx -> set(ctx, "enduser.id", id) end)

  @impl true
  def on_error(exception, stacktrace) do
    ctx = Spans.active()

    if :otel_span.is_recording(ctx), do: Spans.error(ctx, :error, exception, stacktrace)
    :ok
  end

  @impl true
  def flush(_timeout) do
    Processor.force_flush(%{})
  end

  # The active span of the process, or that of the task's creator (Task.async and the like).
  defp on_active(fun) do
    ctx = Spans.active()

    if :otel_span.is_recording(ctx), do: fun.(ctx)
    :ok
  end

  # on the active span, and on the request's root one when it goes out
  defp set(ctx, key, value) do
    :otel_span.set_attribute(ctx, key, value)
    Processor.put_root(:otel_span.trace_id(ctx), key, value)
  end
end
