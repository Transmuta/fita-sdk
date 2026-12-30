defmodule FitaSh.Tracing.QueryText do
  @moduledoc """
  The query of a database span (`db.query.text`, `db.statement`) without the values written in it: the app writes some
  by hand, and some instrumentations put each parameter in the place of its placeholder. What the query does stays: the
  words, the names and the placeholders. The rule is `queries_about`, in `contract/driver_text.json`.

  It runs on every span on its way out, whatever instrumentation made it, before the redaction and any cut. It goes
  forward over the bytes, once, and an end that isn't there takes everything up to the end.
  """

  alias FitaSh.Bridge
  alias FitaSh.Tracing.Commands

  @queries ["db.query.text", "db.statement"]
  @systems ["db.system.name", "db.system"]
  @operations ["db.operation.name", "db.operation"]

  # the systems by how their name starts
  @like_mysql ~w(mysql mariadb bigquery gcp.bigquery neo4j)
  @plain_backslash ~w(postgres sqlite mssql microsoft.sql_server oracle cockroachdb db2 ibm.db2 h2 hsqldb derby)
  @documents ~w(elasticsearch opensearch dynamodb aws.dynamodb couchdb)
  @commands ~w(redis valkey memcached)

  # What goes out has at most 32 thousand characters, of up to 4 bytes each: what comes after that isn't read.
  @max_out 4 * 32 * 1024
  # how long a name between quotes, a command and the start of a key are, at most
  @command 30
  @prefix 40

  defguardp is_digit(c) when c in ?0..?9
  defguardp is_letter(c) when c in ?a..?z or c in ?A..?Z
  # a letter, a digit, `_` or a character that isn't ASCII, where it isn't a space (`word?/1`)
  defguardp in_word(c) when is_letter(c) or is_digit(c) or c == ?_ or c >= 0x80

  @doc "The name and the attributes of a span, by name, without the values of its query."
  @spec hide_span(String.t(), map()) :: {String.t(), map()}
  def hide_span(name, attributes) do
    system = @systems |> Enum.find_value("", &written(attributes[&1])) |> String.downcase()
    known? = known(system)
    own = texts(attributes, @queries)
    operations = if known?, do: texts(attributes, @operations), else: []

    if own == [] and operations == [] do
      {name, attributes}
    else
      operation = with [{_key, operation} | _] <- operations, do: operation
      hide = &hide(&1, system, if(is_binary(operation), do: operation))

      # some instrumentations name the span after the beginning of the query
      its? =
        String.contains?(name, ["'", "\""]) or
          Enum.any?(own, fn {_key, query} -> String.starts_with?(query, name) end)

      # a command nobody knows is what somebody sent, and goes to the operation and to the name
      unknown = unknown(system, known?, own, operations)
      clean = fn text -> Enum.reduce(unknown, text, &hide_word/2) end
      queries = Map.new(own, fn {key, query} -> {key, hide.(query)} end)
      operations = Map.new(operations, fn {key, operation} -> {key, clean.(operation)} end)

      {clean.(if(its?, do: hide.(name), else: name)),
       attributes |> Map.merge(queries) |> Map.merge(operations)}
    end
  end

  defp texts(attributes, keys),
    do: for(key <- keys, text = written(attributes[key]), do: {key, text})

  # which words are commands, in the systems that have them
  defp known(system) do
    cond do
      String.starts_with?(system, @commands) -> &Commands.redis?/1
      String.starts_with?(system, "mongodb") -> &Bridge.mongodb_command?/1
      true -> nil
    end
  end

  # Each one as it is written, in capitals and in small letters.
  defp unknown(_system, nil, _own, _operations), do: []

  defp unknown(system, known?, own, operations) do
    words = Enum.flat_map(operations, fn {_key, operation} -> words(operation) end)

    first =
      if String.starts_with?(system, @commands),
        do: Enum.flat_map(own, fn {_key, query} -> first_word(query) end),
        else: []

    for word <- Enum.uniq(words ++ first),
        word != "?" and not known?.(word),
        written <- Enum.uniq([word, String.upcase(word), String.downcase(word)]),
        do: written
  end

  defp first_word(query),
    do: query |> binary_part(0, min(byte_size(query), @max_out)) |> words() |> Enum.take(1)

  defp words(text) do
    text = Bridge.skip_spaces(text)

    case word_until(text, [], 0) do
      0 -> []
      size -> [part(text, 0, size) | words(from(text, size))]
    end
  end

  # the word as `?`, where it is a whole one
  defp hide_word(word, text) do
    text
    |> :binary.matches(word)
    |> Enum.reduce({0, []}, fn {at, size}, {done, out} ->
      if whole?(text, at, size),
        do: {at + size, [out, part(text, done, at - done), "?"]},
        else: {done, out}
    end)
    |> then(fn {done, out} -> IO.iodata_to_binary([out, from(text, done)]) end)
  end

  defp whole?(text, at, size) do
    not in_word(before(text, at)) and not word?(from(text, at + size))
  end

  # the byte there, or a plain space for one in any script
  defp before(_text, 0), do: ?\s

  defp before(text, at) do
    c = :binary.at(text, at - 1)
    if c >= 0x80 and Bridge.space_before(text, at) > 0, do: ?\s, else: c
  end

  defp word?(<<c, _rest::binary>> = text) when c >= 0x80, do: Bridge.wide?(text)
  defp word?(<<c, _rest::binary>>), do: in_word(c)
  defp word?(<<>>), do: false

  # OpenTelemetry in Erlang takes an atom as a text
  defp written(value) when is_binary(value), do: value
  defp written(value) when value in [nil, true, false], do: nil
  defp written(value) when is_atom(value), do: Atom.to_string(value)
  defp written(_value), do: nil

  @doc """
  The query without the values in it. `system` is the span's `db.system.name`, or `db.system`, and `operation` what the
  span says it does, when it says it.
  """
  @spec hide(String.t(), String.t(), String.t() | nil) :: String.t()
  def hide(query, system, operation \\ nil) do
    system = String.downcase(system)
    Bridge.around_secrets(query, &without_values(&1, system, operation))
  end

  defp without_values(query, system, operation) do
    cond do
      String.starts_with?(system, @commands) ->
        command(query)

      String.starts_with?(system, "mongodb") ->
        mongodb(query, operation)

      document?(query) or String.starts_with?(system, @documents) ->
        Bridge.hide_document(query, :document)

      String.starts_with?(system, @like_mysql) ->
        rewrite(query, {:mysql, :escapes})

      String.starts_with?(system, @plain_backslash) ->
        rewrite(query, {quotes(query), :plain})

      true ->
        rewrite(query, {quotes(query), :unknown})
    end
  end

  # SQLite takes a text between double quotes, and GORM writes its values so
  defp quotes(query),
    do: if(Bridge.table_quote(query) == ?`, do: :texts, else: :sql)

  defp mongodb(query, operation) do
    if document?(query),
      do: Bridge.hide_document(query, {:command, operation}),
      else: mongodb_text(query)
  end

  # `find users {…}`, `users.find({…})`
  defp mongodb_text(query) do
    rest = Bridge.skip_spaces(query)
    size = word_until(rest, ~c"{[", 0)
    word = part(rest, 0, size)
    name = word |> :binary.split("(") |> hd() |> String.split(".") |> List.last()

    cond do
      size == 0 -> query
      Bridge.mongodb_command?(name) -> Bridge.hide_document(query, :document)
      true -> "?" <> Bridge.hide_document(from(rest, size), :document)
    end
  end

  # the size of what comes before a space or one of the signs
  defp word_until(<<c, rest::binary>> = text, signs, n) do
    if c in signs or space?(text), do: n, else: word_until(rest, signs, n + 1)
  end

  defp word_until(<<>>, _signs, n), do: n

  defp document?(query),
    do: match?(<<c, _rest::binary>> when c in ~c"{[", Bridge.skip_spaces(query))

  # Each piece says how many bytes it has and what goes in its place, or `nil` when it stays.
  defp rewrite(text, rules), do: rewrite(text, rules, 0, 0, 0, [])

  defp rewrite(text, rules, at, done, size, out)
       when at < byte_size(text) and size + at - done <= @max_out do
    before = before(text, at)
    rest = from(text, at)

    case if(escape_mark?(text, at, rules), do: {3, "?"}, else: piece(rest, before, rules)) do
      {length, nil} ->
        rewrite(text, rules, at + length, done, size, out)

      {length, instead} ->
        size = size + at - done + byte_size(instead)
        end_of = min(at + length, byte_size(text))
        rewrite(text, rules, end_of, end_of, size, [out, part(text, done, at - done), instead])
    end
  end

  # past what goes out, nothing that wasn't read
  defp rewrite(text, _rules, _at, done, size, out) do
    left = min(byte_size(text) - done, max(@max_out + 1 - size, 0))
    IO.iodata_to_binary([out, part(text, done, left)])
  end

  # `like '%a%' escape '\\'`: the backslash is the whole text there
  defp escape_mark?(text, at, {kind, _backslash}) do
    case from(text, at) do
      <<quote, ?\\, quote, _rest::binary>> when quote == ?' or (quote == ?" and kind != :sql) ->
        Bridge.escape_mark?(text, at + 1, quote)

      _other ->
        false
    end
  end

  # ----- SQL -----

  defp piece(<<?', _rest::binary>> = text, _before, {_kind, backslash}),
    do: {text_end(text, 1, ?', backslash), "?"}

  defp piece(<<?", _rest::binary>> = text, _before, {kind, backslash})
       when kind in [:mysql, :texts],
       do: {text_end(text, 1, ?", backslash), "?"}

  # a name, which stays: SQLite takes a value there
  defp piece(<<quote, _rest::binary>> = text, _before, _rules) when quote in ~c"\"`" do
    case find(text, <<quote>>, 1) do
      nil -> {byte_size(text), "?"}
      1 -> {2, nil}
      at -> {at + 1, if(Bridge.name?(part(text, 1, at - 1)), do: nil, else: "?")}
    end
  end

  defp piece(<<"--", rest::binary>> = text, _before, {:mysql, _backslash}) do
    # `5--3` is a subtraction there
    if rest == "" or space?(rest), do: {line(text), "-- ?"}, else: {1, nil}
  end

  defp piece(<<"--", _rest::binary>> = text, _before, _rules), do: {line(text), "--?"}
  defp piece(<<?#, _rest::binary>> = text, _before, {:mysql, _}), do: {line(text), "#?"}

  # `#tmp1` is a name in SQL Server, and `#7` isn't in any
  defp piece(<<?#, c, _rest::binary>> = text, _before, _rules) when is_digit(c),
    do: {1 + Bridge.number(from(text, 1)), "#?"}

  defp piece(<<"/*", _rest::binary>> = text, _before, _rules) do
    size = comment_end(text, 2, 1)
    closed? = size >= 4 and part(text, size - 2, 2) == "*/"
    {size, if(closed?, do: "/*?*/", else: "/*?")}
  end

  # a placeholder: `$1`, `?1`, `:1`
  defp piece(<<c, digit, rest::binary>>, before, _rules)
       when is_digit(digit) and (c in ~c"$?" or (c == ?: and not in_word(before))),
       do: {2 + Bridge.digits(rest), nil}

  defp piece(<<?$, rest::binary>> = text, _before, _rules) do
    case tag(rest) do
      nil -> {Bridge.word(text), nil}
      size -> {past(text, part(text, 0, size + 1), size + 1), "?"}
    end
  end

  defp piece(<<c, _rest::binary>> = text, _before, _rules) when is_digit(c),
    do: {Bridge.number(text), "?"}

  # `users.2fa`: the name goes on
  defp piece(<<?., c, _rest::binary>> = text, before, _rules) when is_digit(c) do
    if in_word(before) or before in ~c"\"`]",
      do: {1 + Bridge.word(from(text, 1)), nil},
      else: {Bridge.number(text), "?"}
  end

  defp piece(text, _before, {_kind, backslash}) do
    case Bridge.word(text) do
      0 -> {Bridge.character(text), nil}
      size when size > 2 -> {size, nil}
      size -> prefixed(String.downcase(part(text, 0, size), :ascii), text, size, backslash)
    end
  end

  # the text with a prefix: `E'…'`, `U&'…'`, and Oracle's `q'[…]'`
  defp prefixed(word, text, size, backslash) do
    case {word, from(text, size)} do
      {"u", <<"&'", _rest::binary>>} ->
        {text_end(text, size + 2, ?', backslash), "?"}

      {"e", <<?', _rest::binary>>} ->
        {text_end(text, size + 1, ?', :escapes), "?"}

      {q, <<?', rest::binary>>} when q in ~w(q nq) ->
        {oracle(text, rest, size + 1), "?"}

      {w, <<?', _rest::binary>>} when w in ~w(n x b) ->
        {text_end(text, size + 1, ?', backslash), "?"}

      _word ->
        {size, nil}
    end
  end

  defp oracle(text, <<open::utf8, _rest::binary>>, at) do
    close =
      case open do
        ?[ -> ?]
        ?( -> ?)
        ?< -> ?>
        ?{ -> ?}
        same -> same
      end

    past(text, <<close::utf8, ?'>>, at + byte_size(<<open::utf8>>))
  end

  defp oracle(text, _rest, _at), do: byte_size(text)

  # After the quote that closes the text that goes from `at` on.
  defp text_end(text, at, quote, backslash) do
    case from(text, at) do
      <<?\\, rest::binary>> ->
        case escaped(rest, quote, backslash) do
          nil -> byte_size(text)
          size -> text_end(text, at + size, quote, backslash)
        end

      <<^quote, ^quote, _rest::binary>> ->
        text_end(text, at + 2, quote, backslash)

      <<^quote, rest::binary>> ->
        if closes?(rest), do: at + 1, else: text_end(text, at + 1, quote, backslash)

      "" ->
        byte_size(text)

      rest ->
        text_end(text, at + plain(rest, 1), quote, backslash)
    end
  end

  # How many bytes the backslash takes with it. Before a quote, where the text ends depends on the database: `nil` when
  # nobody said which one it is.
  defp escaped(<<quote, _rest::binary>>, quote, :unknown), do: nil
  defp escaped(<<?\\, _rest::binary>>, _quote, :unknown), do: 2
  defp escaped(_rest, _quote, :escapes), do: 2
  defp escaped(_rest, _quote, _backslash), do: 1

  # not in `'O'Brien'`, which nobody escaped
  defp closes?(rest), do: not word?(rest)

  # how many bytes there are up to the next one that may matter
  defp plain(text, n) do
    case text do
      <<_before::binary-size(^n), c, _rest::binary>> when c not in ~c"'\"\\" -> plain(text, n + 1)
      _stop -> n
    end
  end

  defp comment_end(text, at, depth) do
    case from(text, at) do
      <<"/*", _rest::binary>> -> comment_end(text, at + 2, depth + 1)
      <<"*/", _rest::binary>> when depth == 1 -> at + 2
      <<"*/", _rest::binary>> -> comment_end(text, at + 2, depth - 1)
      <<_c, _rest::binary>> -> comment_end(text, at + 1, depth)
      "" -> byte_size(text)
    end
  end

  # `$$`, `$tag$`: the size of what comes after the first `$`
  defp tag(<<c, _rest::binary>>) when is_digit(c), do: nil
  defp tag(rest), do: tag(rest, 0)
  defp tag(<<?$, _rest::binary>>, n), do: n + 1
  defp tag(<<_c, rest::binary>> = text, n), do: if(word?(text), do: tag(rest, n + 1))
  defp tag(_rest, _n), do: nil

  defp line(text), do: find(text, "\n", 0) || byte_size(text)

  # ----- commands -----

  defp command(text) do
    if byte_size(text) <= @max_out and
         text |> :binary.split("\n", [:global]) |> Enum.all?(&hidden_command?/1),
       do: text,
       else: text |> Bridge.skip_spaces() |> first_argument()
  end

  # `SET ? ?`
  defp hidden_command?(line) do
    size = command_size(line)
    marks?(from(line, size)) and Commands.redis?(part(line, 0, size))
  end

  defp marks?(<<" ?", rest::binary>>), do: marks?(rest)
  defp marks?(rest), do: rest == ""

  defp first_argument(text) do
    size = command_size(text)
    rest = from(text, size)

    name = part(text, 0, size)

    if (rest != "" and not space?(rest)) or not Commands.redis?(name) do
      "?"
    else
      case Bridge.skip_spaces(rest) do
        "" -> name
        arguments -> name <> " " <> key_start(name, arguments) <> "?"
      end
    end
  end

  defp key_start(name, arguments) do
    with false <- String.downcase(name, :ascii) == "auth",
         {at, 1} when at in 1..@prefix <- :binary.match(arguments, ":"),
         prefix = part(arguments, 0, at),
         true <- prefix?(prefix) do
      prefix <> ":"
    else
      _none -> ""
    end
  end

  defp prefix?(<<c, rest::binary>>) when is_letter(c), do: prefix_rest?(rest)
  defp prefix?(_text), do: false
  defp prefix_rest?(<<c, rest::binary>>) when is_letter(c) or c in ~c"_-", do: prefix_rest?(rest)
  defp prefix_rest?(rest), do: rest == ""

  # a letter, then letters, digits, `_`, `.` or `-`
  defp command_size(<<c, rest::binary>>) when is_letter(c), do: command_size(rest, 1)
  defp command_size(_text), do: 0

  defp command_size(<<c, rest::binary>>, n)
       when n < @command and (is_letter(c) or is_digit(c) or c in ~c"_.-"),
       do: command_size(rest, n + 1)

  defp command_size(_rest, n), do: n

  defp space?(text), do: Bridge.space(text) > 0

  # ----- the text -----

  defp find(text, mark, at) when at < byte_size(text) do
    case :binary.match(text, mark, scope: {at, byte_size(text) - at}) do
      {found, _size} -> found
      :nomatch -> nil
    end
  end

  defp find(_text, _mark, _at), do: nil

  defp past(text, mark, at) do
    case find(text, mark, at) do
      nil -> byte_size(text)
      found -> found + byte_size(mark)
    end
  end

  defp part(text, at, size), do: binary_part(text, at, size)
  defp from(text, at) when at < byte_size(text), do: part(text, at, byte_size(text) - at)
  defp from(_text, _at), do: ""
end
