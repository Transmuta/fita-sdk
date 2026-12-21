defmodule FitaSh.Requests do
  @moduledoc """
  The duration of each request the app receives, as `http.server.request.duration` (OpenTelemetry),
  through the `:telemetry` events that Bandit, Phoenix and `Plug.Router` already emit. It doesn't depend
  on them, nor on the traces: a request that isn't sampled is measured too.

    * **Bandit does the measuring** (`[:bandit, :request, :stop]`), until the response has fully gone out.
      Without it (Cowboy), Phoenix's endpoint does (`[:phoenix, :endpoint, :stop]`), until the response
      starts to go out; an app with only Plug and Cowboy isn't measured;
    * **the route is the template** (`/orders/:id`), from Phoenix's router or from `Plug.Router`. The
      URL never becomes a label: it has the id of each order, would make one series per request and
      would take to Fita whatever the user wrote in it. Without a router, the label isn't sent;
    * **a caller that gave up** counts, without the status, when Bandit notices the connection dropped.
      It only notices when writing, and sometimes not even then: a response that fit in the connection's
      buffer counts with its status;
    * **the websocket** (LiveView) isn't measured: the connection lasts as long as the conversation does.

  The route and who measures stay in the dictionary of the process that serves the request, from start
  to end.
  """

  alias Plug.Conn.Status

  # Plug is the app's: it is only reached from one of its events
  @compile {:no_warn_undefined, [Plug.Exception, Status]}

  alias FitaSh.{Client, Guard, Metrics, Routine}

  @handler __MODULE__
  # this process's request: {who measures (:bandit or :phoenix), start, route}
  @current :"$fita_sh_request"
  @methods ~w(GET HEAD POST PUT DELETE CONNECT OPTIONS TRACE PATCH)

  @events [
    [:bandit, :request, :start],
    [:bandit, :request, :stop],
    [:bandit, :request, :exception],
    [:phoenix, :endpoint, :start],
    [:phoenix, :endpoint, :stop],
    [:phoenix, :error_rendered],
    [:phoenix, :router_dispatch, :start],
    [:plug, :router_dispatch, :start]
  ]

  @doc "The events this module reads."
  def events, do: @events

  @doc "The name of the handler in `:telemetry`."
  def handler, do: @handler

  @doc """
  The labels of a request. An unknown method becomes `_OTHER`: it comes from the caller, and each
  made-up one would be a series.
  """
  @spec labels(term(), term(), term()) :: [{String.t(), String.t()}]
  def labels(method, route, status) do
    [{"http.request.method", method(method)}] ++
      if(is_binary(route) and route != "", do: [{"http.route", route}], else: []) ++
      if(is_integer(status),
        do: [{"http.response.status_code", Integer.to_string(status)}],
        else: []
      )
  end

  defp method(method) when method in @methods, do: method

  defp method(method) when is_binary(method) do
    upper = String.upcase(method)
    if upper in @methods, do: upper, else: "_OTHER"
  end

  defp method(_method), do: "_OTHER"

  @doc false
  def handle(event, measurements, meta, _config) do
    on(event, measurements, meta)
    :ok
  catch
    kind, reason -> Guard.failed(:requests, "when measuring the request", kind, reason)
  end

  defp on([:bandit, :request, :start], measurements, _meta),
    do: Process.put(@current, {:bandit, measurements[:monotonic_time] || now(), nil})

  defp on([_library, :router_dispatch, :start], _measurements, %{route: route}) do
    # a router inside another: the inner one's route stands, as in the span of the traces
    case Process.get(@current) do
      {who, started, _outer} -> Process.put(@current, {who, started, route})
      nil -> :ok
    end
  end

  # the exception doesn't bring the duration, so it comes from the start
  defp on([:bandit, :request, stage], measurements, meta) when stage in [:stop, :exception] do
    case {Process.delete(@current), meta} do
      {{:bandit, started, route}, %{conn: conn}} ->
        finish(conn, route, status(stage, meta), measurements[:duration] || now() - started)

      # a request Bandit couldn't even parse has no conn
      _other ->
        :ok
    end
  end

  defp on([:phoenix, :endpoint, :start], _measurements, _meta) do
    if not match?({:bandit, _started, _route}, Process.get(@current)),
      do: Process.put(@current, {:phoenix, now(), nil})
  end

  defp on([:phoenix, :endpoint, :stop], _measurements, %{conn: conn}),
    do: finish_phoenix(conn, conn.status)

  # an error that escapes the router doesn't get the endpoint's stop: the error page stands for it
  defp on([:phoenix, :error_rendered], _measurements, %{conn: conn, status: status}),
    do: finish_phoenix(conn, status)

  defp on(_event, _measurements, _meta), do: :ok

  defp finish_phoenix(conn, status) do
    case Process.get(@current) do
      {:phoenix, started, route} ->
        Process.delete(@current)
        finish(conn, route, status, now() - started)

      _bandit_or_nothing ->
        :ok
    end
  end

  defp now, do: System.monotonic_time()

  # the health probe and the metrics scrape aren't requests anybody made (`FitaSh.Routine`)
  defp ignored do
    case Client.config() do
      %{ignore_paths: paths} -> paths
      _off -> Routine.default_paths()
    end
  end

  # Bandit gives the stop's error when the connection dropped: nobody got the response
  defp status(:stop, %{error: _reason}), do: nil
  defp status(:stop, %{conn: conn}), do: conn.status

  # the response of an error that escaped goes out after this event, with the status the exception gives
  defp status(:exception, meta) do
    code = Plug.Exception.status(meta[:exception])
    if is_integer(code), do: code, else: Status.code(code)
  rescue
    UndefinedFunctionError -> 500
  end

  defp finish(_conn, _route, 101, _duration), do: :ok

  defp finish(conn, route, status, duration) do
    with %{} = m <- Metrics.running(),
         false <- Routine.ignored?(Map.get(conn, :request_path), ignored()) do
      seconds = System.convert_time_unit(duration, :native, :nanosecond) / 1.0e9
      Metrics.record_request(m, method(conn.method), route, status, seconds)
    end
  end
end
