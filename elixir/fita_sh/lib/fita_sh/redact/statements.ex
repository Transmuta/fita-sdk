defmodule FitaSh.Redact.Statements do
  @moduledoc """
  The values the app wrote by hand in a statement that a library repeats in its error, or a log beside it: `[SQL:
  select … where email = '…']`. The statement stays and its values go. The rule is `statements_about`, in
  `contract/driver_text.json`, and what starts a statement is in `FitaSh.Redact.StatementShape`.

  They are looked for only inside a statement, one kind of library at a time, and each search goes forward.
  """

  import FitaSh.Redact.StatementShape,
    only: [is_digit: 1, is_letter: 1, is_written: 1, space: 2]

  alias FitaSh.Redact.{Search, StatementShape}

  # What comes before a statement, and what may come after it. After a colon (Ruby's sqlite3) it goes to the end of the
  # text, and only when it is one. In a text written with `inspect`, the line break comes as `\n`.
  @written [
    {"[SQL: ", ["]\n", "]\\n"]},
    {"Failed query: ", ["\nparams: ", "\\nparams: "]},
    {"### SQL: ", ["\n###", "\\n###"]},
    {":\n", nil},
    {":\\n", nil}
  ]
  # knex's `insert into … values ('ana') - duplicate key …`
  @dash " - "
  # Spring and jOOQ, and Hibernate's `[ERROR: …] [select …]`
  @bracketed ["SQL [", "SQL grammar [", "] ["]

  @breaks ["\n", "\\n"]
  @value_stops ["'", "\\"]
  # what ends the piece of a line where a database says which word is wrong
  @near_stops ["\n", "'", "\""]
  @near " near "

  # how long a name between double quotes is, at most, and how far that word is from the dash
  @short 300
  @near_far 250

  # what a quote is part of the value before: `'O'Brien'`, which nobody escaped
  defguardp in_value(c) when is_letter(c) or is_digit(c) or c >= 0x80
  defguardp in_word(c) when in_value(c) or c in ~c"$@#"
  defguardp starts_word(c) when is_letter(c) or c >= 0x80 or c in ~c"@#$"

  @doc "What says there may be a statement in the text (`FitaSh.Redact.Search`)."
  def starts, do: [@dash | Enum.map(@written, &elem(&1, 0))] ++ @bracketed

  @doc "The marks that are looked for together (`FitaSh.Redact.Search`)."
  def marks,
    do:
      [@value_stops, @near_stops, ["(", ")"]] ++
        for({_start, [_ | _] = ends} <- @written, do: ends)

  @doc "The text with each value replaced by `[redacted]`."
  @spec hide(String.t()) :: String.t()
  def hide(text), do: @written |> Enum.reduce(text, &written/2) |> before_dash() |> in_brackets()

  # ----- where the statement is -----

  defp written({start, ends}, text) do
    {_past, spans, _seen} =
      text
      |> :binary.matches(start)
      |> Enum.reduce({0, [], %{}}, fn {found, size}, {past, spans, seen} ->
        at = found + size

        with true <- found >= past,
             {true, seen} <- written?(ends, text, found, at, seen) do
          {at, spans} = read(text, at, statement_end(text, at, ends), :text, spans)
          {at, spans, seen}
        else
          {false, seen} -> {past, spans, seen}
          false -> {past, spans, seen}
        end
      end)

    Search.hide(text, Enum.reverse(spans))
  end

  # what SQLite did not understand may not even start as a statement
  defp written?(nil, text, found, at, seen) do
    if before?(text, found, "\": syntax error"),
      do: {true, seen},
      else: StatementShape.starts?(text, at, byte_size(text), seen)
  end

  defp written?(_ends, _text, _found, _at, seen), do: {true, seen}

  defp statement_end(text, _at, nil), do: byte_size(text)

  defp statement_end(text, at, ends) do
    case Search.find(text, at, ends) do
      {to, _size} -> to
      nil -> byte_size(text)
    end
  end

  defp in_brackets(text), do: Search.hide(text, text |> brackets(0, [], %{}) |> Enum.reverse())

  defp brackets(text, at, spans, seen) do
    with {open, 1} <- Search.find(text, at, "["),
         {true, seen} <- opens?(text, open, seen) do
      {at, spans} = read(text, open + 1, byte_size(text), :bracket, spans)
      brackets(text, at, spans, seen)
    else
      nil -> spans
      {false, seen, open} -> brackets(text, open + 1, spans, seen)
    end
  end

  defp opens?(text, at, seen) do
    cond do
      before?(text, at, "SQL grammar ") ->
        {true, seen}

      before?(text, at, "SQL ") and not before?(text, at, "executing SQL ") ->
        {true, seen}

      before?(text, at, "] ") ->
        case StatementShape.starts?(text, at + 1, byte_size(text), seen) do
          {true, seen} -> {true, seen}
          {false, seen} -> {false, seen, at}
        end

      true ->
        {false, seen, at}
    end
  end

  # ----- before a dash, anywhere in the text -----

  defp before_dash(text) do
    if Search.find(text, 0, @dash) do
      state = %{near: near(text, 0), first: StatementShape.first_word(text, 0), seen: %{}}
      Search.hide(text, text |> dashes(0, state, []) |> Enum.reverse())
    else
      text
    end
  end

  # the text in pieces, each one up to a line of the stack: what the driver said ends before it
  defp dashes(text, at, _state, spans) when at >= byte_size(text), do: spans

  defp dashes(text, at, state, spans) do
    to = frame(text, at)

    case last(text, at, @dash, to) do
      nil ->
        dashes(text, to + 1, state, spans)

      dash ->
        state = ahead(state, text, at)

        # with the database's word that it is a statement, its first word is enough, or the wrong one
        sure = state.near != nil and elem(state.near, 0) <= dash
        start = if sure, do: wrong_word(text, at, state.near) || dash, else: dash
        {start, state} = first_statement(text, start, dash, sure, state)

        if start < dash do
          {past, spans} = read(text, start, dash, :dash, spans)
          dashes(text, max(to + 1, past), state, spans)
        else
          dashes(text, to + 1, state, spans)
        end
    end
  end

  # what is before the piece that starts there is looked for again
  defp ahead(state, text, at) do
    near = if state.near != nil and elem(state.near, 0) < at, do: near(text, at), else: state.near
    first = if state.first < at, do: StatementShape.first_word(text, at), else: state.first
    %{state | near: near, first: first}
  end

  defp first_statement(_text, start, _dash, _sure, %{first: first} = state) when first >= start,
    do: {start, state}

  defp first_statement(text, start, dash, sure, %{first: first} = state) do
    {found?, seen} =
      cond do
        not starts_word?(text, first) -> {false, state.seen}
        sure -> {true, state.seen}
        true -> StatementShape.starts?(text, first, dash, state.seen)
      end

    state = %{state | seen: seen}

    if found?,
      do: {first, state},
      else:
        first_statement(text, start, dash, sure, %{
          state
          | first: StatementShape.first_word(text, first + 1)
        })
  end

  defp frame(text, at) do
    case Search.find(text, at, @breaks) do
      {found, size} ->
        if text |> from(found + size) |> at?(0), do: found, else: frame(text, found + 1)

      nil ->
        byte_size(text)
    end
  end

  defp at?(<<"at ", _rest::binary>>, n), do: n > 0

  defp at?(text, n) do
    size = Search.space(text)
    size > 0 and n < 20 and at?(from(text, size), n + 1)
  end

  # The next ` - ` with ` near "word` after it, on the same line and with no quote between them, and that word: a
  # database that did not understand the statement repeats it from the word that is wrong. Each piece between two quotes
  # is read once.
  defp near(text, from) do
    with {dash, _size} <- Search.find(text, from, @dash),
         {stop, 1} <- Search.find(text, dash, @near_stops) do
      quoted = if Search.byte(text, stop - 1) == ?\\, do: stop - 1, else: stop

      with true <- Search.byte(text, stop) != ?\n and before?(text, quoted, @near),
           near = quoted - byte_size(@near),
           far when is_integer(far) <- back(text, near, max(dash, 0), @near_far),
           {dash, _size} when dash + 2 <= near <- Search.find(text, far, @dash) do
        {dash, wrong(from(text, stop + 1), 0), near}
      else
        _not_near -> near(text, stop)
      end
    end
  end

  # that many characters before, or `least`
  defp back(_text, at, least, _characters) when at < least, do: nil
  defp back(_text, at, least, characters) when at == least or characters == 0, do: at

  defp back(text, at, least, characters) do
    if Search.byte(text, at - 1) in 0x80..0xBF,
      do: back(text, at - 1, least, characters),
      else: back(text, at - 1, least, characters - 1)
  end

  defp wrong(text, n) do
    case text do
      <<word::binary-size(^n), c, _rest::binary>> when is_letter(c) and n < 100 ->
        wrong(text, byte_size(word) + 1)

      <<word::binary-size(^n), _rest::binary>> ->
        word
    end
  end

  # the first place it is a whole word, before what the database said
  defp wrong_word(_text, _at, {_dash, "", _near}), do: nil

  defp wrong_word(text, at, {dash, word, _near} = near) do
    with {found, size} <- Search.find(text, at, word, dash - at) do
      # what comes after the last one is the ` - `
      if starts_word?(text, found) and not value_at?(text, found + size),
        do: found,
        else: wrong_word(text, found + 1, near)
    end
  end

  # is what comes before it not of the same word? The `n` of a `\n` isn't
  defp starts_word?(text, at) do
    case {Search.byte(text, at - 2), Search.byte(text, at - 1)} do
      {?\\, c} when is_written(c) -> true
      {_before, c} when c != nil and in_value(c) -> false
      _other -> true
    end
  end

  defp value_at?(text, at) do
    c = Search.byte(text, at)
    c != nil and in_value(c)
  end

  defp before?(text, at, mark) do
    size = byte_size(mark)
    at >= size and binary_part(text, at - size, size) == mark
  end

  # ----- its values -----

  # The ones that start before `to`, or before the bracket that closes: the last may end after it. `unclosed` says where
  # one that never closes ends. What comes back is where it stopped.
  defp read(text, from, to, unclosed, spans) do
    {at, spans} = pieces(text, from, {from, to, unclosed}, 1, spans)

    case spans do
      [{_from, last} | _] when at == :end -> {max(to, last), spans}
      _none -> {if(at == :end, do: to, else: at), spans}
    end
  end

  defp pieces(_text, at, {_from, to, _unclosed}, _depth, spans) when at >= to, do: {:end, spans}

  defp pieces(text, at, where, depth, spans),
    do: text |> from(at) |> piece(text, at, where, depth, spans)

  defp piece(<<c, _rest::binary>>, text, at, where, depth, spans) when c in ~c"'\"" do
    {at, spans} = quoted(text, at, c, where, spans)
    pieces(text, at, where, depth, spans)
  end

  defp piece(<<?[, _rest::binary>>, text, at, where, depth, spans),
    do: pieces(text, at + 1, where, depth + 1, spans)

  defp piece(<<?], _rest::binary>>, _text, at, {_from, _to, :bracket}, 1, spans),
    do: {at + 1, spans}

  defp piece(<<?], _rest::binary>>, text, at, where, depth, spans),
    do: pieces(text, at + 1, where, depth - 1, spans)

  defp piece(<<?\\, _rest::binary>>, text, at, where, depth, spans),
    do: pieces(text, at + max(space(text, at), 1), where, depth, spans)

  defp piece(<<?$, rest::binary>>, text, at, where, depth, spans) do
    {at, spans} = dollar(text, at, rest, where, spans)
    pieces(text, at, where, depth, spans)
  end

  # a placeholder, `?1` and `:1`, or `a[1:3]`
  defp piece(<<c, digit, rest::binary>>, text, at, {start, _to, _un} = where, depth, spans)
       when c in ~c"?:" and is_digit(digit) do
    if c == ?: and at > start and value_at?(text, at - 1),
      do: number(text, at + 1, where, depth, spans),
      else: pieces(text, at + 2 + digits(rest, 0), where, depth, spans)
  end

  defp piece(<<c, _rest::binary>>, text, at, where, depth, spans) when is_digit(c),
    do: number(text, at, where, depth, spans)

  defp piece(<<?., c, _rest::binary>>, text, at, where, depth, spans) when is_digit(c),
    do: number(text, at, where, depth, spans)

  defp piece(<<?#, c, _rest::binary>>, text, at, where, depth, spans) when is_digit(c),
    do: number(text, at + 1, where, depth, spans)

  defp piece(<<?#, ?., c, _rest::binary>>, text, at, where, depth, spans) when is_digit(c),
    do: number(text, at + 1, where, depth, spans)

  defp piece(<<c, rest::binary>>, text, at, where, depth, spans) when starts_word(c),
    do: pieces(text, at + word_size(rest, 1), where, depth, spans)

  defp piece(<<_c, rest::binary>>, text, at, where, depth, spans),
    do: pieces(text, at + other(rest, 1), where, depth, spans)

  # up to the next byte that may start a piece
  defp other(<<c, rest::binary>>, n)
       when c in ~c" \t\n\v\f\r,()=<>*+-/%;{}|&!~^`",
       do: other(rest, n + 1)

  defp other(_rest, n), do: n

  defp number(text, at, where, depth, spans) do
    to = at + number_size(from(text, at))
    pieces(text, to, where, depth, [{at, to} | spans])
  end

  @doc "How many bytes the number at the start of the text has: `1.5`, `0xFF`, `1e-5`."
  @spec number_size(String.t()) :: pos_integer()
  def number_size(text) do
    size = number_size(text, 0)

    with true <- :binary.at(text, size - 1) in ~c"eE" and not hex?(text),
         <<sign, digit, rest::binary>> when sign in ~c"+-" and is_digit(digit) <- from(text, size) do
      size + 2 + digits(rest, 0)
    else
      _no_exponent -> size
    end
  end

  defp number_size(<<c, rest::binary>>, n) when is_letter(c) or is_digit(c) or c == ?.,
    do: number_size(rest, n + 1)

  defp number_size(_rest, n), do: n

  defp hex?(<<?0, x, _rest::binary>>), do: x in ~c"xX"
  defp hex?(_text), do: false

  defp digits(<<c, rest::binary>>, n) when is_digit(c), do: digits(rest, n + 1)
  defp digits(_rest, n), do: n

  # a word, whose digits stay, and those of what comes after its dot: `users.2fa`
  defp word_size(<<c, rest::binary>>, n) when in_word(c), do: word_size(rest, n + 1)

  defp word_size(<<?., c, rest::binary>>, n) when is_digit(c), do: name_size(rest, n + 2)
  defp word_size(_rest, n), do: n

  defp name_size(<<c, rest::binary>>, n) when is_letter(c) or is_digit(c),
    do: name_size(rest, n + 1)

  defp name_size(_rest, n), do: n

  # `$1`, `$$ana$$`, `$tag$ana$tag$`, or a word
  defp dollar(_text, at, <<c, rest::binary>>, _where, spans) when is_digit(c),
    do: {at + 2 + digits(rest, 0), spans}

  defp dollar(text, at, rest, where, spans) do
    case tag(rest, 1) do
      nil ->
        size = word_size(rest, 1)

        if size > 1 and Search.byte(text, at + size - 1) == ?$,
          do: tagged(text, at, size, where, spans),
          else: {at + size, spans}

      size ->
        tagged(text, at, size, where, spans)
    end
  end

  defp tag(<<?$, _rest::binary>>, n), do: n + 1
  defp tag(<<c, rest::binary>>, n) when in_value(c), do: tag(rest, n + 1)
  defp tag(_rest, _n), do: nil

  defp tagged(text, at, size, where, spans) do
    from = at + size

    to =
      case Search.find(text, from, binary_part(text, at, size)) do
        {found, size} -> found + size
        nil -> unclosed(text, from, where)
      end

    {to, [{at, to} | spans]}
  end

  defp unclosed(text, _from, {_start, _to, :text}), do: byte_size(text)
  defp unclosed(text, from, {_start, _to, :bracket}), do: last_bracket(text, from)
  defp unclosed(_text, from, {_start, dash, :dash}) when from <= dash, do: dash
  defp unclosed(text, _from, _where), do: byte_size(text)

  # the value of the quote at `open`, and what comes after it
  defp quoted(text, open, quote, where, spans) do
    from = open + 1

    case closing(text, open, quote) do
      nil ->
        # the quote that ends an `inspect`, with nothing after it, opens none
        if value?(from(text, from)),
          do: closed(text, from, unclosed(text, from, where), quote, spans),
          else: {byte_size(text), spans}

      to ->
        closed(text, from, to, quote, spans)
    end
  end

  defp closed(text, from, to, quote, spans) do
    hidden? = to > from and (quote == ?' or not name?(text, from, to))
    spans = if hidden?, do: [{from, to} | spans], else: spans

    case from(text, to) do
      <<"\\\"", _rest::binary>> when quote == ?" -> {to + 2, spans}
      <<"\\\"", _rest::binary>> -> {to + 1, spans}
      <<^quote, _rest::binary>> -> {to + 1, spans}
      _other -> {to, spans}
    end
  end

  defp closing(text, open, ?'), do: value_end(text, open + 1)

  defp closing(text, open, ?") do
    mark = if before?(text, open, "\\"), do: "\\\"", else: "\""
    with {at, _size} <- Search.find(text, open + 1, mark), do: at
  end

  # '' and \' are part of the value
  defp value_end(text, from) do
    with {at, 1} <- Search.find(text, from, @value_stops) do
      case from(text, at) do
        <<?\\, _rest::binary>> -> value_end(text, at + 2)
        <<"''", _rest::binary>> -> value_end(text, at + 2)
        <<_quote, c, _rest::binary>> when in_value(c) -> value_end(text, at + 1)
        _closes -> at
      end
    end
  end

  defp value?(<<c, _rest::binary>>) when in_value(c), do: true
  defp value?(<<_c, rest::binary>>), do: value?(rest)
  defp value?(<<>>), do: false

  # For a quote that never closes: the statement goes up to the last bracket, and what the database said stays. In a
  # text that was cut, that bracket may be the value's.
  defp last_bracket(text, from) do
    size = byte_size(text)
    redacted = FitaSh.Redact.redacted()

    with false <- String.ends_with?(text, "…"),
         at when is_integer(at) <- last(text, from, "]; ", size) || last(text, from, "]", size),
         false <-
           String.starts_with?(from(text, from), redacted) and at == from + byte_size(redacted) - 1 do
      at
    else
      _none -> size
    end
  end

  defp last(text, from, mark, to) do
    case from < to && Search.all(text, from, mark, to - from) do
      [_ | _] = found -> found |> List.last() |> elem(0) |> overlapped(text, mark, to)
      _none -> nil
    end
  end

  # in ` - - `, the last one starts inside the one before it
  defp overlapped(at, text, mark, to) do
    case Search.find(text, at + 1, mark, to - at - 1) do
      {next, _size} -> overlapped(next, text, mark, to)
      nil -> at
    end
  end

  @doc "Is it a name, and not the value of who mixed up the quotes?"
  @spec name?(String.t(), non_neg_integer(), non_neg_integer()) :: boolean()
  def name?(text, from, to),
    do: to > from and to - from <= @short and name?(binary_part(text, from, to - from))

  defp name?(<<c, rest::binary>>) when is_letter(c) or is_digit(c) or c in ~c".$ -",
    do: name?(rest)

  defp name?(rest), do: rest == ""

  defp from(text, at) when at < byte_size(text), do: binary_part(text, at, byte_size(text) - at)
  defp from(_text, _at), do: ""
end
