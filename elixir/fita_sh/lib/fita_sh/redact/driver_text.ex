defmodule FitaSh.Redact.DriverText do
  @moduledoc """
  What a driver writes in a text and never leaves the app (`contract/driver_text.json`): the password in a connection
  address (`FitaSh.Redact.Addresses`), and the values of the row that a database quotes in its error
  (`FitaSh.Redact.Rows`, and here, the lines of Postgres), with the statement a library repeats beside it
  (`FitaSh.Redact.Statements`), the query an ORM logs (`FitaSh.Redact.QueryLog`), and the command MongoDB's drivers do
  (`FitaSh.Redact.CommandLog`). The app repeats that text in its
  own errors and logs, so it is looked for in every text, and no option lets it through.

  What says where it broke stays: the user and the host, the constraint, the table and the columns.

  Each search walks the text only once, without regular expressions (the reason is in `FitaSh.Redact.text/2`).
  """

  alias FitaSh.Redact

  alias FitaSh.Redact.{
    Addresses,
    CommandLog,
    Edits,
    Objects,
    Order,
    QueryFields,
    QueryLog,
    Rows,
    Search,
    Statements,
    StatementShape
  }

  # the two spaces only Postgres writes, in the languages of the server Fita's customers use
  @labels for label <-
                ~w(DETAIL DETALHE DETALLE CONTEXT CONTEXTO QUERY CONSULTA STATEMENT COMANDO SENTENCIA),
              break <- ["\n", "\\n"],
              do: "#{break}#{label}:  "
  @numbered for label <- ~w(LINE LINHA LINEA LÍNEA),
                break <- ["\n", "\\n"],
                do: "#{break}#{label} "
  # the line break, which `inspect` writes as `\n`
  @breaks ["\n", "\\n"]
  # what MongoDB says of a document that does not pass the collection's validation: the value it had
  @considered ["failingDocumentId", "consideredValue"]
  # what says that the database is MySQL or MariaDB, where what is between double quotes is a text, in small letters
  @mysql [
    "error in your sql syntax",
    "mysql",
    "my_sql",
    "myxql",
    "mariadb",
    "error ",
    "sqlstate[",
    "er_",
    "unknown column '",
    "duplicate entry '"
  ]
  # how much of a line says whether its value is already gone
  @line 2000

  defguardp is_word(c) when c in ?a..?z or c in ?A..?Z or c in ?0..?9 or c == ?_

  @doc "Where the lines of Postgres start (`FitaSh.Redact.Search`)."
  def lines, do: @labels ++ @numbered

  @typedoc """
  What else is known of a text besides what is written in it: that the database is MySQL or MariaDB, and that the logger is
  the one of an ORM's queries, or what GORM gives a structured one.
  """
  @type known :: %{
          optional(:mysql) => boolean(),
          optional(:query) => boolean(),
          optional(:gorm) => boolean()
        }

  @doc "The marks that are looked for together (`FitaSh.Redact.Search`)."
  def marks, do: [@considered, @mysql]

  @doc "The text without the passwords and the values a driver wrote in it."
  @spec hide(String.t(), known()) :: String.t()
  def hide(text, known \\ %{}),
    do: text |> Addresses.hide() |> CommandLog.around(&hide_all(&1, known, &2))

  defp hide_all(text, known, log?) do
    if Map.get(known, :query, false) do
      # a text that is only a row goes first: a value in it could be taken for the start of a query
      case QueryLog.hide_row(text) do
        ^text -> text |> hide_known(known, log?) |> QueryLog.hide_opening()
        row -> row
      end
    else
      hide_known(text, known, log?)
    end
  end

  # What comes first is what the text is, and the rules read it in that order. But where a statement ends is not always
  # certain: a value may have a quote nobody escaped, or a database's error in it, and a text may be many logs, one
  # after the other. So each rule also reads, alone, the text as it came, and what any of the readings hides is hidden.
  defp hide_known(text, known, log?) do
    in_order = in_order(text, known)

    # most texts have neither a value nor a statement, and are read once
    if in_order == text and StatementShape.first_word(text, 0) == byte_size(text),
      do: text,
      else: Edits.hide_any(text, &readings(&1, known, log? or in_order != text))
  end

  defp readings(text, known, joined?) do
    known = Map.put_new(known, :query, false)
    alone = Map.put(known, :mysql, mysql?(text, known))

    sentences = hide_sentences(text, 0)

    # a value in a sentence may have `params: [` in it, which takes what is after it, a query with values too
    told = Edits.blank_hidden(text, sentences)

    # in standard SQL a backslash escapes nothing: the quote after it closes the value
    standard = String.replace(text, "\\'", "x'")

    [{text, sentences}, {text, QueryLog.hide_leads(text, alone)}] ++
      statement_readings(text, known, alone, joined?) ++
      if(told == text, do: [], else: [{told, in_order(told, known)}]) ++
      if(standard == text, do: [], else: statement_readings(standard, known, alone, joined?))
  end

  # the ones that look for a statement
  defp statement_readings(text, known, alone, joined?) do
    left = [
      in_order(text, known),
      Statements.hide_all(text, alone.mysql),
      Statements.hide_before_error(text, alone.mysql),
      QueryLog.hide_each(text, alone, joined?)
    ]

    # as though the statements with more words before the table weren't any: what follows them may be read otherwise
    plainer = StatementShape.blank_words(text)
    others = if plainer == text, do: [], else: [{plainer, in_order(plainer, known)}]
    Enum.map(left, &{text, &1}) ++ others
  end

  # knowing the logger never hides less: its rules read what is left of the text after all the others
  defp in_order(text, known) do
    if Map.get(known, :query, false),
      do: text |> read(%{known | query: false}) |> read(known),
      else: read(text, known)
  end

  # only what is between double quotes changes with it
  defp mysql?(text, known),
    do: String.contains?(text, "\"") and (Map.get(known, :mysql, false) or mysql?(text))

  defp read(text, known) do
    if Map.get(known, :query, false) or Search.has?(text, :driver) or
         Search.has?(text, :query_clue) do
      known = Map.put(known, :mysql, mysql?(text, known))
      {text, %{rest: rest}} = hide_queries({text, Order.new()}, known)

      # the sentences before a query, and then every query
      text =
        if rest > 0,
          do: {hide_sentences(text, rest), nil} |> hide_queries(known) |> elem(0),
          else: text

      text |> hide_sentences(0) |> hide_lines()
    else
      text
    end
  end

  # an object first, before anything reads the statement in it as one of a sentence
  defp hide_queries(read, known) do
    read
    |> QueryFields.hide(known.mysql)
    |> Statements.hide(known.mysql)
    |> QueryLog.hide(known)
  end

  # the ones that start before the last `rest` bytes
  defp hide_sentences(text, rest),
    do: text |> hide_considered(rest) |> hide_not_address(rest) |> Rows.hide(rest)

  # ----- the database -----

  @doc "Does the name of a class or of a file, or what is in a text, say that the database is MySQL or MariaDB?"
  @spec mysql?(String.t()) :: boolean()
  def mysql?(text),
    do:
      not (String.contains?(text, "[Microsoft]") or oracle?(text, 0)) and
        text |> String.downcase(:ascii) |> mysql_said?(0)

  # `ORA-00933`
  defp oracle?(text, from) do
    case Search.find(text, from, "ORA-") do
      nil ->
        false

      {at, size} ->
        {before, c} = {Search.byte(text, at - 1), Search.byte(text, at + size)}

        (c in ?0..?9 and (before == nil or not is_word(before))) or oracle?(text, at + 1)
    end
  end

  defp mysql_said?(text, from) do
    case Search.find(text, from, @mysql) do
      nil ->
        false

      {at, size} ->
        mark = binary_part(text, at, size)

        (starts?(mark, text, at) and says?(mark, from(text, at + size))) or
          mysql_said?(text, at + 1)
    end
  end

  defp starts?(mark, text, at)
       when mark in ["error ", "sqlstate[", "er_", "unknown column '", "duplicate entry '"] do
    c = Search.byte(text, at - 1)
    c == nil or not is_word(c)
  end

  defp starts?(_mark, _text, _at), do: true

  # `error 1062 (23000)`
  defp says?("error ", <<number::binary-size(4), " (", state::binary-size(5), ")", _::binary>>),
    do: digits?(number) and word?(state)

  defp says?("error ", _rest), do: false
  # `SQLSTATE[42S22]`, and `SQLSTATE[23000]: Integrity constraint violation: 1062 `
  defp says?("sqlstate[", <<"42s", a, b, "]", _::binary>>) when a in ?0..?9 and b in ?0..?9,
    do: true

  defp says?("sqlstate[", <<state::binary-size(5), "]: ", rest::binary>>) do
    with true <- word?(state),
         {at, _size} when at > 0 <- Search.find(rest, 0, ":", 401),
         <<": ", c, number::binary-size(3), " ", _::binary>> when c in ?1..?9 <- from(rest, at) do
      digits?(number) and not String.contains?(binary_part(rest, 0, at), "\n")
    else
      _other -> false
    end
  end

  defp says?("sqlstate[", _rest), do: false
  # `ER_NO_SUCH_TABLE`
  defp says?("er_", rest), do: code?(rest, 0)
  defp says?(_mark, _rest), do: true

  defp code?(<<c, rest::binary>>, n) when c in ?a..?z and n < 30, do: code?(rest, n + 1)
  defp code?(<<?_, _rest::binary>>, n), do: n >= 2
  defp code?(_rest, _n), do: false

  defp digits?(text), do: for(<<c <- text>>, c not in ?0..?9, do: c) == []
  defp word?(text), do: for(<<c <- text>>, not is_word(c), do: c) == []

  # ----- MongoDB's validation -----

  defp hide_considered(text, rest) do
    if Search.find(text, 0, @considered),
      do: Search.hide(text, considered(text, 0, byte_size(text) - rest, [])),
      else: text
  end

  defp considered(text, from, limit, spans) do
    case Search.find(text, from, @considered) do
      nil ->
        Enum.reverse(spans)

      {at, size} ->
        start = value_start(text, at + size)
        to = if start != nil and start <= limit, do: Objects.end_of_value(text, start)

        considered(text, to || start || at + size, limit, cover(spans, start, to))
    end
  end

  defp cover(spans, _start, nil), do: spans
  defp cover(spans, start, to), do: Statements.cover(spans, start, to)

  # after `: `, `=` or `=>`, with the quote of the name before it, and the `s` of `consideredValues`
  defp value_start(text, at) do
    at = if Search.byte(text, at) == ?s, do: at + 1, else: at
    at = text |> after_quote(at) |> after_spaces(text, 20)

    case from(text, at) do
      "=>" <> _rest -> after_spaces(at + 2, text, 20)
      <<c, _rest::binary>> when c in ~c":=" -> after_spaces(at + 1, text, 20)
      _other -> nil
    end
  end

  defp after_quote(text, at) do
    to = after_slashes(text, at)
    if Search.byte(text, to) in [?", ?'], do: to + 1, else: at
  end

  defp after_slashes(text, at),
    do: if(Search.byte(text, at) == ?\\, do: after_slashes(text, at + 1), else: at)

  defp after_spaces(at, _text, 0), do: at

  defp after_spaces(at, text, left) do
    case text |> from(at) |> Search.space() do
      0 -> at
      size -> after_spaces(at + size, text, left - 1)
    end
  end

  # ----- Python's address, where the value comes before the sentence -----

  @argument "invalid input for query argument $"

  defp hide_not_address(text, rest) do
    case :binary.matches(text, Order.not_address()) do
      [] -> text
      found -> Search.hide(text, not_addresses(found, text, 0, byte_size(text) - rest, []))
    end
  end

  defp not_addresses([], _text, _past, _limit, spans), do: Enum.reverse(spans)

  defp not_addresses([{at, size} | rest], text, past, limit, spans) do
    line = Rows.line_start(text, past, at)

    # asyncpg's has the value twice, and a sentence of its own
    span =
      if Search.find(text, line, @argument, at - line),
        do: nil,
        else: address(text, line, at, limit, before_digits(text, at, line))

    not_addresses(rest, text, at + size, limit, if(span, do: [span | spans], else: spans))
  end

  defp address(_text, _line, at, _limit, digits) when digits < at, do: {digits, at}

  # the first quote of the line that opens a value: this one may have others inside
  defp address(text, line, at, limit, _none) do
    quote = Search.byte(text, at - 1)

    with true <- at > line and quote in [?", ?'],
         {start, _to} = span when start <= limit <- opening(text, line, at - 1, quote) do
      span
    else
      _none -> nil
    end
  end

  defp opening(text, from, to, quote) do
    with {open, 1} <- Search.find(text, from, <<quote>>, to - from) do
      before = Search.byte(text, open - 1)
      prefix = before in ~c"bB" and Search.byte(text, open - 2)

      if before == nil or not is_word(before) or prefix == nil or
           (is_integer(prefix) and not is_word(prefix)),
         do: if(open + 1 < to, do: {open + 1, to}),
         else: opening(text, open + 1, to, quote)
    end
  end

  defp before_digits(text, at, least) do
    if at > least and Search.byte(text, at - 1) in ?0..?9,
      do: before_digits(text, at - 1, least),
      else: at
  end

  # ----- the lines of Postgres -----

  defp hide_lines(text) do
    spans = text |> Search.matches(:line) |> line_spans(text, 0, [])
    Search.hide(text, spans)
  end

  defp line_spans([], _text, _past, spans), do: Enum.reverse(spans)

  defp line_spans([{at, size} | rest], text, past, spans) do
    with true <- at >= past,
         from when is_integer(from) <- line_start(text, at, size),
         # the sentence stays when its value is already gone: it says the constraint's columns
         false <- hidden?(text, from) do
      to = line_end(text, from)
      line_spans(rest, text, to, [{from, to} | spans])
    else
      _not_hidden -> line_spans(rest, text, past, spans)
    end
  end

  defp line_start(text, at, size) do
    to = at + size

    cond do
      binary_part(text, at, size) not in @numbered -> to
      # the number went with the statement before it
      String.starts_with?(from(text, to), "[redacted]: ") -> to + 12
      true -> after_number(from(text, to), to, 0)
    end
  end

  # `LINE 1: `
  defp after_number(<<c, rest::binary>>, at, n) when c in ?0..?9 and n < 9,
    do: after_number(rest, at + 1, n + 1)

  defp after_number(<<": ", _rest::binary>>, at, n) when n > 0, do: at + 2
  defp after_number(_rest, _at, _n), do: nil

  defp hidden?(text, from) do
    size = min(byte_size(text) - from, @line)
    [line | _more] = text |> binary_part(from, size) |> :binary.split(@breaks)

    String.starts_with?(line, Redact.redacted()) or
      String.contains?(line, [")=(#{Redact.redacted()}", "contains (#{Redact.redacted()}"])
  end

  defp line_end(text, from) do
    case Search.find(text, from, @breaks) do
      {at, n} -> if another?(from(text, at + n)), do: at, else: line_end(text, at + n)
      nil -> byte_size(text)
    end
  end

  # what may come after one: another of its lines, a library's, or the stack
  defp another?(<<c, _rest::binary>>) when c in ~c"[(", do: true
  defp another?("Caused by: " <> _rest), do: true
  defp another?(<<c, rest::binary>>) when c in ~c" \t", do: stack?(rest)
  defp another?(line), do: label?(line, 0)

  defp stack?(<<c, rest::binary>>) when c in ~c" \t", do: stack?(rest)
  defp stack?(rest), do: String.starts_with?(rest, ["at ", "... "])

  # `HINT: `, `POSIÇÃO: `
  defp label?(<<c::utf8, rest::binary>>, n) when (c in ?A..?Z or c in ~c"ÇÃÉÍ") and n < 12,
    do: label?(rest, n + 1)

  defp label?(": " <> _rest, n), do: n >= 4
  defp label?(" " <> rest, n), do: n >= 4 and after_number(rest, 0, 0) != nil
  defp label?(_line, _n), do: false

  defp from(text, at) when at < byte_size(text), do: binary_part(text, at, byte_size(text) - at)
  defp from(_text, _at), do: ""
end
