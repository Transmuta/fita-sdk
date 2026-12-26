defmodule FitaSh.Http do
  @moduledoc """
  Sending through `:httpc`, in a profile of the SDK's own (`:fita_sh`), so as not to touch the app's
  `:httpc` configuration.

    * **TLS verified, always:** `verify: :verify_peer`, the system's certificates
      (`:public_key.cacerts_get/0`) and the check of the server name. Without the certificates, the
      request fails and is retried; it never sends unverified.
    * **Redirects refused:** `:httpc` doesn't follow the 3xx, and the key doesn't go to another address.
      The 3xx counts as a rejection: it warns and doesn't retry, like a 4xx.
    * **A 10 s timeout**, and gzip from 1 KB up.

  **The headers arrive in a function**, and only become text in here, where no error gets out: the reason
  of an `:httpc` failure (or its stacktrace, with the arguments) would carry the key to the caller's log.

  Returns what to do: it worked, try again (network, 408, 429, 5xx, with the `Retry-After` when there is
  one) or give up (the rest of the 4xx: key rejected, plan without the product, invalid body; and the
  redirect, with the code `redirect`, which is neither followed nor retried).
  """

  @profile :fita_sh
  @max_backoff 5 * 60_000
  @gzip_from 1024

  @doc "Starts the SDK's `:httpc` profile. Called by the application."
  def start_profile do
    result =
      case :inets.start(:httpc, profile: @profile) do
        {:ok, _pid} -> :ok
        {:error, {:already_started, _pid}} -> :ok
        other -> other
      end

    # localhost can be ::1; IPv4 is the fallback. A connection takes the next request only once it is free (by
    # default, up to 5 wait behind the one it is answering), and stays open for as many as go at once.
    _ =
      :httpc.set_options(
        [ipfamily: :inet6fb4, max_keep_alive_length: 0, max_sessions: 20],
        @profile
      )

    result
  end

  @type headers :: [{String.t(), String.t()}] | (-> [{String.t(), String.t()}])

  @doc "A `POST` with a text body."
  @spec post(String.t(), headers(), String.t(), String.t(), timeout()) :: FitaSh.Lane.result()
  def post(url, headers, content_type, body, timeout \\ 10_000) do
    {extra, body} =
      if byte_size(body) >= @gzip_from,
        do: {[{"content-encoding", "gzip"}], :zlib.gzip(body)},
        else: {[], body}

    case request(:post, url, headers, extra, {content_type, body}, timeout) do
      {:ok, status, headers, body} -> classify(status, headers, body)
      {:error, _reason} -> {:retry, nil}
    end
  end

  @doc "A `GET`. Returns `{:ok, status, headers, body}` or `{:error, reason}`."
  @spec get(String.t(), headers(), timeout()) ::
          {:ok, integer(), [{String.t(), String.t()}], binary()} | {:error, atom()}
  def get(url, headers, timeout \\ 10_000), do: request(:get, url, headers, [], nil, timeout)

  @doc "A `POST` in JSON that returns the response (the flags of a cohort)."
  @spec post_json(String.t(), headers(), String.t(), timeout()) ::
          {:ok, integer(), [{String.t(), String.t()}], binary()} | {:error, atom()}
  def post_json(url, headers, body, timeout \\ 10_000),
    do: request(:post, url, headers, [], {"application/json", body}, timeout)

  # The reason of a failure doesn't leave here: only whether it was the network or inside the client.
  defp request(method, url, headers, extra, content, timeout) do
    headers = charlist_headers(extra ++ if(is_function(headers, 0), do: headers.(), else: headers))
    url_text = String.to_charlist(url)

    request =
      case content do
        nil -> {url_text, headers}
        {type, body} -> {url_text, headers, String.to_charlist(type), body}
      end

    case :httpc.request(
           method,
           request,
           http_options(url, timeout),
           [body_format: :binary],
           @profile
         ) do
      {:ok, {{_version, status, _reason}, headers, body}} ->
        {:ok, status, Enum.map(headers, fn {k, v} -> {to_string(k), to_string(v)} end), body}

      {:error, _reason} ->
        {:error, :network}
    end
  catch
    _kind, _reason -> {:error, :client}
  end

  defp charlist_headers(headers),
    do: Enum.map(headers, fn {k, v} -> {String.to_charlist(k), String.to_charlist(v)} end)

  defp http_options(url, timeout) do
    base = [timeout: timeout, connect_timeout: min(timeout, 5000), autoredirect: false]

    case URI.parse(url) do
      %URI{scheme: "https", host: host} -> [{:ssl, ssl_options(host)} | base]
      _local -> base
    end
  end

  @doc "The TLS options: the server's certificate is checked, and so is its name."
  @spec ssl_options(String.t()) :: keyword()
  def ssl_options(host) do
    base = [
      verify: :verify_peer,
      cacerts: :public_key.cacerts_get(),
      customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)],
      depth: 4
    ]

    # a name goes in the SNI; an IP address doesn't (TLS checks the IP against the certificate)
    case :inet.parse_address(String.to_charlist(host)) do
      {:ok, _ip} -> base
      {:error, _} -> [{:server_name_indication, String.to_charlist(host)} | base]
    end
  end

  defp classify(status, _headers, _body) when status in 200..299, do: :ok

  defp classify(status, _headers, _body) when status in 300..399, do: {:refused, status, "redirect"}

  defp classify(status, headers, _body)
       when status in [408, 429] or (status >= 500 and status != 501) do
    {:retry, retry_after(header(headers, "retry-after"))}
  end

  defp classify(status, _headers, body), do: {:refused, status, refusal_code(status, body)}

  defp header(headers, name) do
    Enum.find_value(headers, fn {k, v} -> if String.downcase(k) == name, do: v end)
  end

  @doc "The `Retry-After` in ms (seconds or an HTTP date), 5 min at most."
  @spec retry_after(String.t() | nil) :: pos_integer() | nil
  def retry_after(nil), do: nil

  def retry_after(value) do
    ms =
      case Integer.parse(String.trim(value)) do
        {seconds, ""} ->
          seconds * 1000

        _date ->
          case :httpd_util.convert_request_date(String.to_charlist(value)) do
            {{_, _, _}, {_, _, _}} = date ->
              (:calendar.datetime_to_gregorian_seconds(date) -
                 :calendar.datetime_to_gregorian_seconds(:calendar.universal_time())) * 1000

            _bad ->
              0
          end
      end

    if ms > 0, do: min(ms, @max_backoff), else: nil
  end

  defp refusal_code(status, body) do
    case JSON.decode(binary_part(body, 0, min(byte_size(body), 4096))) do
      {:ok, %{"error" => %{"code" => code}}} when is_binary(code) -> String.slice(code, 0, 64)
      _other -> "http_#{status}"
    end
  rescue
    _ -> "http_#{status}"
  end
end
