defmodule FitaSh.Tracing.Processor do
  @moduledoc """
  The OpenTelemetry span processor that delivers to Fita.

    * **the routine nobody is behind** (the health probe, the passes of Oban's plugins, a query with no request
      or job behind it) is left out whole, from its root span (`FitaSh.Tracing.Routine`), and **the refusal of a
      validation** goes without the failure (`FitaSh.Tracing.Refusal`);

    * **at the start of a span**, it keeps which one is the root span of each trace in this VM (the
      request's: the first one without a local parent, or the server one). The user and the flag
      variants the SDK puts on the active span also go to the root, when it goes out (`put_root/3`);
    * **at the end**, a sampled span goes out right away (`FitaSh.Tracing.Delivery`), and an unsampled
      one waits for the end of the trace (`FitaSh.Tracing.Tail`), which goes whole if any of its spans
      had an error. An error is the `:error` status, the `error.type` attribute, the `exception` event
      or a server span with `http.response.status_code` (or the old `http.status_code`) of 500 and up.
      With `sample_rate` 1, nothing waits.

  It only uses what OpenTelemetry offers a processor: the `:otel_span_processor` behaviour, configured
  by the app in `config :opentelemetry, processors: [...]`, and the span record it hands over. Nothing
  from here reaches the app: every error is swallowed, and a span that couldn't be converted is left
  out.
  """

  @behaviour :otel_span_processor

  import Bitwise
  import FitaSh.Tracing.SpanRecord, only: [span: 1, event: 1, status: 1]

  alias FitaSh.Tracing.{Delivery, Refusal, Routine, SpanRecord, Tail}

  @roots :fita_sh_tracing_roots
  @root_attributes :fita_sh_tracing_root_attributes
  @max_roots 10_000

  @doc "Creates the tables. Called by the application."
  def tables do
    for {name, type} <-
          [{@roots, :set}, {@root_attributes, :set}] ++
            Tail.tables() ++ Delivery.tables() ++ Routine.tables(),
        :ets.whereis(name) == :undefined,
        do: :ets.new(name, [type, :named_table, :public, write_concurrency: true])

    :ok
  end

  @impl true
  def on_start(_ctx, span, _config) do
    if not Routine.start?(span), do: track_root(span)
    span
  catch
    _kind, _reason -> span
  end

  @impl true
  def on_end(span, _config) do
    if Routine.ended?(span), do: true, else: deliver(Refusal.unmark(span))
  catch
    _kind, _reason -> true
  end

  defp deliver(span) do
    span(trace_id: trace_id, span_id: span_id, trace_flags: flags) = span
    root? = :ets.lookup_element(@roots, trace_id, 2, nil) == span_id
    item = {span, if(root?, do: take_root(trace_id), else: %{})}

    case Tail.decided(trace_id) do
      :send ->
        Delivery.deliver([item])

      # the trace was already left out: an error that arrives later stays with it, and doesn't go half-way
      :drop ->
        :ok

      nil when is_integer(flags) and (flags &&& 1) == 0 ->
        Tail.hold(trace_id, item, error?(span), root?)

      nil ->
        Delivery.deliver([item])
    end

    true
  end

  @impl true
  def force_flush(_config) do
    Delivery.deliver([])
    :ok
  catch
    _kind, _reason -> :ok
  end

  # The error: the status, the `error.type`, the `exception` event or the 5xx of a server span (a client
  # one with 5xx only counts with the status).
  defp error?(span(status: status(code: :error))), do: true

  defp error?(span(kind: kind, attributes: attributes, events: events)) do
    attributes = SpanRecord.attributes(attributes)

    Map.has_key?(attributes, "error.type") or Map.has_key?(attributes, :"error.type") or
      Enum.any?(SpanRecord.events(events), &exception?/1) or
      (kind == :server and server_error?(attributes))
  end

  defp server_error?(attributes) do
    code =
      Enum.find_value(
        [
          "http.response.status_code",
          :"http.response.status_code",
          "http.status_code",
          :"http.status_code"
        ],
        &Map.get(attributes, &1)
      )

    case code do
      n when is_integer(n) -> n >= 500
      text when is_binary(text) -> match?({n, ""} when n >= 500, Integer.parse(text))
      _other -> false
    end
  end

  defp exception?(event(name: name)), do: name in ["exception", :exception]
  defp exception?(_event), do: false

  # ----- the root span -----

  @doc """
  An attribute for the root span of the trace `trace_id`, added to it when it goes out. Without a known
  root (the trace started outside this VM and there is no server span), does nothing.
  """
  @spec put_root(non_neg_integer(), String.t(), term()) :: :ok
  def put_root(trace_id, key, value) do
    if :ets.member(@roots, trace_id) do
      attributes = :ets.lookup_element(@root_attributes, trace_id, 2, %{})
      :ets.insert(@root_attributes, {trace_id, Map.put(attributes, key, value)})
    end

    :ok
  catch
    _kind, _reason -> :ok
  end

  defp track_root(span) do
    span(
      trace_id: trace_id,
      span_id: span_id,
      parent_span_id: parent,
      parent_span_is_remote: remote,
      kind: kind,
      is_recording: recording
    ) = span

    local_root = parent in [nil, :undefined] or remote == true

    if recording == true and (local_root or kind == :server) do
      if :ets.info(@roots, :size) >= @max_roots do
        :ets.delete_all_objects(@roots)
        :ets.delete_all_objects(@root_attributes)
      end

      :ets.insert_new(@roots, {trace_id, span_id})
    end
  end

  # the attributes the SDK kept for the root, which is going out
  defp take_root(trace_id) do
    :ets.delete(@roots, trace_id)

    case :ets.take(@root_attributes, trace_id) do
      [{_trace_id, attributes}] -> attributes
      [] -> %{}
    end
  end
end
