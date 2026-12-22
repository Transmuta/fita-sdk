defmodule FitaSh.Tracing.ServerSpan do
  @moduledoc """
  The span of the request the app receives, opened by whoever sees it first: Bandit, or Phoenix's
  endpoint without it. It stays active while the request runs, and the logs, errors, user and flags
  inside it land in the same trace, which continues the caller's when the request brings the
  `traceparent` (W3C).

  The attributes follow OpenTelemetry's conventions (`http.request.method`, `url.path`, `url.query`,
  `http.response.status_code`, `http.route`…) and go through the SDK's redaction before going out: the
  `?token=` of a URL becomes `[redacted]`.
  """

  # Plug is the app's: it is only reached when it is loaded
  @compile {:no_warn_undefined, [Plug.Exception, Plug.Conn.Status]}

  alias FitaSh.{Client, Fields, Redact}
  alias FitaSh.Tracing.Spans
  alias Plug.Conn.Status

  @key :"$fita_sh_server_span"

  @doc "The server span of this process's request, or `nil`."
  @spec current() :: tuple() | nil
  def current, do: Process.get(@key)

  @doc "This process's request is over."
  def forget, do: Process.delete(@key)

  @doc "Opens the span of the request. Without `conn`, the server couldn't even parse the request."
  @spec open(map() | nil) :: Spans.open()
  def open(conn) do
    headers = if conn, do: conn.req_headers, else: []
    parent = :otel_propagator_text_map.extract_to(:otel_ctx.get_current(), headers)
    name = if conn, do: conn.method, else: "HTTP"
    attributes = if conn, do: attributes(conn), else: %{}
    {span, _token} = open = Spans.start(parent, name, %{kind: :server, attributes: attributes})
    Process.put(@key, span)
    open
  end

  @doc "The response on the span: the status and the name from the route that served it."
  @spec respond(tuple(), map()) :: :ok
  def respond(span, conn) do
    Spans.put_status(span, conn.status)

    case conn.private do
      %{phoenix_route: route} when is_binary(route) -> put_route(span, conn.method, route)
      %{plug_route: {route, _fun}} when is_binary(route) -> put_route(span, conn.method, route)
      _no_route -> :ok
    end
  end

  @doc "The route on the span and in its name: `GET /orders/:id`."
  @spec put_route(tuple(), String.t(), String.t()) :: :ok
  def put_route(span, method, route) do
    :otel_span.set_attribute(span, "http.route", route)
    :otel_span.update_name(span, "#{method} #{route}")
    :ok
  end

  @doc """
  The error that escaped the request: the caller gets the status the exception gives (`Plug.Exception`), a 500
  by default. One with a status below 500 (the invalid input, the route that doesn't exist, the `plug_status` the
  app's exception declares) is the caller's mistake and not a failure: it goes as the status, with the exception
  in `refusal.type` and `refusal.message`.
  """
  @spec fail(tuple(), term(), term()) :: :ok
  def fail(span, kind, reason) do
    case status(kind, reason) do
      code when code < 500 ->
        :otel_span.set_attributes(span, %{
          "http.response.status_code" => code,
          "refusal.type" => inspect(reason.__struct__),
          "refusal.message" =>
            Spans.present(Redact.exception_message(reason, Client.policy())) || ""
        })

        :ok

      code ->
        :otel_span.set_attribute(span, "http.response.status_code", code)
        Spans.error(span, kind, reason)
    end
  end

  # Plug is the app's, and the exception says its own status there; without Plug, the field it reads
  defp status(:error, %{__exception__: true} = exception) do
    code =
      if Code.ensure_loaded?(Plug.Exception),
        do: Plug.Exception.status(exception),
        else: Map.get(exception, :plug_status, 500)

    cond do
      is_integer(code) and code in 400..599 -> code
      is_atom(code) and Code.ensure_loaded?(Status) -> Status.code(code)
      true -> 500
    end
  rescue
    _error -> 500
  end

  defp status(_kind, _reason), do: 500

  defp attributes(conn) do
    agent = Enum.find_value(conn.req_headers, fn {k, v} -> if k == "user-agent", do: v end)

    %{
      "http.request.method" => conn.method,
      "url.path" => conn.request_path,
      "url.scheme" => to_string(conn.scheme),
      "server.address" => conn.host,
      "server.port" => conn.port,
      "network.peer.address" => ip(conn.remote_ip)
    }
    |> Fields.put_if("url.query", Spans.present(conn.query_string))
    |> Fields.put_if("user_agent.original", Spans.present(agent))
  end

  # on a Unix socket, which comes as {:local, path}, there is no address
  defp ip(address) when tuple_size(address) in [4, 8], do: address |> :inet.ntoa() |> to_string()
  defp ip(_other), do: nil
end
