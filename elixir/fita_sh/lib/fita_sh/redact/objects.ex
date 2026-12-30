defmodule FitaSh.Redact.Objects do
  @moduledoc """
  The object the app turned into text (`"login \#{inspect(body)}"`, a JSON, the dump of another language):
  the value of the field with a hidden name disappears, and the rest of the text stays.

  The rule is the one in `objects_about`, in `contract/redact.json`. From each separator (`=>`, `:`,
  `=`), the name is read backward and the value forward, only once, without regular expressions (the
  reason is in `FitaSh.Redact.text/2`).

  Beyond the contract, only Erlang's text: in `\#{<<"senha">> => <<"x">>}`, the `<<` and the `>>` stay,
  and the quotes inside count like those of any text.
  """

  alias FitaSh.Redact
  alias FitaSh.Redact.{Names, Search}

  # where a bare value ends: after `[name] =>`, at the end of the line; with a quoted name or a glued
  # colon, at a space too; in the others, at the `)`
  @line ~c"\r\n"
  @word ~c",}] \r\n"
  @item ~c",}])\r\n"

  defguardp is_name(c) when c in ?a..?z or c in ?A..?Z or c in ?0..?9 or c == ?- or c == ?_
  defguardp is_opening(c) when c in [?{, ?[, ?(, ?,]
  defguardp is_quote(c) when c in [?", ?']

  @doc "The text with the value of each hidden field replaced by `[redacted]`."
  @spec hide(String.t(), Redact.t()) :: String.t()
  def hide(text, policy), do: Search.hide(text, spans(text, policy))

  @doc "Where each of those values is."
  @spec spans(String.t(), Redact.t()) :: [{non_neg_integer(), non_neg_integer()}]
  def spans(text, policy),
    do: text |> Search.matches(:separator) |> spans(text, policy, 0, [])

  defp spans([], _text, _policy, _past, spans), do: Enum.reverse(spans)

  defp spans([{at, size} | rest], text, policy, past, spans) do
    stop = skip_back(text, at)
    name_stop = before_binary(stop, text)

    with true <- at >= past and byte(text, at + size) not in ~c":=",
         {first, last, closing} <- name(text, name_stop, past),
         spaces = skip(text, at + size),
         # after Erlang's name, which only this SDK looks for, any other space too: with it in the value, the value
         # would go up to the name of the next field
         start = if(name_stop < stop, do: skip_any(text, spaces), else: spaces),
         separator = binary_part(text, at, size),
         # `name:value`, as Go writes a map: with a space after it, it may be prose, and `token://` is a
         # URL
         glued? = separator == ":" and byte(text, at + 1) != ?\s and not slashes?(text, start),
         start = inside_binary(text, start),
         mark = mark(text, start),
         true <- field?(text, first, closing, separator, mark != nil or glued?),
         name = binary_part(text, first, last - first),
         true <- Redact.secret_name?(policy, name),
         {from, to, next} <- value(text, start, mark, stop(closing, glued?)),
         # without quotes, it may be what can't be a secret: `true`, a count of tokens
         true <- mark != nil or Redact.secret_name?(policy, name, bare(text, from, to)) do
      spans(rest, text, policy, next, [{from, to} | spans])
    else
      _not_a_secret -> spans(rest, text, policy, past, spans)
    end
  end

  defp bare(text, from, to), do: text |> binary_part(from, to - from) |> Names.bare()

  # ----- the name, backward -----

  # {start, end, what closes it}: nothing, the quote (with the backslashes of a JSON inside another) or
  # print_r's `]`
  defp name(text, stop, past) do
    {last, closing} =
      case byte(text, stop - 1) do
        c when is_quote(c) -> {slashes_start(text, stop - 1), c}
        ?] -> {stop - 1, ?]}
        _other -> {stop, nil}
      end

    first = name_start(text, last)
    if first < last and first >= past, do: {first, last, closing}
  end

  defp name_start(text, at),
    do: if(name?(byte(text, at - 1)), do: name_start(text, at - 1), else: at)

  defp name?(c), do: is_name(c)

  defp slashes_start(text, at),
    do: if(byte(text, at - 1) == ?\\, do: slashes_start(text, at - 1), else: at)

  defp skip_back(text, at) do
    case Search.inline_space_before(text, at) do
      0 -> at
      size -> skip_back(text, at - size)
    end
  end

  # With nothing that says it is a field, it is prose: "the token: expired yesterday".
  defp field?(text, first, ?], separator, _value?),
    do: byte(text, first - 1) == ?[ and separator == "=>"

  defp field?(text, first, closing, _separator, _value?) when closing != nil,
    do: byte(text, first - 1) == closing

  defp field?(_text, _first, nil, _separator, true), do: true

  defp field?(text, first, nil, _separator, false) do
    case byte(text, first - 1) do
      c when is_opening(c) -> true
      _other -> opening?(byte(text, first - Search.inline_space_before(text, first) - 1))
    end
  end

  defp opening?(c), do: is_opening(c)

  # ----- the value, forward: {start, end, where the search goes on from} of what disappears -----

  # in quotes, which stay; one that doesn't close (a cut text) disappears to the end
  defp value(text, start, mark, _stop) when is_binary(mark) do
    size = byte_size(mark)

    case text |> from(start + size) |> quoted_end(:binary.last(mark), size - 1, 0, start + size) do
      nil -> {start + size, byte_size(text), byte_size(text)}
      stop -> {start + size, stop - size, stop}
    end
  end

  defp value(text, start, nil, stop) do
    case from(text, start) do
      <<c, _::binary>> = rest when c in [?{, ?[] ->
        stop = nested_end(rest, 0, 0, start) || byte_size(text)
        {start, stop, stop}

      rest ->
        # the space at the end isn't part of the value: `Login { Senha = s3 }`
        stop = max(start, trimmed(text, bare_end(rest, stop, start)))
        if stop > start, do: {start, stop, stop}
    end
  end

  defp trimmed(text, at), do: if(byte(text, at - 1) == ?\s, do: trimmed(text, at - 1), else: at)

  @doc "Where the value of a field that starts at `at` ends, whatever it is: quoted, a list, an object or bare."
  @spec end_of_value(String.t(), non_neg_integer()) :: non_neg_integer()
  def end_of_value(text, at) do
    case at < byte_size(text) and value(text, at, mark(text, at), @item) do
      {_from, _to, next} -> next
      _none -> at
    end
  end

  @doc "After the quote that closes what `mark` (it, and the backslashes before it) opened right before `at`, or `nil`."
  @spec closing(String.t(), non_neg_integer(), String.t()) :: non_neg_integer() | nil
  def closing(text, at, mark),
    do: text |> from(at) |> quoted_end(:binary.last(mark), byte_size(mark) - 1, 0, at)

  @doc "After the pair that closes the list or the object that opens at `at`, or `nil`."
  @spec end_of_group(String.t(), non_neg_integer()) :: non_neg_integer() | nil
  def end_of_group(text, at), do: text |> from(at) |> nested_end(0, 0, at)

  defp stop(?], _glued?), do: @line
  defp stop(closing, glued?) when closing != nil or glued?, do: @word
  defp stop(_closing, _glued?), do: @item

  defp bare_end(<<c, rest::binary>>, stop, at),
    do: if(c in stop, do: at, else: bare_end(rest, stop, at + 1))

  defp bare_end(<<>>, _stop, at), do: at

  # past the same quote, with the same number of backslashes before it, or `nil` if it doesn't come
  defp quoted_end(<<quote, _::binary>>, quote, slashes, slashes, at), do: at + 1

  defp quoted_end(<<?\\, rest::binary>>, quote, wanted, slashes, at),
    do: quoted_end(rest, quote, wanted, slashes + 1, at + 1)

  defp quoted_end(<<_c, rest::binary>>, quote, wanted, _slashes, at),
    do: quoted_end(rest, quote, wanted, 0, at + 1)

  defp quoted_end(<<>>, _quote, _wanted, _slashes, _at), do: nil

  # past the pair that closes the list or the object, not counting what is in quotes, or `nil` if it
  # doesn't close
  defp nested_end(<<c, rest::binary>>, depth, _slashes, at) when c in [?{, ?[],
    do: nested_end(rest, depth + 1, 0, at + 1)

  defp nested_end(<<c, _rest::binary>>, 1, _slashes, at) when c in [?}, ?]], do: at + 1

  defp nested_end(<<c, rest::binary>>, depth, _slashes, at) when c in [?}, ?]],
    do: nested_end(rest, depth - 1, 0, at + 1)

  defp nested_end(<<?\\, rest::binary>>, depth, slashes, at),
    do: nested_end(rest, depth, slashes + 1, at + 1)

  defp nested_end(<<c, rest::binary>>, depth, slashes, at) when is_quote(c) do
    with stop when stop != nil <- quoted_end(rest, c, slashes, 0, at + 1),
         do: rest |> from(stop - at - 1) |> nested_end(depth, 0, stop)
  end

  defp nested_end(<<_c, rest::binary>>, depth, _slashes, at),
    do: nested_end(rest, depth, 0, at + 1)

  defp nested_end(<<>>, _depth, _slashes, _at), do: nil

  # ----- the text -----

  # the quote that opens the value, with the backslashes before it, or `nil`
  defp mark(text, start) do
    size = text |> from(start) |> slashes(0)
    if quote?(byte(text, start + size)), do: binary_part(text, start, size + 1)
  end

  defp quote?(c), do: is_quote(c)

  defp slashes(<<?\\, rest::binary>>, n), do: slashes(rest, n + 1)
  defp slashes(_rest, n), do: n

  # `<<"senha">>`: the name closes at the quote before the `>>`, and the value opens at the one after
  # the `<<`
  defp before_binary(at, text) do
    if byte(text, at - 1) == ?> and byte(text, at - 2) == ?> and quote?(byte(text, at - 3)),
      do: at - 2,
      else: at
  end

  defp inside_binary(text, at) do
    if byte(text, at) == ?< and byte(text, at + 1) == ?< and quote?(byte(text, at + 2)),
      do: at + 2,
      else: at
  end

  defp slashes?(text, at), do: byte(text, at) == ?/ and byte(text, at + 1) == ?/

  defp skip(text, at) when at < byte_size(text) do
    case text |> from(at) |> Search.inline_space() do
      0 -> at
      size -> skip(text, at + size)
    end
  end

  defp skip(_text, at), do: at

  defp skip_any(text, at) do
    c = byte(text, at)
    if (c > 0 and c <= ?\s) or c >= 0x80, do: skip_any(text, at + 1), else: at
  end

  # the byte, or 0 outside the text
  defp byte(text, at) when at >= 0 and at < byte_size(text), do: :binary.at(text, at)
  defp byte(_text, _at), do: 0

  defp from(text, at), do: binary_part(text, at, byte_size(text) - at)
end
