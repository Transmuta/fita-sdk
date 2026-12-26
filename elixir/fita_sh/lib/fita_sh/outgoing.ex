defmodule FitaSh.Outgoing do
  @moduledoc """
  The HTTP calls the app makes, as steps of the request (`FitaSh.Context`), through the `:telemetry` events of
  **Finch** (and of **Req**, which calls through it) and of **Tesla** with `Tesla.Middleware.Telemetry`: the method,
  the address and the status. The SDK's own calls to Fita don't go through either.

  The address (`clean_url/2`) goes without the query and the fragment, where tokens, emails and searches live, and
  without the user and the password. The path keeps its words and plain numbers, and not what can be a secret: on a
  webhook or bot host the whole path is hidden, and elsewhere each segment that looks like a token, a key, an email or
  an id. `breadcrumbs: [full_paths: true]` keeps the path whole. The spans of `fita_sh_tracing` carry the same address.
  """

  alias FitaSh.{Client, Context, Guard, Redact}

  @status :"$fita_sh_outgoing_status"
  @tesla :"$fita_sh_outgoing_tesla"

  # the hosts that carry the secret in the path; a leading dot takes the subdomains
  @secret_hosts ~w(hooks.slack.com discord.com discordapp.com api.telegram.org webhook.office.com outlook.office.com)
  @secret_domains ~w(.webhook.office.com)
  @min_mixed 16
  @min_any 32

  @events [
    [:finch, :recv, :stop],
    [:finch, :request, :start],
    [:finch, :request, :stop],
    [:finch, :request, :exception],
    [:tesla, :request, :start],
    [:tesla, :request, :stop],
    [:tesla, :request, :exception]
  ]

  @doc "The events this module reads."
  def events, do: @events

  @doc "The name of the handler in `:telemetry`."
  def handler, do: __MODULE__

  @doc false
  def handle(event, _measurements, meta, _config) do
    if not Guard.quiet?(), do: on(event, meta)
    :ok
  catch
    # a step is never worth the app's request
    _kind, _reason -> :ok
  end

  # The status arrives at the end of reading the response: Req reads in parts, and the end of the request doesn't
  # bring it.
  defp on([:finch, :recv, :stop], meta), do: Process.put(@status, meta[:status])
  defp on([:finch, :request, :start], _meta), do: Process.delete(@status)

  defp on([:finch, :request, _end], meta) do
    # a Tesla call that goes through Finch is one step, and not two
    with [_ | outer] <- Process.get(@tesla), do: Process.put(@tesla, [:told | outer])
    status = Process.delete(@status)
    step(meta[:request], status(meta) || status)
  end

  defp on([:tesla, :request, :start], _meta),
    do: Process.put(@tesla, [:waiting | Process.get(@tesla, [])])

  defp on([:tesla, :request, _end], meta) do
    {told, outer} = List.pop_at(Process.get(@tesla, []), 0)
    if outer == [], do: Process.delete(@tesla), else: Process.put(@tesla, outer)
    if told != :told, do: step(meta[:env], status(meta))
  end

  defp status(%{result: {:ok, %{status: status}}}), do: status
  defp status(%{env: %{status: status}}), do: status
  defp status(_meta), do: nil

  defp step(request, status) do
    with %{breadcrumbs: %{on: true, full_paths: full?}} <- Client.config(),
         %{} <- Context.get(),
         url when url != "" <- request |> url() |> clean_url(full?) do
      data = %{"method" => method(request), "url" => url}
      data = if is_integer(status), do: Map.put(data, "status_code", status), else: data
      Context.add(%{"category" => "http", "type" => "http", "data" => data})
    end
  end

  @doc "The method of a call of Finch or Tesla, in capitals."
  @spec method(map()) :: String.t()
  def method(%{method: method}), do: method |> to_string() |> String.upcase()

  @doc "The whole address of a call of Finch or Tesla, without the query."
  @spec url(map()) :: String.t()
  def url(%{scheme: scheme, host: host, port: port, path: path}),
    do: URI.to_string(%URI{scheme: to_string(scheme), host: host, port: port, path: path})

  def url(%{url: url}) when is_binary(url), do: url

  @doc "The address as it can leave the app (`contract/breadcrumbs.json`), or `\"\"` for what isn't one."
  @spec clean_url(String.t(), boolean()) :: String.t()
  def clean_url(url, full_paths? \\ false) do
    case URI.new(url) do
      {:ok, %URI{scheme: nil}} ->
        ""

      {:ok, %URI{scheme: scheme} = uri} ->
        clean(%{uri | scheme: String.downcase(scheme)}, full_paths?)

      {:error, _part} ->
        ""
    end
  end

  defp clean(%URI{scheme: scheme}, _full?) when scheme not in ["http", "https"], do: scheme <> ":"
  defp clean(%URI{host: host}, _full?) when host in [nil, ""], do: ""

  defp clean(uri, full?) do
    host = String.downcase(uri.host)
    path = clean_path(host, if(uri.path in [nil, ""], do: "/", else: uri.path), full?)

    # without the query, the fragment, the user and the password
    URI.to_string(%URI{scheme: uri.scheme, host: host, port: uri.port, path: path})
  end

  @doc "The path of an address of `host`, without the segments that can be a secret, or whole."
  @spec clean_path(String.t(), String.t(), boolean()) :: String.t()
  def clean_path(host, path, full_paths?) do
    cond do
      full_paths? or path in ["", "/"] -> path
      secret_host?(String.downcase(host)) -> "/" <> Redact.redacted()
      true -> path |> String.split("/") |> Enum.map_join("/", &segment/1)
    end
  end

  defp secret_host?(host), do: host in @secret_hosts or String.ends_with?(host, @secret_domains)

  defp segment(segment), do: if(secret?(segment), do: Redact.redacted(), else: segment)

  defp secret?(segment) do
    size = byte_size(segment)

    size >= @min_any or String.contains?(segment, ["@", ":", "%40"]) or
      (size >= @min_mixed and has?(segment, ?0..?9) and
         (has?(segment, ?a..?z) or has?(segment, ?A..?Z)))
  end

  defp has?(text, range), do: Enum.any?(:binary.bin_to_list(text), &(&1 in range))
end
