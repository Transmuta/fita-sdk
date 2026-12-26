defmodule FitaSh.Patterns do
  @moduledoc """
  The options that compare a text the SDK is about to send with a list the app wrote, each item a text or a
  `Regex`: the errors that never go to Fita (`ignore_errors`, `contract/ignore_errors.json`) and the addresses
  that get the `traceparent` (`trace_propagation_targets`, `contract/targets.json`).
  """

  @type t :: String.t() | Regex.t()

  @doc "The `ignore_errors` option: `{patterns, warnings}`. An empty text would ignore every error, and is left out."
  @spec errors(term()) :: {[t()], [String.t()]}
  def errors(nil), do: {[], []}

  def errors(list) when is_list(list) do
    given = Enum.reject(list, &(&1 == ""))
    kept = Enum.filter(given, &pattern?/1)

    {kept,
     if(kept != given,
       do: ["ignore_errors takes texts and regular expressions: the other items are left out."],
       else: []
     )}
  end

  def errors(_other),
    do: {[], ["ignore_errors must be a list of texts or regular expressions: none is ignored."]}

  @doc """
  Is an error of this type and message one the app chose not to send? A text matches when it appears, with the same
  case, in the message or in `Type: message`; an expression, when it finds itself in either.
  """
  @spec ignored?([t()], String.t(), String.t()) :: boolean()
  def ignored?([], _type, _message), do: false

  def ignored?(patterns, type, message) do
    # the message is at the end of it: what appears in one appears in the other, except for a `^`
    whole = type <> ": " <> message

    Enum.any?(patterns, fn
      text when is_binary(text) -> String.contains?(whole, text)
      regex -> matches?(regex, message) or matches?(regex, whole)
    end)
  end

  @doc """
  The `trace_propagation_targets` option (a list), or its variable (separated by commas): `{targets, warnings}`.
  """
  @spec targets(term()) :: {[t()], [String.t()]}
  def targets(nil), do: {[], []}
  def targets(text) when is_binary(text), do: text |> String.split(",") |> targets()

  def targets(list) when is_list(list) do
    kept =
      for target <- list, pattern?(target), target = clean(target), target != "", do: target

    {kept,
     if(Enum.all?(list, &pattern?/1),
       do: [],
       else: [
         "trace_propagation_targets must be a list of hosts, *.domain, beginnings of a URL or regular expressions: what isn't one was left out."
       ]
     )}
  end

  def targets(_other), do: targets([nil])

  defp clean(target) when is_binary(target), do: target |> String.trim() |> String.downcase()
  defp clean(regex), do: regex

  @doc """
  Does the `traceparent` go to this URL? Each target is an exact host (with or without the port), the subdomains of
  one (`*.example.com`), the beginning of a URL, an expression over the whole URL or `*`.
  """
  @spec target?([t()], term()) :: boolean()
  def target?([], _url), do: false

  def target?(targets, url) when is_binary(url) do
    case URI.new(url) do
      {:ok, %URI{scheme: scheme, host: host, port: port}}
      when scheme != nil and host not in [nil, ""] ->
        host = String.downcase(host)
        Enum.any?(targets, &target?(&1, url, host, "#{host}:#{port}"))

      _not_a_url ->
        false
    end
  end

  def target?(_targets, _url), do: false

  defp target?("*", _url, _host, _with_port), do: true
  defp target?("*." <> domain, _url, host, _with_port), do: String.ends_with?(host, "." <> domain)

  defp target?(target, url, host, with_port) when is_binary(target) do
    if String.contains?(target, "://"),
      do: url |> String.downcase() |> begins?(target),
      else: target in [host, with_port]
  end

  defp target?(regex, url, _host, _with_port), do: matches?(regex, url)

  # the beginning ends where a part of the URL ends: `/v2` isn't the beginning of `/v2x`
  defp begins?(url, target) do
    String.starts_with?(url, target) and
      (byte_size(url) == byte_size(target) or String.ends_with?(target, "/") or
         :binary.at(url, byte_size(target)) in ~c"/?#")
  end

  defp pattern?(value), do: is_binary(value) or is_struct(value, Regex)

  defp matches?(regex, text) do
    Regex.match?(regex, text)
  rescue
    _error -> false
  end
end
