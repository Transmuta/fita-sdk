defmodule FitaSh.Redact.Secrets do
  @moduledoc """
  The secrets of a text, by the name before them, and how the text is read around them (`around/4`).

  What reads a text as a statement hides the values in it, and takes a number out of the middle of a secret
  (`token=8S-4932-joRp…`): what is left would no longer be known as one, and would go out. So where that reading changes
  something, the text is read again with each secret filled with a letter no text has, and the secret goes whole.
  """

  alias FitaSh.Redact
  alias FitaSh.Redact.{Addresses, Credentials, Documents, Objects, Search}

  # for whoever reads the text, it is a letter
  @fill "\uFDD0"
  # what a quote, a bracket, a comma or a space says of the text around it stays
  @around ~c" \t\n\v\f\r\"'`\\$()[]{}<>,;|*%?"
  @ends @around ++ ~c":=@&#"
  # from this size on, a word with letters and digits isn't prose
  @min_secret 16

  defguardp is_digit(c) when c in ?0..?9
  defguardp is_letter(c) when c in ?a..?z or c in ?A..?Z

  @doc "What `read` leaves of the text, with each secret in it seen whole, and written as `mark`."
  @spec around(String.t(), Redact.t(), (String.t() -> String.t()), String.t()) :: String.t()
  def around(text, policy, read, mark \\ "[redacted]") do
    whole = text |> Credentials.tokens() |> Addresses.hide()
    out = read.(whole)
    filled = if out == whole, do: whole, else: fill(whole, policy)

    if filled == whole do
      out
    else
      hidden = read.(filled)
      hidden = if mark == Redact.redacted(), do: hide(hidden, policy), else: hidden
      hidden |> unfill(mark, []) |> IO.iodata_to_binary()
    end
  end

  @doc "The text without its secrets and, when the policy looks for them, its documents."
  @spec hide(String.t(), Redact.t()) :: String.t()
  def hide(text, policy) do
    out = text |> Credentials.tokens() |> Objects.hide(policy) |> Credentials.spaced_tokens()
    out = if policy.patterns, do: Documents.hide(out), else: out
    out = Credentials.params(out, policy)
    Search.hide(out, spaced(out, policy, &long?/2))
  end

  # ----- the secrets filled, so that nobody sees the number in them -----

  defp fill(text, policy) do
    text = Search.replace(text, Objects.spans(text, policy), &fill(text, &1, &2))
    text = Search.replace(text, Credentials.param_spans(text, policy), &fill(text, &1, &2))

    Search.replace(text, spaced(text, policy, &read?/2), fn from, to ->
      text |> binary_part(from, to - from) |> filled()
    end)
  end

  # What is between quotes or brackets is all of it the secret's. With none, a word may be the statement's.
  defp fill(text, from, to) do
    value = binary_part(text, from, to - from)

    cond do
      Search.byte(text, from - 1) in ~c"\"'" or match?(<<c, _::binary>> when c in ~c"{[", value) ->
        pieces(value, fn piece -> piece != "redacted" end, 0, [])

      number?(value) ->
        value

      true ->
        pieces(value, &digit?/1, 0, [])
    end
  end

  defp pieces(text, fill?, at, out) do
    size = byte_size(text)

    cond do
      at == size ->
        out

      (space = Search.space(from(text, at))) > 0 ->
        pieces(text, fill?, at + space, [out, binary_part(text, at, space)])

      Search.byte(text, at) in @around ->
        pieces(text, fill?, at + 1, [out, binary_part(text, at, 1)])

      true ->
        to = word_end(text, at, @around)
        piece = binary_part(text, at, to - at)
        pieces(text, fill?, to, [out, if(fill?.(piece), do: filled(piece), else: piece)])
    end
  end

  defp filled(piece), do: String.duplicate(@fill, String.length(piece))

  defp unfill(text, mark, out) do
    case :binary.match(text, @fill) do
      :nomatch ->
        [out, text]

      {at, _size} ->
        text |> from(at) |> past_fill() |> unfill(mark, [out, binary_part(text, 0, at), mark])
    end
  end

  defp past_fill(@fill <> rest), do: past_fill(rest)
  defp past_fill(rest), do: rest

  # ----- `api_key: 8S-4932-…` and `token = 8S-4932-…`: with a space there, the value may be prose or a column -----

  defp spaced(text, policy, one?),
    do: text |> Search.matches(:separator) |> spaced(text, policy, one?, 0, [])

  defp spaced([], _text, _policy, _one?, _past, spans), do: Enum.reverse(spans)

  # `=>` is a field's
  defp spaced([{_at, 2} | rest], text, policy, one?, past, spans),
    do: spaced(rest, text, policy, one?, past, spans)

  defp spaced([{at, 1} | rest], text, policy, one?, past, spans) do
    start = Search.skip_inline(text, at + 1)
    to = word_end(text, start, @ends)

    with true <- at >= past and to > start,
         value = binary_part(text, start, to - start),
         true <- one?.(value, Search.byte(text, to)),
         last = name_end(text, at),
         first = name_start(text, last),
         true <- first < last and first >= past,
         true <- Redact.secret_name?(policy, binary_part(text, first, last - first)) do
      spaced(rest, text, policy, one?, to, [{start, to} | spans])
    else
      _not_a_secret -> spaced(rest, text, policy, one?, past, spans)
    end
  end

  defp name_end(text, at) do
    case Search.inline_space_before(text, at) do
      0 -> at
      size -> name_end(text, at - size)
    end
  end

  defp name_start(text, at) do
    case Search.byte(text, at - 1) do
      c when is_letter(c) or is_digit(c) or c in [?_, ?-] -> name_start(text, at - 1)
      _other -> at
    end
  end

  # before a `(`, it is the name of a function
  defp long?(value, next) do
    byte_size(value) >= @min_secret and next != ?( and digit?(value) and letter?(value) and
      String.length(value) >= @min_secret
  end

  # a number that isn't the end of a name (`t1.token`): in a statement, it is hidden
  defp read?(<<c, _rest::binary>> = value, _next) when is_digit(c), do: not number?(value)
  defp read?(value, _next), do: loose_digit?(value)

  defp loose_digit?(<<a, b, _rest::binary>>)
       when is_digit(b) and not (is_letter(a) or is_digit(a) or a in [?_, ?.]),
       do: true

  defp loose_digit?(<<_c, rest::binary>>), do: loose_digit?(rest)
  defp loose_digit?(<<>>), do: false

  defp digit?(text), do: Search.has?(text, :digit)

  defp letter?(<<c, _rest::binary>>) when is_letter(c), do: true
  defp letter?(<<_c, rest::binary>>), do: letter?(rest)
  defp letter?(<<>>), do: false

  # `12` and `1.5`: a number of the statement, which goes as any other
  defp number?(<<c, rest::binary>>) when is_digit(c), do: rest |> past_digits() |> number_end?()
  defp number?(_text), do: false

  defp number_end?(<<>>), do: true
  defp number_end?(<<?., c, rest::binary>>) when is_digit(c), do: past_digits(rest) == ""
  defp number_end?(_rest), do: false

  defp past_digits(<<c, rest::binary>>) when is_digit(c), do: past_digits(rest)
  defp past_digits(rest), do: rest

  # where what starts at `at` ends: at a space, or at one of `ends`
  defp word_end(text, at, ends) do
    case from(text, at) do
      <<>> ->
        at

      <<c, _rest::binary>> = rest ->
        if end?(c, rest, ends), do: at, else: word_end(text, at + 1, ends)
    end
  end

  defp end?(c, _rest, ends) when c < 0x80, do: c in ends
  defp end?(_wide, rest, _ends), do: Search.space(rest) > 0

  defp from(text, at), do: binary_part(text, at, byte_size(text) - at)
end
