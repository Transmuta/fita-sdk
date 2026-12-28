defmodule FitaSh.Redact.Addresses do
  @moduledoc """
  The password in a connection address: `postgres://shop:test@db/shop`. It may have `/`, `:` and `@` in it, when the
  app didn't encode it. The user and the host stay: they say where it broke (`contract/driver_text.json`).
  """

  alias FitaSh.Redact.Search

  # what ends an address in a text
  @outside ~c"\"'`<>"

  # what ends the search for the `@` of a password with spaces
  @not_spaces ["@", "\n", "\"", "'", "`", "<", ">"]
  # how far the `@` of a password with spaces is, in characters
  @near 100

  @doc "The text with the password of each address replaced by `[redacted]`."
  @spec hide(String.t()) :: String.t()
  def hide(text) do
    spans = text |> Search.matches(:address) |> spans(text, 0, 0, [])
    Search.hide(text, spans)
  end

  # `past` is where the search has got to, and `close`, the end of the last address read: neither goes back, and so
  # the text is read only once
  defp spans([], _text, _past, _close, spans), do: Enum.reverse(spans)

  defp spans([{at, size} | rest], text, past, close, spans) when at >= past do
    user = at + size
    colon = user_end(text, user)

    # `[::1]` is a host, and what comes after a host is its port
    if Search.byte(text, colon) == ?: and Search.byte(text, user) != ?[ and
         not port?(text, colon + 1) do
      from = colon + 1
      close = if close < from, do: address_end(text, from), else: close

      case password_end(text, from, close) do
        # no other address starts in this one with a password
        nil -> spans(rest, text, close, close, spans)
        # an empty one isn't a password
        ^from -> spans(rest, text, from, close, spans)
        to -> spans(rest, text, to, close, [{from, to} | spans])
      end
    else
      spans(rest, text, user, close, spans)
    end
  end

  defp spans([_inside | rest], text, past, close, spans),
    do: spans(rest, text, past, close, spans)

  defp password_end(text, from, close) do
    case Search.find(text, from, "@", close - from) do
      {first, 1} -> last_at(text, first)
      nil -> with_spaces(text, from)
    end
  end

  # a password with a space in it, which only a wrong address has: up to the `@`, near and on the same line
  defp with_spaces(text, from) do
    with {at, 1} <- Search.find(text, from, @not_spaces, 4 * @near + 1),
         ?@ <- Search.byte(text, at),
         true <- String.length(binary_part(text, from, at - from)) <= @near do
      at
    else
      _none -> nil
    end
  end

  # the last `@` before the path
  defp last_at(text, at) do
    next = host_end(text, at + 1)
    if Search.byte(text, next) == ?@, do: last_at(text, next), else: at
  end

  # only digits, or nothing, up to the end of the host
  defp port?(text, at) do
    case Search.byte(text, at) do
      c when c in ?0..?9 -> port?(text, at + 1)
      c -> c == nil or c in @outside or c in ~c"/?#,;)]}" or space?(text, at)
    end
  end

  defp user_end(text, at), do: skip(text, at, &(&1 in @outside or &1 in ~c"/?#@:"))
  defp host_end(text, at), do: skip(text, at, &(&1 in @outside or &1 in ~c"/?#@"))
  defp address_end(text, at), do: skip(text, at, &(&1 in @outside))

  defp skip(text, at, stop?) do
    c = Search.byte(text, at)

    if c == nil or stop?.(c) or space?(text, at),
      do: min(at, byte_size(text)),
      else: skip(text, at + 1, stop?)
  end

  # any of them ends it, in any script
  defp space?(text, at), do: Search.space(binary_part(text, at, byte_size(text) - at)) > 0
end
