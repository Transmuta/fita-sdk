defmodule FitaSh.Tracing.Phoenix do
  @moduledoc """
  Phoenix and LiveView in the trace, through the `:telemetry` events they already emit:

    * **the route**: on `[:phoenix, :router_dispatch, :start]`, the request's span gets the route
      (`http.route`), the name `GET /orders/:id` and the controller and the action (`phoenix.plug`,
      `phoenix.action`);
    * **a server other than Bandit** (Cowboy): without Bandit's span, Phoenix's endpoint
      (`[:phoenix, :endpoint, :start | :stop]`) opens and closes the request's span, with the caller's
      `traceparent`, and an error that escapes the router closes it with the error;
    * **LiveView**: `mount`, `handle_params` and `handle_event` (and the `handle_event` of a component)
      become spans, inside the request on the first render and in the LiveView process afterwards, each
      event a trace. The parameters aren't sent: they are what the user typed.
  """

  alias FitaSh.Fields
  alias FitaSh.Tracing.{ServerSpan, Spans}

  @live_callbacks [:mount, :handle_params, :handle_event]

  @doc "Attaches the events."
  def setup do
    live =
      for(callback <- @live_callbacks, stage <- [:start, :stop, :exception]) do
        [:phoenix, :live_view, callback, stage]
      end ++
        for stage <- [:start, :stop, :exception] do
          [:phoenix, :live_component, :handle_event, stage]
        end

    Spans.attach(
      {__MODULE__, :requests},
      [
        [:phoenix, :endpoint, :start],
        [:phoenix, :endpoint, :stop],
        [:phoenix, :router_dispatch, :start],
        [:phoenix, :router_dispatch, :exception]
      ],
      &__MODULE__.handle/4
    )

    Spans.attach({__MODULE__, :live}, live, &__MODULE__.handle/4)
  end

  @doc false
  def handle(event, _measurements, meta, _config) do
    if not Spans.instrumented_elsewhere?(event), do: on(event, meta)
    :ok
  catch
    _kind, _reason -> :ok
  end

  # The endpoint opens the span only when nobody has (Cowboy, without its own instrumentation).
  defp on([:phoenix, :endpoint, :start], %{conn: conn}) do
    if ServerSpan.current() == nil and not Spans.valid?(:otel_tracer.current_span_ctx()),
      do: Spans.put(:endpoint, ServerSpan.open(conn))
  end

  defp on([:phoenix, :endpoint, :stop], %{conn: conn}),
    do: finish_endpoint(&ServerSpan.respond(&1, conn))

  # With Bandit, the error already arrives through its span. Without it, the endpoint doesn't announce
  # the end when the error escapes: the span closes here, with the error.
  defp on([:phoenix, :router_dispatch, :exception], meta) do
    reason =
      case meta[:reason] do
        %{__struct__: Plug.Conn.WrapperError, reason: inner} -> inner
        other -> other
      end

    finish_endpoint(&ServerSpan.fail(&1, meta[:kind] || :error, reason))
  end

  defp on([:phoenix, :router_dispatch, :start], meta) do
    with span when span != nil <- ServerSpan.current() do
      if is_binary(meta[:route]), do: ServerSpan.put_route(span, meta.conn.method, meta[:route])

      if is_atom(meta[:plug]),
        do: :otel_span.set_attribute(span, "phoenix.plug", inspect(meta[:plug]))

      if is_atom(meta[:plug_opts]),
        do: :otel_span.set_attribute(span, "phoenix.action", Atom.to_string(meta[:plug_opts]))
    end
  end

  # ----- LiveView and its component -----

  defp on([:phoenix, kind, callback, :start], %{telemetry_span_context: ref} = meta)
       when kind in [:live_view, :live_component] do
    view = if kind == :live_component, do: meta[:component], else: meta[:socket] && meta.socket.view
    view = view && inspect(view)

    attributes =
      %{"live_view.callback" => Atom.to_string(callback)}
      |> Fields.put_if("live_view.view", view)
      |> Fields.put_if("live_view.event", Spans.present(meta[:event]))

    opts = %{kind: :internal, attributes: attributes}
    Spans.put({:live, ref}, Spans.start("#{view || "LiveView"}.#{callback}", opts))
  end

  defp on([:phoenix, kind, _callback, stage], %{telemetry_span_context: ref} = meta)
       when kind in [:live_view, :live_component] do
    with {_span, _token} = open <- Spans.take({:live, ref}) do
      Spans.finish(open, fn span ->
        if stage == :exception, do: Spans.error(span, meta[:kind] || :error, meta[:reason])
      end)
    end
  end

  defp finish_endpoint(annotate) do
    with {_span, _token} = open <- Spans.take(:endpoint) do
      ServerSpan.forget()
      Spans.finish(open, annotate)
    end
  end
end
