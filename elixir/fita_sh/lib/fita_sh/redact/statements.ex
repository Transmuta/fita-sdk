defmodule FitaSh.Redact.Statements do
  @moduledoc """
  The values the app wrote by hand in a statement that a library repeats in its error, or a log beside it: `[SQL:
  select … where email = '…']`. The statement stays and its values go. The rule is `statements_about`, in
  `contract/driver_text.json`, and what starts a statement is in `FitaSh.Redact.StatementShape`.

  They are looked for only inside a statement, one kind of library at a time, and each search goes forward.
  """

  import FitaSh.Redact.StatementShape,
    only: [is_digit: 1, is_letter: 1, is_written: 1, space: 2]

  alias FitaSh.Redact.{Objects, Order, Search, StatementShape}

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
  @value_stops %{?' => ["'", "\\"], ?" => ["\"", "\\"]}
  # a log's caller, in the line after the query, and the stack
  @called "↳"
  # what ends the piece of a line where a database says which word is wrong
  @near_stops ["\n", "'", "\""]
  @near " near "
  # what a driver's error starts with, right before what it says is wrong
  @before_near [@dash, ": Error ", ": ERROR", ": pq: ", ": near "]
  # what Go puts between the statement and the error, `insert …: Error 1062 (23000): Duplicate entry …`
  @said [
    ": Error ",
    ": ERROR: ",
    ": ERROR ",
    ": pq: ",
    ": SQLSTATE[",
    ": SQL logic error",
    ": near \"",
    ": no such table: ",
    ": no such column: ",
    ": UNIQUE constraint failed",
    ": NOT NULL constraint failed",
    ": CHECK constraint failed",
    ": FOREIGN KEY constraint failed"
  ]
  # what goes on after a dash in a subtraction, `a - b and`
  @goes_on ~w(and or from as then where order group limit)

  # what a mobile app writes before the list of the parameters, whose values may have no quotes: `… = ? args: [ana, 41]`
  @labels ~w(args bindargs arguments params parameters bindings)
  # what may be the mark of a parameter: `?`, `$1`, `%s`, `%(name)s`, `:name`, `@name`
  @placeholders ["?", "%s", "%S", "%(", ":", "@" | for(n <- 0..9, do: "$#{n}")]

  # how long a name between double quotes is, at most, and how far that word is from the dash
  @short 300
  @near_far 250

  # what a quote is part of the value before: `'O'Brien'`, which nobody escaped
  defguardp in_value(c) when is_letter(c) or is_digit(c)
  defguardp in_word(c) when in_value(c) or c in ~c"$@#"
  defguardp starts_word(c) when is_letter(c) or c in ~c"@#$"

  @typedoc """
  How the values are read: `mysql`, where what is between double quotes is a text and never a name; `texts`, of a library
  that writes its values there, unless its names are (`quoting/5`); `log`, the log of a query, with its parameters written
  after it, and how long it took, where the statement starts at `start` and has the mark of its first parameter at
  `placeholder` (`quoting/5` puts both); and where one that never closes ends (`unclosed`).
  """
  @type options :: %{
          optional(:mysql) => boolean(),
          optional(:texts) => boolean(),
          optional(:log) => boolean(),
          optional(:start) => non_neg_integer(),
          optional(:placeholder) => non_neg_integer(),
          optional(:unclosed) => :text | :bracket | :dash
        }
  @type spans :: [{non_neg_integer(), non_neg_integer()}]

  @doc "What says there may be a statement in the text (`FitaSh.Redact.Search`)."
  def starts, do: [@dash | Enum.map(@written, &elem(&1, 0))] ++ @bracketed ++ @said

  @doc "The marks that are looked for together (`FitaSh.Redact.Search`)."
  def marks,
    do:
      Map.values(@value_stops) ++
        [@near_stops, @before_near, @said, @placeholders, ["(", ")"]] ++
        for({_start, [_ | _] = ends} <- @written, do: ends)

  @doc """
  The text with each value replaced by `[redacted]`, up to the first statement with a sentence before it
  (`FitaSh.Redact.Order`). In `mysql`, the ones between double quotes too.
  """
  @spec hide({String.t(), Order.t()}, boolean()) :: {String.t(), Order.t()}
  def hide(read, mysql) do
    @written
    |> Enum.reduce(read, &written(&1, &2, mysql))
    |> before_error(mysql, false)
    |> in_brackets(mysql)
  end

  @doc "The same in every statement, whatever comes before it."
  @spec hide_all(String.t(), boolean()) :: String.t()
  def hide_all(text, mysql), do: {text, nil} |> hide(mysql) |> elem(0)

  @doc "The same, of only the statements before what a driver says, each one up to the last thing it may have said."
  @spec hide_before_error(String.t(), boolean()) :: String.t()
  def hide_before_error(text, mysql), do: {text, nil} |> before_error(mysql, true) |> elem(0)

  # ----- where the statement is -----

  defp written({start, _ends} = written, {text, order}, mysql) do
    state = %{mysql: mysql, spans: [], seen: %{}, order: Order.again(order)}
    state = text |> :binary.matches(start) |> written(written, text, 0, state)
    {Search.hide(text, state.spans), state.order}
  end

  defp written([], _written, _text, _past, state), do: state

  defp written([{found, _size} | rest], written, text, past, state) when found < past,
    do: written(rest, written, text, past, state)

  defp written([{found, size} | rest], {_start, ends} = written, text, past, state) do
    at = found + size
    {after?, order} = Order.after?(state.order, text, past, found)
    state = %{state | order: order}

    if after? do
      state
    else
      case written?(ends, text, found, at, state.seen) do
        {true, seen} ->
          to = statement_end(text, at, ends)
          {how, seen} = quoting(text, at, to, %{mysql: state.mysql}, seen)
          {past, spans} = read(text, at, to, how, state.spans)
          written(rest, written, text, past, %{state | spans: spans, seen: seen})

        {false, seen} ->
          written(rest, written, text, at, %{state | seen: seen})
      end
    end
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

  defp in_brackets({text, order}, mysql) do
    how = %{mysql: mysql, unclosed: :bracket}
    state = %{how: how, past: 0, spans: [], seen: %{}, order: Order.again(order)}
    state = brackets(text, 0, state)
    {Search.hide(text, state.spans), state.order}
  end

  # `past` is where the last statement ended
  defp brackets(text, at, state) do
    with {open, 1} <- Search.find(text, at, "["),
         {true, seen} <- opens?(text, open, state.seen),
         {false, order} <- Order.after?(state.order, text, state.past, open) do
      {how, seen} = quoting(text, open + 1, byte_size(text), state.how, seen)
      {at, spans} = read(text, open + 1, byte_size(text), how, state.spans)
      brackets(text, at, %{state | past: at, spans: spans, seen: seen, order: order})
    else
      nil -> state
      {true, order} -> %{state | order: order}
      {false, seen, open} -> brackets(text, open + 1, %{state | seen: seen})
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

  # ----- before what the driver says, anywhere in the text: a dash, or a colon and a database's error -----

  defp before_error({text, order}, mysql, to_last) do
    if Search.find(text, 0, @dash) || said(text, 0) < byte_size(text) do
      state = %{
        near: near(text, 0),
        said: said(text, 0),
        first: StatementShape.first_word(text, 0),
        seen: %{},
        how: %{mysql: mysql, unclosed: :dash},
        to_last: to_last,
        order: Order.again(order)
      }

      {spans, order} = errors(text, 0, state, [])
      {Search.hide(text, spans), order}
    else
      {text, order}
    end
  end

  @doc "Where what Go puts between a statement and its error is, from `from` on, or the end of the text."
  @spec said(String.t(), non_neg_integer()) :: non_neg_integer()
  def said(text, from) do
    case Search.find(text, from, @said) do
      nil -> byte_size(text)
      {at, size} -> if said?(text, at, at + size), do: at, else: said(text, at + 1)
    end
  end

  # `Error 1062 (23000): `, `ERROR 1062 `
  defp said?(text, at, to) do
    case binary_part(text, at, to - at) do
      ": Error " ->
        case from(text, to) do
          <<number::binary-size(4), " (", state::binary-size(5), "): ", _rest::binary>> ->
            digits(number, 0) == 4 and name_size(state, 0) == 5

          <<number::binary-size(4), ": ", _rest::binary>> ->
            digits(number, 0) == 4

          _other ->
            false
        end

      ": ERROR " ->
        match?(<<_::binary-size(4), " ", _::binary>>, from(text, to)) and
          digits(from(text, to), 0) == 4

      _other ->
        true
    end
  end

  @doc "Where a ` - ` that isn't the one of a subtraction (`a - b and`) is, from `from` on, or the end of the text."
  @spec said_by_dash(String.t(), non_neg_integer()) :: non_neg_integer()
  def said_by_dash(text, from) do
    case Search.find(text, from, @dash) do
      nil ->
        byte_size(text)

      {at, size} ->
        c = Search.byte(text, at + size)

        if c != nil and is_letter(c) and c != ?_ and not operand?(text, at + size),
          do: at,
          else: said_by_dash(text, at + 1)
    end
  end

  # does what comes after the dash go on as a statement does: `b,`, `b and`, or the end?
  defp operand?(text, at) do
    to = at + operand_size(from(text, at), 0)

    case text |> from(to) |> after_spaces() do
      <<c, _rest::binary>> when c in ~c",)=<>;+*/|-" -> true
      "" -> true
      rest -> goes_on?(rest) or goes_on_in?(from(text, at + 1), to - at - 1)
    end
  end

  defp operand_size(<<c, rest::binary>>, n)
       when is_letter(c) or is_digit(c) or c in ~c".\"$?:",
       do: operand_size(rest, n + 1)

  defp operand_size(_rest, n), do: n

  defp goes_on?(text) do
    size = text |> binary_part(0, min(byte_size(text), 6)) |> name_size(0)
    size in 2..5 and String.downcase(binary_part(text, 0, size), :ascii) in @goes_on
  end

  # the contract's expression takes the end of a word for one too: `band `
  defp goes_on_in?(_text, left) when left <= 0, do: false

  defp goes_on_in?(<<_c, rest::binary>> = text, left),
    do: goes_on?(text) or goes_on_in?(rest, left - 1)

  defp after_spaces(text) do
    case Search.space(text) do
      0 -> text
      size -> text |> from(size) |> after_spaces()
    end
  end

  @doc "Where the query was called from, in the next line (`↳ app/models/user.rb:12`), or the stack, or the end."
  @spec caller(String.t(), non_neg_integer()) :: non_neg_integer()
  def caller(text, from) do
    case Search.find(text, from, @breaks) do
      nil -> byte_size(text)
      {at, size} -> if called?(from(text, at + size), 0), do: at, else: caller(text, at + 1)
    end
  end

  defp called?(<<@called, _rest::binary>>, _n), do: true
  defp called?(<<"at ", _rest::binary>>, n), do: n > 0

  defp called?(text, n) do
    size = Search.space(text)
    size > 0 and n < 20 and called?(from(text, size), n + 1)
  end

  # the text in pieces, each one up to a line of the stack: what the driver said ends before it
  defp errors(text, at, state, spans) when at >= byte_size(text), do: {spans, state.order}

  defp errors(text, at, state, spans) do
    to = frame(text, at)
    dash = last(text, at, @dash, to) || -1
    {colon, said} = last_said(text, at, to, state.said, -1)
    state = %{state | said: said}
    last = max(dash, colon)

    if last < at do
      errors(text, to + 1, state, spans)
    else
      state = ahead(state, text, at)

      # with the database's word that it is a statement, its first word is enough, or the wrong one
      near? = state.near != nil and elem(state.near, 0) <= last
      sure = near? and :binary.at(text, elem(state.near, 0)) == ?\s
      start = if near?, do: wrong_word(text, at, state.near) || last, else: last
      {start, state} = first_statement(text, start, last, sure, state)
      stop = stop(state, start, last, colon)

      if start < stop,
        do: error(text, at, {start, stop, to + 1}, state, spans),
        else: errors(text, to + 1, state, spans)
    end
  end

  # a colon and an error are surer than a dash, but a value may have them too
  defp stop(%{to_last: false}, start, _last, colon) when colon > start, do: colon
  defp stop(_state, _start, last, _colon), do: last

  # the statement from `start` to `stop`, unless a sentence comes before it, and the next piece
  defp error(text, at, {start, stop, next}, state, spans) do
    case Order.after?(state.order, text, at, start) do
      {true, order} ->
        {spans, order}

      {false, order} ->
        {how, seen} = quoting(text, start, stop, state.how, state.seen)
        {past, spans} = read(text, start, stop, how, spans)
        errors(text, max(next, past), %{state | seen: seen, order: order}, spans)
    end
  end

  # the last one of the piece, and the first one after it
  defp last_said(_text, _at, to, said, last) when said >= to, do: {last, said}

  defp last_said(text, at, to, said, last),
    do: last_said(text, at, to, said(text, said + 1), if(said >= at, do: said, else: last))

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

  # The next ` - `, or `: ERROR`, with ` near "word` after it, on the same line and with no quote between them, and
  # that word: a database that did not understand the statement repeats it from the word that is wrong. Each piece
  # between two quotes is read once.
  defp near(text, from) do
    with {dash, _size} <- before_near(text, from, byte_size(text)),
         {stop, 1} <- Search.find(text, dash, @near_stops) do
      quoted = if Search.byte(text, stop - 1) == ?\\, do: stop - 1, else: stop

      with true <- Search.byte(text, stop) != ?\n and before?(text, quoted, @near),
           near = quoted - byte_size(@near),
           far when is_integer(far) <- back(text, near, max(dash, 0), @near_far),
           {dash, _size} <- before_near(text, far, near - 1) do
        {dash, wrong(from(text, stop + 1), 0), near}
      else
        _not_near -> near(text, stop)
      end
    end
  end

  defp before_near(text, from, last) do
    case Search.find(text, from, @before_near) do
      {at, _size} when at > last ->
        nil

      {at, size} = found ->
        if binary_part(text, at, size) == ": Error " and digits(from(text, at + size), 0) == 0,
          do: before_near(text, at + 1, last),
          else: found

      nil ->
        nil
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
      {_before, c} when c != nil and c >= 0x80 -> Search.inline_space_before(text, at) > 0
      _other -> true
    end
  end

  defp value_at?(text, at) do
    c = Search.byte(text, at)
    c != nil and (in_value(c) or (c >= 0x80 and Search.wide?(from(text, at))))
  end

  # the same for the character that ends there
  defp value_before?(text, at) do
    c = Search.byte(text, at - 1)
    c != nil and (in_value(c) or (c >= 0x80 and Search.inline_space_before(text, at) == 0))
  end

  defp before?(text, at, mark) do
    size = byte_size(mark)
    at >= size and binary_part(text, at - size, size) == mark
  end

  # ----- its values -----

  @doc """
  How the values of the statement that starts at `start` are read: what is between double quotes is a text too where the
  name of its first table is between backticks, and in the ones of `texts` where it isn't between double quotes.
  """
  @spec quoting(
          String.t(),
          non_neg_integer(),
          non_neg_integer(),
          options(),
          StatementShape.seen()
        ) :: {options(), StatementShape.seen()}
  def quoting(text, start, to, how, seen) do
    {how, seen} = first_table(text, start, to, how, seen)

    if Map.get(how, :log, false) do
      {at, seen} =
        case seen do
          %{placeholder: at} when at >= start -> {at, seen}
          _not_yet -> text |> placeholder(start) |> then(&{&1, Map.put(seen, :placeholder, &1)})
        end

      {Map.merge(how, %{start: start, placeholder: at}), seen}
    else
      {how, seen}
    end
  end

  defp first_table(_text, _start, _to, %{mysql: true} = how, seen), do: {how, seen}

  defp first_table(text, start, to, how, seen) do
    {{at, quote}, seen} = StatementShape.first_table(text, start, seen)
    quote = if at < to, do: quote
    {Map.put(how, :mysql, quote == ?` or (Map.get(how, :texts, false) and quote != ?")), seen}
  end

  @doc "Where the mark of the first parameter is, from `from` on, or the end of the text."
  @spec placeholder(String.t(), non_neg_integer()) :: non_neg_integer()
  def placeholder(text, from) do
    case Search.find(text, from, @placeholders) do
      nil ->
        byte_size(text)

      {at, size} ->
        if text |> binary_part(at, size) |> placeholder?(text, from, at),
          do: at,
          else: placeholder(text, at + 1)
    end
  end

  defp placeholder?(mark, text, _from, at) when mark in ["%(", "@"] do
    c = Search.byte(text, at + byte_size(mark))
    c != nil and (is_letter(c) or is_digit(c))
  end

  defp placeholder?(":", text, from, at) do
    c = Search.byte(text, at + 1)

    c != nil and is_letter(c) and c != ?_ and at > from and
      (Search.byte(text, at - 1) in ~c"(=," or Search.space_before(text, at) > 0)
  end

  defp placeholder?(_mark, _text, _from, _at), do: true

  @doc """
  Adds to `spans` (the last one first) the values that start between `from` and `to`, or before the bracket that closes:
  the last may end after it. What comes back is where it stopped.
  """
  @spec read(String.t(), non_neg_integer(), non_neg_integer(), options(), spans()) ::
          {non_neg_integer(), spans()}
  def read(text, from, to, how, spans) do
    where =
      Map.merge(%{mysql: false, log: false, unclosed: :text}, Map.merge(how, %{from: from, to: to}))

    pieces(text, from, where, 1, spans)
  end

  @doc "Adds what is from `from` to `to`, when there is something there."
  @spec cover(spans(), non_neg_integer(), non_neg_integer()) :: spans()
  def cover(spans, from, to), do: if(to > from, do: [{from, to} | spans], else: spans)

  defp pieces(_text, at, %{to: to}, _depth, spans) when at >= to, do: {at, spans}

  defp pieces(text, at, where, depth, spans),
    do: text |> from(at) |> piece(text, at, where, depth, spans)

  defp piece(<<c, _rest::binary>>, text, at, where, depth, spans) when c in ~c"'\"" do
    {at, spans} = quoted(text, at, c, where, spans)
    pieces(text, at, where, depth, spans)
  end

  defp piece(<<c, rest::binary>>, text, at, %{log: true} = where, depth, spans)
       when c in ~c"[{" do
    if (Search.space_before(text, at) > 0 and parameters?(rest, c, 0)) or
         (c == ?[ and where.placeholder < at and labelled?(text, at, where.start)) do
      {at, spans} = parameters(text, at + 1, if(c == ?[, do: "]", else: "}"), spans)
      pieces(text, at, where, depth, spans)
    else
      pieces(text, at + 1, where, if(c == ?[, do: depth + 1, else: depth), spans)
    end
  end

  defp piece(<<?[, _rest::binary>>, text, at, where, depth, spans),
    do: pieces(text, at + 1, where, depth + 1, spans)

  defp piece(<<?], _rest::binary>>, _text, at, %{unclosed: :bracket}, 1, spans),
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
  defp piece(<<c, digit, rest::binary>>, text, at, where, depth, spans)
       when c in ~c"?:" and is_digit(digit) do
    if c == ?: and at > where.from and value_before?(text, at),
      do: number(text, at + 1, where, depth, spans),
      else: pieces(text, at + 2 + digits(rest, 0), where, depth, spans)
  end

  defp piece(<<c, rest::binary>> = number, text, at, where, depth, spans) when is_digit(c) do
    case where.log and took_size(number, 1 + digits(rest, 0)) do
      size when is_integer(size) -> pieces(text, at + size, where, depth, spans)
      _value -> number(text, at, where, depth, spans)
    end
  end

  defp piece(<<?., c, _rest::binary>>, text, at, where, depth, spans) when is_digit(c),
    do: number(text, at, where, depth, spans)

  defp piece(<<?#, c, _rest::binary>>, text, at, where, depth, spans) when is_digit(c),
    do: number(text, at + 1, where, depth, spans)

  defp piece(<<?#, ?., c, _rest::binary>>, text, at, where, depth, spans) when is_digit(c),
    do: number(text, at + 1, where, depth, spans)

  defp piece(<<c, rest::binary>>, text, at, where, depth, spans) when starts_word(c),
    do: pieces(text, at + word_size(rest, 1), where, depth, spans)

  defp piece(<<c, _rest::binary>> = rest, text, at, where, depth, spans) when c >= 0x80 do
    size = Search.inline_space(rest)
    size = if size > 0, do: size, else: word_size(rest, 0)
    pieces(text, at + size, where, depth, spans)
  end

  defp piece(<<_c, rest::binary>>, text, at, where, depth, spans),
    do: pieces(text, min(at + other(rest, 1), where.to), where, depth, spans)

  # up to the next byte that may start a piece
  defp other(<<c, rest::binary>>, n)
       when c in ~c" \t\n\v\f\r,()=<>*+-/%;}|&!~^`",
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

  defp word_size(<<c, rest::binary>> = text, n) when c >= 0x80,
    do: if(Search.wide?(text), do: word_size(rest, n + 1), else: n)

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

  defp tag(<<c, rest::binary>> = text, n) when c >= 0x80,
    do: if(Search.wide?(text), do: tag(rest, n + 1))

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

  defp unclosed(text, from, %{unclosed: :bracket}), do: last_bracket(text, from)
  defp unclosed(_text, from, %{unclosed: :dash, to: stop}) when from <= stop, do: stop
  defp unclosed(text, _from, _where), do: byte_size(text)

  # the value of the quote at `open`, and what comes after it
  defp quoted(text, open, quote, where, spans) do
    from = open + 1
    text? = quote == ?' or where.mysql

    case closing(text, open, quote, text?) do
      nil ->
        # the quote that ends an `inspect`, with nothing after it, opens none
        if value?(from(text, from)),
          do: closed(text, open, unclosed(text, from, where), quote, text?, spans),
          else: {byte_size(text), spans}

      to ->
        closed(text, open, to, quote, text?, spans)
    end
  end

  defp closed(text, open, to, quote, text?, spans) do
    from = open + 1
    hidden? = to > from and (text? or not name?(text, from, to))
    spans = if hidden?, do: [{from, to} | spans], else: spans

    to = if escaped?(text, open, quote), do: past_slashes(text, to), else: to
    {if(Search.byte(text, to) == quote, do: to + 1, else: to), spans}
  end

  defp escaped?(text, open, quote), do: quote == ?" and Search.byte(text, open - 1) == ?\\

  defp past_slashes(text, at),
    do: if(Search.byte(text, at) == ?\\, do: past_slashes(text, at + 1), else: at)

  defp slashes_start(text, at, least) do
    if at > least and Search.byte(text, at - 1) == ?\\,
      do: slashes_start(text, at - 1, least),
      else: at
  end

  defp closing(text, open, quote, text?) do
    from = open + 1
    escaped? = escaped?(text, open, quote)

    cond do
      text? and escaped? ->
        closing_mark(text, from, slashes_start(text, open, 0))

      text? and escape_mark?(text, from, quote) ->
        open + 2

      text? ->
        value_end(text, from, quote, Map.fetch!(@value_stops, quote))

      escaped? ->
        with at when at != nil <- first(text, from, "\\\""), do: slashes_start(text, at, from)

      true ->
        first(text, from, "\"")
    end
  end

  # in a JSON, a quote of the value has more backslashes than the one that ends it
  defp closing_mark(text, from, start) do
    size = from - start

    with past when past != nil <- Objects.closing(text, from, binary_part(text, start, size)),
         do: past - size
  end

  defp first(text, from, mark), do: with({at, _size} <- Search.find(text, from, mark), do: at)

  # '' and \' are part of the value
  defp value_end(text, from, quote, stops) do
    with {at, 1} <- Search.find(text, from, stops) do
      case from(text, at) do
        <<?\\, _rest::binary>> -> value_end(text, at + 2, quote, stops)
        <<^quote, ^quote, _rest::binary>> -> value_end(text, at + 2, quote, stops)
        _quote -> if value_at?(text, at + 1), do: value_end(text, at + 1, quote, stops), else: at
      end
    end
  end

  @doc """
  Is what is between the quotes, from `from` on, the backslash of a `like '%a%' escape '\\'`? It is the whole value, and
  escapes no quote.
  """
  @spec escape_mark?(String.t(), non_neg_integer(), byte()) :: boolean()
  def escape_mark?(text, from, quote) do
    case from(text, from) do
      <<?\\, ^quote, ^quote, _rest::binary>> -> false
      <<?\\, ^quote, _rest::binary>> -> after_escape?(text, from - 1, 20)
      _other -> false
    end
  end

  defp after_escape?(text, at, left) do
    size = StatementShape.space_before(text, at)

    if size > 0 and left > 0 do
      after_escape?(text, at - size, left - 1)
    else
      before = Search.byte(text, at - 7)

      at >= 6 and String.downcase(binary_part(text, at - 6, 6), :ascii) == "escape" and
        (before == nil or not (is_letter(before) or is_digit(before) or before == ?$))
    end
  end

  # `args: `, `bindArgs=`, `params => `, from `least` on
  defp labelled?(text, at, least) do
    to = before_spaces(text, at, 2)

    to =
      case {Search.byte(text, to - 2), Search.byte(text, to - 1)} do
        {?=, ?>} -> to - 2
        {_before, c} when c in ~c":=" -> to - 1
        _none -> to
      end

    to = before_spaces(text, to, 2)

    Enum.any?(@labels, fn label ->
      start = to - byte_size(label)

      start > least and String.downcase(binary_part(text, start, to - start), :ascii) == label and
        not word_byte?(Search.byte(text, start - 1))
    end)
  end

  defp word_byte?(c), do: is_letter(c) or is_digit(c)

  defp before_spaces(_text, at, 0), do: at

  defp before_spaces(text, at, left),
    do: before_spaces(text, at - Search.space_before(text, at), left - 1)

  # The list or the object with the parameters: ` [["email", "ana"]]`, ` ["ana", 7]`, ` {"bindings": […]}`. A name of
  # SQL Server is between brackets too, and starts with a letter: `from [users]`.
  defp parameters?(<<c, _rest::binary>>, _open, _n) when c in ~c"\"'", do: true
  defp parameters?(<<?\\, c, _rest::binary>>, _open, _n) when c in ~c"\"'", do: true
  defp parameters?(<<c, _rest::binary>>, ?[, _n) when c in ~c"`[{(<~%#-" or is_digit(c), do: true
  defp parameters?(<<"\\`", _rest::binary>>, ?[, _n), do: true

  defp parameters?(text, open, n) do
    case Search.space(text) do
      size when size > 0 and n < 20 ->
        text |> from(size) |> parameters?(open, n + 1)

      _word ->
        size = name_size(binary_part(text, 0, min(byte_size(text), 6)), 0)

        open == ?[ and size in 3..5 and
          String.downcase(binary_part(text, 0, size), :ascii) in ~w(nil null none true false)
    end
  end

  # Up to what closes the last of them in the line, or in the text for an `inspect` in more than one. Past the end of
  # the statement too: what looks like one may be in a parameter.
  defp parameters(text, from, close, spans) do
    line =
      if Search.space(from(text, from)) > 0,
        do: byte_size(text),
        else: first(text, from, "\n") || byte_size(text)

    to = last(text, from, close, line) || line
    {min(to + 1, byte_size(text)), cover(spans, from, to)}
  end

  # how many bytes `5.1ms` has, which is how long the query took and no value of it, or `nil`
  defp took_size(text, n) do
    n =
      case from(text, n) do
        <<?., c, rest::binary>> when is_digit(c) -> n + 2 + digits(rest, 0)
        _other -> n
      end

    unit =
      case from(text, n) do
        <<unit::binary-size(2), _rest::binary>> when unit in ~w(ms us ns) -> 2
        <<unit::binary-size(3), _rest::binary>> when unit in ["µs", "μs"] -> 3
        <<?s, _rest::binary>> -> 1
        _other -> nil
      end

    if unit != nil and not value_at?(text, n + unit), do: n + unit
  end

  defp value?(<<c, _rest::binary>>) when in_value(c), do: true

  defp value?(<<c, rest::binary>> = text) when c >= 0x80 do
    size = Search.inline_space(text)
    size == 0 or rest |> from(size - 1) |> value?()
  end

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
