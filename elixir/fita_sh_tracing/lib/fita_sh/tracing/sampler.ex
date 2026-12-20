defmodule FitaSh.Tracing.Sampler do
  @moduledoc """
  The sampling of the traces, which the app turns on in the OpenTelemetry configuration:

      config :opentelemetry, sampler: {FitaSh.Tracing.Sampler, %{}}

  **Sampling only decides the mark, and every span is recorded.** A sampled span goes out as always; an
  unsampled one waits for the end of the trace in `FitaSh.Tracing.Processor`, which sends it if any span
  of the trace had an error (a request with an error always becomes a whole trace) and drops it if none
  had. The child of a span in this VM follows the parent's mark; without a parent, or with a parent from
  outside (the `traceparent`), it samples by the `trace_id`: the last 52 bits below the rate, the cut in
  `contract/traces.json`, the same in every language. The mark of an incoming `traceparent` doesn't
  decide: the browser and the phone send every `traceparent` marked.

  The rate comes, in this order, from: `FITA_SAMPLE_RATE`, the `sample_rate` of `:fita_sh`
  (`FitaSh.init/1` or `config :fita_sh, sample_rate: 0.1`), the `rate` option here
  (`{FitaSh.Tracing.Sampler, %{rate: 0.1}}`), `config :fita_sh_tracing, sample_rate: 0.1`, and 1. It is
  read on every new trace: a `FitaSh.init/1` that comes after OpenTelemetry has started counts too.

  And the SDK's own requests stay out of tracing: the process that sends the data to Fita is marked, and
  no span is born in it. Without that, an instrumented HTTP client would turn each request into a span,
  which would become another request.
  """

  @behaviour :otel_sampler

  import Bitwise
  require Record

  alias FitaSh.{Client, Config, Guard}

  Record.defrecordp(
    :span_ctx,
    Record.extract(:span_ctx, from_lib: "opentelemetry_api/include/opentelemetry.hrl")
  )

  # the last 52 bits of the trace_id, and 2^52 as a float
  @tail 0xFFFFFFFFFFFFF
  @scale 4_503_599_627_370_496.0

  @impl true
  def setup(opts) do
    option = if is_map(opts), do: opts[:rate] || opts["rate"]
    %{fallback: rate(option)}
  end

  @impl true
  def description(_config), do: "FitaSh{sampled by trace_id, traces with errors kept whole}"

  @impl true
  def should_sample(ctx, trace_id, _links, _name, _kind, _attributes, config) do
    parent = :otel_tracer.current_span_ctx(ctx)
    tracestate = :otel_span.tracestate(parent)

    cond do
      Guard.quiet?() ->
        {:drop, [], tracestate}

      parent != :undefined and :otel_span.is_valid(parent) and not remote?(parent) ->
        {if(sampled?(parent), do: :record_and_sample, else: :record_only), [], tracestate}

      chosen?(trace_id, current(config)) ->
        {:record_and_sample, [], tracestate}

      true ->
        {:record_only, [], tracestate}
    end
  catch
    # this runs in the app's process, inside whoever opens the span: the trace is lost, and the app
    # carries on
    _kind, _reason -> {:drop, [], []}
  end

  defp sampled?(ctx), do: (span_ctx(ctx, :trace_flags) &&& 1) == 1
  defp remote?(ctx), do: span_ctx(ctx, :is_remote) == true

  @doc """
  Whether the trace `trace_id` is sampled at the rate `rate`: the last 52 bits of the `trace_id` (the
  last 13 hexadecimal digits) below `rate` × 2^52. A rate of 1 or more samples everything; 0 or less,
  nothing. It is the cut in `contract/traces.json`, the same in every language.
  """
  @spec chosen?(non_neg_integer(), number()) :: boolean()
  def chosen?(_trace_id, rate) when rate >= 1, do: true
  def chosen?(_trace_id, rate) when rate <= 0, do: false
  def chosen?(trace_id, rate) when is_integer(trace_id), do: (trace_id &&& @tail) < rate * @scale
  def chosen?(_trace_id, _rate), do: false

  defp current(config) do
    case Client.config() do
      %{sample_rate: rate} when is_float(rate) -> rate
      _other -> Map.get(config, :fallback, 1.0)
    end
  end

  @doc "The fraction of requests that become traces, without `:fita_sh`: the variable, the option, the configuration."
  @spec rate(term()) :: float()
  def rate(option \\ nil) do
    rate =
      case Config.env("FITA_SAMPLE_RATE") || option ||
             Application.get_env(:fita_sh_tracing, :sample_rate) do
        number when is_number(number) -> number
        text when is_binary(text) -> parse(text)
        _none -> 1.0
      end

    min(1.0, max(0.0, rate * 1.0))
  end

  defp parse(text) do
    case Float.parse(text) do
      {number, ""} -> number
      _not_a_number -> 1.0
    end
  end
end
