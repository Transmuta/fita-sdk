defmodule FitaSh.Tracing.Processor do
  @moduledoc """
  The OpenTelemetry span processor that delivers to Fita.

    * **the routine nobody is behind** (the health probe, the passes of Oban's plugins, a query with no request
      or job behind it) is left out whole, from its root span (`FitaSh.Tracing.Routine`), and **the refusal of a
      validation** goes without the failure (`FitaSh.Tracing.Refusal`);

    * **at the start of a span**, it keeps which root it is under in this VM: the request's or the job's (the
      one without a local parent, or the server one). A trace can have several: the requests of one page, and
      the job a request queued. The user and the flag variants the SDK puts on the active span also go to its
      root, when it goes out (`put_root/3`);
    * **at the end**, a sampled span goes out right away (`FitaSh.Tracing.Delivery`), and an unsampled
      one waits for the end of its root (`FitaSh.Tracing.Tail`), and they all go if any of them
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

  alias FitaSh.Tracing.{Delivery, Oban, Refusal, Routine, SpanRecord, Tail}

  @roots :fita_sh_tracing_roots
  @root_attributes :fita_sh_tracing_root_attributes
  @max_roots 50_000
  @ended :"$fita_sh_span_ended"

  @doc "Creates the tables. Called by the application."
  def tables do
    for {name, type} <-
          [{@roots, :set}, {@root_attributes, :set}] ++
            Tail.tables() ++ Delivery.tables() ++ Routine.tables() ++ Oban.tables(),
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
    span(span_id: span_id) = span

    # a processor written twice in the app's list is called twice in a row, in the process that ends the span
    if Process.put(@ended, span_id) == span_id or Routine.ended?(span),
      do: true,
      else: deliver(Refusal.unmark(span))
  catch
    _kind, _reason -> true
  end

  defp deliver(span) do
    span(trace_id: trace_id, span_id: span_id, trace_flags: flags) = span
    root = :ets.lookup_element(@roots, span_id, 2, nil)
    :ets.delete(@roots, span_id)
    root? = root == span_id
    item = {span, if(root?, do: take_attributes(span_id), else: %{})}
    if root?, do: :ets.delete_object(@roots, {{:last, trace_id}, span_id})
    part = {trace_id, root}

    case Tail.decided(part) do
      :send ->
        Delivery.deliver([item])

      # it was already left out: an error that arrives later stays with it, and doesn't go half-way
      :drop ->
        :ok

      nil when is_integer(flags) and (flags &&& 1) == 0 ->
        Tail.hold(part, item, error?(span), root?)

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
  An attribute for the root of the active span `span_id`, added to it when it goes out. Without a known root,
  does nothing.
  """
  @spec put_root(non_neg_integer(), String.t(), term()) :: :ok
  def put_root(span_id, key, value) do
    with root when root != nil <- :ets.lookup_element(@roots, span_id, 2, nil) do
      attributes = :ets.lookup_element(@root_attributes, root, 2, %{})
      :ets.insert(@root_attributes, {root, Map.put(attributes, key, value)})
    end

    :ok
  catch
    _kind, _reason -> :ok
  end

  defp track_root(span(is_recording: true) = span) do
    span(trace_id: trace_id, span_id: span_id) = span

    if :ets.info(@roots, :size) >= @max_roots do
      :ets.delete_all_objects(@roots)
      :ets.delete_all_objects(@root_attributes)
    end

    case root_above(span) do
      :itself -> :ets.insert(@roots, [{span_id, span_id}, {{:last, trace_id}, span_id}])
      nil -> :ok
      root -> :ets.insert(@roots, {span_id, root})
    end
  end

  defp track_root(_not_recorded), do: :ok

  defp root_above(span(parent_span_id: parent)) when parent in [nil, :undefined], do: :itself

  # OpenTelemetry hands `is_remote` down to every descendant of a remote parent: it only says that the parent is out of
  # here for the kinds that receive work from outside
  defp root_above(span(parent_span_is_remote: true, kind: kind)) when kind in [:server, :consumer],
    do: :itself

  # one that starts after its parent ended is under the last root of the trace
  defp root_above(span(trace_id: trace_id, parent_span_id: parent) = span) do
    span(parent_span_is_remote: remote, kind: kind) = span

    :ets.lookup_element(@roots, parent, 2, nil) ||
      :ets.lookup_element(@roots, {:last, trace_id}, 2, nil) ||
      if(remote == true or kind == :server, do: :itself)
  end

  # the attributes the SDK kept for the root, which is going out
  defp take_attributes(root) do
    case :ets.take(@root_attributes, root) do
      [{_root, attributes}] -> attributes
      [] -> %{}
    end
  end
end
