defmodule FitaSh.Keys do
  @moduledoc """
  The project's key and the ingest host (https://fita.sh/docs/sdk, "Configuration").

  The key says the region and the kind: `fita_<region>_sec_…` (the secret one, only on the server) and
  `fita_<region>_pub_…` (the public one, for the browser and the phone). The public API's key
  (`fita_<region>_api_…`) doesn't send data, and is refused here so it doesn't end up in the wrong place.

  The address is the region's (`https://in-br.fita.sh`) or the `host` in the configuration, which can
  only be HTTPS. HTTP is only accepted for the machine itself (`localhost`, `127.0.0.1`, `[::1]`), in
  development: the key goes in every request, and can't cross the network unencrypted.
  """

  @type kind :: :secret | :public
  @type t :: %{value: String.t(), region: String.t(), kind: kind()}
  @typedoc "The key as the SDK keeps it: the value only comes out by calling the function."
  @type sealed :: %{secret: (-> String.t()), region: String.t(), kind: kind()}

  @local ["localhost", "127.0.0.1", "::1", "[::1]"]

  @doc "The parsed key, or the reason it can't be used."
  @spec parse(term()) :: {:ok, t()} | {:error, String.t()}
  def parse(raw) when is_binary(raw) do
    value = String.trim(raw)

    cond do
      value == "" ->
        {:error, "no key"}

      Regex.match?(~r/^fita_[a-z]{2}_api_/, value) ->
        {:error, "the public API key doesn't send data: use the project's ingest key"}

      true ->
        case Regex.run(~r/^fita_([a-z]{2})_(sec|pub)_[A-Za-z0-9_-]{8,200}$/, value) do
          [_, region, kind] ->
            {:ok,
             %{value: value, region: region, kind: if(kind == "sec", do: :secret, else: :public)}}

          nil ->
            {:error, "the key isn't in Fita's format (fita_br_sec_… or fita_br_pub_…)"}
        end
    end
  end

  def parse(_other), do: {:error, "no key"}

  @doc """
  The key with its value inside a function. `inspect`, Erlang's `~p`, the state in a crash report,
  `:sys.get_status/1` and the arguments in the supervisor show the function, and never what it holds.
  """
  @spec seal(t()) :: sealed()
  def seal(%{value: value, region: region, kind: kind}),
    do: %{secret: fn -> value end, region: region, kind: kind}

  @doc "The value of a sealed key. Only when building the header."
  @spec reveal(sealed()) :: String.t()
  def reveal(%{secret: secret}), do: secret.()

  @doc "The SDK options with the `:key` inside a function, to go in a message."
  @spec seal_option(map()) :: map()
  def seal_option(%{key: value} = opts) when not is_function(value),
    do: %{opts | key: fn -> value end}

  def seal_option(opts), do: opts

  @doc "The ingest host, without a trailing slash, or `nil` if it isn't safe."
  @spec safe_host(term()) :: String.t() | nil
  def safe_host(raw) when is_binary(raw) do
    case URI.new(String.trim(raw)) do
      {:ok, %URI{scheme: scheme, host: host, userinfo: nil, query: nil, fragment: nil} = uri}
      when scheme in ["http", "https"] and is_binary(host) and host != "" ->
        if scheme == "https" or host in @local, do: origin(uri), else: nil

      _other ->
        nil
    end
  end

  def safe_host(_other), do: nil

  @doc "The address of the key's region."
  @spec region_host(String.t()) :: String.t()
  def region_host(region), do: "https://in-#{region}.fita.sh"

  defp origin(%URI{scheme: scheme, host: host, port: port, path: path}) do
    host = if String.contains?(host, ":"), do: "[#{host}]", else: host
    default = if scheme == "https", do: 443, else: 80
    port = if port in [nil, default], do: "", else: ":#{port}"
    String.replace("#{scheme}://#{host}#{port}#{path || ""}", ~r{/+$}, "")
  end
end
