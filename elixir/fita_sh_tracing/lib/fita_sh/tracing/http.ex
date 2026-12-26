defmodule FitaSh.Tracing.Http do
  @moduledoc """
  The HTTP calls the app makes, in the trace, through the `:telemetry` events:

    * **Finch** (`[:finch, :request, *]`), and **Req**, which calls through Finch;
    * **Tesla** with `Tesla.Middleware.Telemetry` in the middleware list (`[:tesla, :request, *]`).
      Without that middleware, Tesla emits nothing; with the Finch adapter, the call shows up through
      Finch all the same.

  Each call is a client span with the method, the URL and the status. The query of the URL goes through
  the SDK's redaction (`?token=` becomes `[redacted]`); the headers and the body aren't sent. Only
  inside a trace: a loose call doesn't become a trace with a single span.

  The path of the URL loses what can be a secret (`FitaSh.Tracing.Otlp`).

  The events only allow reading the call, not changing it: for the trace to continue in the service that is
  called, the `traceparent` goes in with `FitaSh.Tracing.Req`, `FitaSh.Tracing.Tesla` or
  `FitaSh.Tracing.headers/1`. A client with its own OpenTelemetry instrumentation (`OpentelemetryReq`, for
  example) keeps that one, and this one stays quiet.
  """

  alias FitaSh.Fields
  alias FitaSh.Tracing.Spans

  @stages [:start, :stop, :exception]

  @doc "Attaches the events."
  def setup do
    Spans.attach(
      {__MODULE__, :requests},
      [[:finch, :recv, :stop]] ++
        for(lib <- [:finch, :tesla], stage <- @stages, do: [lib, :request, stage]),
      &__MODULE__.handle/4
    )
  end

  @doc false
  def handle(event, _measurements, meta, _config) do
    on(event, meta)
    :ok
  catch
    _kind, _reason -> :ok
  end

  # Finch's status arrives at the end of reading the response (Req reads in parts, and the end of the
  # request doesn't bring the response).
  defp on([:finch, :recv, :stop], meta) do
    with [{span, _token} | _rest] <- Spans.get({:http, :finch}),
         do: Spans.put_status(span, meta[:status])
  end

  defp on([lib, :request, :start] = event, meta) do
    if Spans.in_trace?() and not Spans.instrumented_elsewhere?(event),
      do: push(lib, open(lib, meta))
  end

  defp on([lib, :request, stage], meta) do
    with {_span, _token} = open <- pop(lib) do
      Spans.finish(open, fn span ->
        if stage == :stop, do: Spans.put_status(span, status(lib, meta))
        with {kind, error} <- failure(stage, lib, meta), do: Spans.error(span, kind, error)
      end)
    end
  end

  # The calls don't nest within a library, but Tesla's can have Finch's inside: one stack per library.
  defp push(lib, open), do: Spans.put({:http, lib}, [open | Spans.get({:http, lib}) || []])

  defp pop(lib) do
    with [open | rest] <- Spans.take({:http, lib}) do
      if rest != [], do: Spans.put({:http, lib}, rest)
      open
    end
  end

  defp open(:finch, %{request: request}) do
    method = request.method |> to_string() |> String.upcase()
    scheme = to_string(request.scheme)
    port = request.port

    attributes =
      %{
        "http.request.method" => method,
        "server.address" => request.host,
        "server.port" => port,
        "url.scheme" => scheme,
        "url.full" => url(scheme, request.host, port, request.path, request.query)
      }

    Spans.start(method, %{kind: :client, attributes: attributes})
  end

  defp open(:tesla, %{env: env}) do
    method = env.method |> to_string() |> String.upcase()
    uri = URI.parse(env.url)

    query =
      case env.query do
        [_ | _] = pairs -> URI.encode_query(pairs)
        _none -> uri.query
      end

    attributes =
      %{
        "http.request.method" => method,
        "url.full" => url(uri.scheme, uri.host, uri.port, uri.path, query)
      }
      |> Fields.put_if("server.address", uri.host)
      |> Fields.put_if("server.port", uri.port)
      |> Fields.put_if("url.scheme", uri.scheme)

    Spans.start(method, %{kind: :client, attributes: attributes})
  end

  defp status(:finch, %{result: {:ok, %{status: status}}}), do: status
  defp status(:tesla, %{env: %{status: status}}), do: status
  defp status(_lib, _meta), do: nil

  defp failure(:exception, _lib, meta), do: {meta[:kind] || :error, meta[:reason] || meta[:error]}
  defp failure(:stop, :finch, %{result: {:error, error}}), do: {:error, error}

  defp failure(:stop, :tesla, %{error: error}) when error not in [nil, false], do: {:error, error}
  defp failure(:stop, _lib, _meta), do: nil

  defp url(scheme, host, port, path, query) do
    %URI{scheme: scheme, host: host, port: port, path: path, query: Spans.present(query)}
    |> URI.to_string()
  end
end
