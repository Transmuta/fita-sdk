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

  alias FitaSh.Fields
  alias FitaSh.Tracing.Spans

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

  @doc "The error that escaped the request: the caller gets a 500."
  @spec fail(tuple(), term(), term()) :: :ok
  def fail(span, kind, reason) do
    :otel_span.set_attribute(span, "http.response.status_code", 500)
    Spans.error(span, kind, reason)
  end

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
