defmodule FitaSh.Redact.Rows do
  @moduledoc """
  The values of the row that a database, or the library over it, quotes in a sentence of its error: `Key
  (email)=(…) already exists.`, `Duplicate entry '…' for key`, the parameters of a query. The rule is `rows_about`, in
  `contract/driver_text.json`; what is beyond it is what Postgrex and Ecto write.

  The sentences are looked for one after the other, in the contract's order, and each one reads the text once: the
  search goes on from the end of the value it found.
  """

  alias FitaSh.Redact.{Search, Statements}

  # how far the columns of a key go, in bytes: 1000 characters, with room for the accents
  @columns 1200
  # how far the value is from the start of a sentence with something in between: `for type integer: "`
  @type_name 300
  # the same for Prisma, which writes lines of the app's code there
  @code 2000
  # how long what may be a word or a name is, at most
  @short 300
  # how far the pieces of Ecto's and Postgrex's sentences can be from each other
  @near 1000

  # in a term written with `inspect`, the line break comes as `\n`
  @breaks ["\n", "\\n"]
  @key_ends [
    ") already exists",
    ") is not present in",
    ") is still referenced",
    ") conflicts with"
  ]

  # what is before the columns of a key: a formula, `f(x)=(a+b)`, has no space, and a key is in one line
  @columns_start [" (", "\n"]

  # What comes before the value; what opens it, and where it ends. The value may be right after the start (`nil`), in
  # quotes that `inspect` may have escaped (`"`), or after a mark at most that many bytes further on
  # (`{": ", "\"", 300}`).
  @sentences [
    # Postgres, in any language of the server: `Key (email)=(ana@example.com) already exists.`
    {")=(", nil, {:key, @key_ends}},
    {"Failing row contains (", nil, :row},
    {"invalid input syntax for ", {": ", "\"", @type_name}, {:last, "\""}},
    {"invalid input value for ", {": ", "\"", @type_name}, {:last, "\""}},
    {"malformed array literal: ", "\"", {:last, "\""}},
    {"malformed record literal: ", "\"", {:last, "\""}},
    {"field value out of range: ", "\"", {:last, "\""}},
    {"value ", "\"", {:up_to, ["\" is out of range", "\\\" is out of range"]}},
    {" at or near ", "\"", :near},
    {"column ", "\"", {:unless_name, ["\" does not exist", "\\\" does not exist"]}},
    # SQLite
    {"near ", "\"", {:unless_word, ["\": syntax error", "\\\": syntax error"]}},
    {"unrecognized token: ", "\"", {:last, "\""}},
    # MySQL and MariaDB
    {"Duplicate entry ", "'", :entry},
    {"Truncated incorrect ", {" value: ", "'", @type_name}, {:last, "'"}},
    {" value: ", "'", {:up_to, ["' for column", "' for function"]}},
    {" near ", "'", {:up_to, ["' at line "]}},
    # SQL Server
    {"The duplicate key value is (", nil, {:first, ")."}},
    {"varchar value ", "'", {:up_to, ["' to data type"]}},
    {"Truncated value: ", "'", {:last, "'"}},
    # Oracle
    {"row with column values (", nil, {:last, ")"}},
    # MongoDB
    {"dup key: {", nil, {:last, "}"}},
    # the parameters a library adds
    {"\nparams: ", nil, :rest},
    {"\\nparams: ", nil, :rest},
    {"[parameters: ", nil, {:last, "]"}},
    # Go, about an address it could not read
    {"invalid port ", "\"", {:up_to, ["\" after host", "\\\" after host"]}},
    {"invalid URL escape ", "\"", {:last, "\""}},
    # Postgres, a value that does not fit its format
    {"invalid value ", "\"", {:up_to, ["\" for \"", "\\\" for \\\""]}},
    # Java's Postgres driver: a value of the wrong type, and the statement with a quote that never closes
    {"Bad value for type ", {" : ", nil, @type_name}, :line},
    {"Bad value for type timestamp/date/time: ", nil, :line},
    {" started at position ", {" in SQL ", nil, @type_name}, {:first, ". Expected "}},
    # Laravel writes the values in the statement with no quotes: the whole of it goes
    {" (Connection: ", {", SQL: ", nil, @type_name}, :parenthesis},
    {" (SQL: ", nil, :parenthesis},
    # more of Postgres
    {"role ", "\"", {:unless_name, ["\" does not exist", "\\\" does not exist"]}},
    {"database ", "\"", {:unless_name, ["\" does not exist", "\\\" does not exist"]}},
    {"relation ", "\"", {:unless_name, ["\" does not exist", "\\\" does not exist"]}},
    {"invalid value for parameter ", {": ", "\"", @type_name}, {:last, "\""}},
    {" in tsquery: ", "\"", {:last, "\""}},
    {"time zone ", "\"", {:up_to, ["\" not recognized", "\\\" not recognized"]}},
    # more of SQLite
    {"no such column: ", "\"", {:unless_name, ["\" - should this be", "\\\" - should this be"]}},
    {"no such column: ", nil, :unless_named},
    {"bad JSON path: ", "'", {:last, "'"}},
    # more of MySQL
    {"XPATH syntax error: ", "'", {:last, "'"}},
    {" can't be set to the value of ", "'", {:last, "'"}},
    {"Unknown column ", "'", {:unless_name, ["' in '"]}},
    {"Unknown database ", "'", {:unless_last_name, "'"}},
    # more of MongoDB
    {"Failed to parse ", {" ", "'", @type_name}, {:up_to, ["' in $convert"]}},
    {"Error parsing date string ", "'", {:up_to, ["'; "]}},
    {"unrecognized time zone identifier: ", "\"", {:last, "\""}},
    {" with non-numeric argument: {", nil, {:last, "}"}},
    {" of non-numeric type. {", nil, {:up_to, ["} has the field "]}},
    {"Cannot create field ", {" in element {", nil, @type_name}, {:last, "}"}},
    {"unknown operator: ", nil, :unless_named},
    {"Unknown expression ", nil, :unless_named},
    {"no such command: ", "'", {:last, "'"}},
    # Redis, and its client for Python
    {"unknown command ", "'", {:up_to, ["', with args beginning"]}},
    {"unknown command ", "`", {:up_to, ["`, with args beginning"]}},
    {"with args beginning with: ", "'", {:last, "'"}},
    {"with args beginning with: ", "`", {:last, "`"}},
    {"unknown subcommand ", "'", {:up_to, ["'. Try "]}},
    {" for CONFIG SET - ", "'", {:last, "'"}},
    {"Error in ACL SETUSER modifier ", "'", {:up_to, ["': "]}},
    {"user_script:", {" near ", "'", @type_name}, {:last, "'"}},
    {"Command # ", {" (", nil, @type_name}, {:up_to, [") of pipeline caused error"]}},
    # Prisma: the object of the call, with the values in it, up to the blank line
    {"` invocation", {"{\n", nil, @code}, {:first, "\n\n"}},
    {"` invocation", {"{\\n", nil, @code}, {:first, "\\n\\n"}},
    # Beyond the contract: Postgrex
    {"\n    query: ", nil, {:first, "\n\n"}},
    {"detail: \"", nil, :inspected},
    {"}, connection_id: ", {", query: ", "\"", 60}, :inspected},
    # what Postgres says in `DETAIL`, which Postgrex writes with no label: about a JSON, and a row with no partition
    {"Token ", "\"", {:up_to, ["\" is invalid", "\\\" is invalid"]}},
    {"Expected JSON value, but found ", "\"", {:last, "\""}},
    {"Expected end of input, but found ", "\"", {:last, "\""}},
    {"Expected string, but found ", "\"", {:last, "\""}},
    {"\":\", but found ", "\"", {:last, "\""}},
    {"\"}\", but found ", "\"", {:last, "\""}},
    {"\"]\", but found ", "\"", {:last, "\""}},
    {"Partition key of the failing row contains (", {") = (", nil, @columns}, :row},
    {"Postgrex expected ", {", got ", nil, @near}, {:first, ". Please make sure"}},
    # Ecto: "value `1` for `User.email` in `insert` does not match type :string"
    {"value `", nil, {:within, ["` for `", "` in `", "` cannot be "]}},
    {"cannot cast ", "\"", {:up_to, ["\" to ", "\\\" to "]}},
    # the query, the struct, the parameters: they go until the stacktrace
    {" in query:\n", nil, {:first, "\n    ("}},
    {"\n\nApplied changes\n", nil, {:first, "\n    ("}},
    {"\n\nParams\n", nil, {:first, "\n    ("}},
    {" a stale struct:\n", nil, {:first, "\n    ("}},
    # the same in an error written with `inspect`, up to the end of its message
    {" in query:\\n", nil, :inspected},
    {"\\n\\nApplied changes\\n", nil, :inspected},
    {"\\n\\nParams\\n", nil, :inspected},
    {" a stale struct:\\n", nil, :inspected},
    {"CastError{type: ", {", value: ", nil, @near}, {:first, ", message: \""}},
    {"CastError{message: ", {", value: ", nil, @near}, {:last, "}"}}
  ]

  # What each sentence is found by. One with a quote is only one with it: `the value of` is in any text.
  @found_by Enum.map(@sentences, fn
              {start, quote, _end} when is_binary(quote) -> [start <> quote, start <> "\\"]
              {start, _opening, _end} -> [start]
            end)
  @starts Enum.concat(@found_by)

  # The sentences to look for when each start is in the text. The search for all of them at once doesn't say the ones
  # inside or over the end of the one it found (`near "` in ` at or near "`), and so they go together.
  @sentences_of Map.new(@starts, fn found ->
                  tails =
                    for at <- 0..(byte_size(found) - 1),
                        do: binary_part(found, at, byte_size(found) - at)

                  together? = fn start ->
                    String.contains?(found, start) or
                      Enum.any?(tails, &String.starts_with?(start, &1))
                  end

                  {found,
                   for(
                     {starts, i} <- Enum.with_index(@found_by),
                     Enum.any?(starts, together?),
                     do: i
                   )}
                end)
  # MongoDB's expressions start with a `$`, and `Unknown expression` alone may be anyone's
  @expression Enum.find_index(@sentences, &match?({"Unknown expression ", _, _}, &1))
  @by_place @sentences |> Enum.with_index() |> Map.new(fn {sentence, i} -> {i, sentence} end)

  @doc "The marks that are looked for together (`FitaSh.Redact.Search`)."
  def marks do
    [@breaks, @columns_start] ++
      for {_start, _opening, {_kind, [_ | _] = marks}} <- @sentences, do: marks
  end

  @doc "Where the sentences start (`FitaSh.Redact.Search`)."
  def starts, do: @starts

  @doc "The text with each value replaced by `[redacted]`."
  @spec hide(String.t()) :: String.t()
  def hide(text) do
    text
    |> Search.matches(:row)
    |> Enum.map(fn {at, size} -> binary_part(text, at, size) end)
    |> Enum.uniq()
    |> Enum.flat_map(&Map.fetch!(@sentences_of, &1))
    |> Enum.uniq()
    |> Enum.reject(&(&1 == @expression and not String.contains?(text, "$")))
    |> Enum.sort()
    |> Enum.reduce(text, &hide(Map.fetch!(@by_place, &1), &2))
  end

  defp hide({start, opening, ending}, text) do
    case :binary.matches(text, start) do
      [] -> text
      found -> Search.hide(text, spans(found, text, 0, {opening, ending, limit(ending, text)}, []))
    end
  end

  # Where the last of the marks is: from there on, no value of this sentence ends. Without this, a text with the same
  # beginning thousands of times would be read to the end each time.
  defp limit({kind, marks}, text) when kind in [:key, :up_to, :unless_name, :unless_word] do
    case Search.all(text, 0, marks, byte_size(text)) do
      [] -> -1
      found -> found |> List.last() |> elem(0)
    end
  end

  defp limit(_ending, _text), do: nil

  defp spans([], _text, _past, _sentence, spans), do: Enum.reverse(spans)

  defp spans([{at, size} | rest], text, past, {opening, ending, limit} = sentence, spans) do
    with true <- at >= past,
         from when is_integer(from) <- opened(opening, text, at + size),
         to when is_integer(to) and to > from <- ending(ending, text, from, limit) do
      spans(rest, text, to, sentence, [{from, to} | spans])
    else
      _not_a_value -> spans(rest, text, past, sentence, spans)
    end
  end

  # ----- where the value starts -----

  defp opened(nil, _text, at), do: at

  defp opened({mark, quote, within}, text, at) do
    with {found, size} <- Search.find(text, at, mark, within),
         do: opened(quote, text, found + size)
  end

  defp opened(quote, text, at) do
    case Search.byte(text, at) do
      ?\\ -> opened(quote, text, at + 1)
      c when <<c>> == quote -> at + 1
      _other -> nil
    end
  end

  # ----- where it ends -----

  defp ending({:key, marks}, text, from, limit) do
    if columns?(text, from - 3),
      do: up_to(text, from, marks, limit) || last_of_line(text, from, ")")
  end

  defp ending({:up_to, marks}, text, from, limit), do: up_to(text, from, marks, limit)

  defp ending({:unless_name, marks}, text, from, limit),
    do: text |> up_to(from, marks, limit) |> not_kept(text, from, &name?/1)

  defp ending({:unless_word, marks}, text, from, limit),
    do: text |> up_to(from, marks, limit) |> not_kept(text, from, &word?/1)

  defp ending({:unless_last_name, mark}, text, from, _),
    do: text |> last_of_line(from, mark) |> not_kept(text, from, &name?/1)

  # the rest of the line, unless what is there, with no quotes around it, is a name and nothing else
  defp ending(:unless_named, text, from, _) do
    if from < byte_size(text) and
         not named?(binary_part(text, from, byte_size(text) - from)),
       do: first(text, from, @breaks)
  end

  defp ending(:near, text, from, _),
    do: text |> near_end(from + 1) |> not_kept(text, from, &word?/1)

  defp ending({:last, mark}, text, from, _), do: last_of_line(text, from, mark)
  defp ending({:first, mark}, text, from, _), do: first(text, from, mark)
  defp ending(:row, text, from, _), do: row_end(text, from)
  defp ending(:rest, text, _from, _), do: byte_size(text)
  defp ending(:line, text, from, _), do: first(text, from, @breaks)

  # the last one of the text, or its end
  defp ending(:parenthesis, text, from, _) do
    case Search.all(text, from, ")", byte_size(text) - from) do
      [] -> byte_size(text)
      found -> found |> List.last() |> elem(0)
    end
  end

  defp ending(:inspected, text, from, _), do: quote_end(text, from)

  # the end of the sentence may be in the value: it is the last one of the line
  defp ending(:entry, text, from, _) do
    case last_of_line(text, from, "' for key") do
      at when at < byte_size(text) -> at
      _none -> first(text, from, "' for key")
    end
  end

  defp ending({:within, marks}, text, from, _) do
    with {at, _size} <- Search.find(text, from, marks, @near), do: at
  end

  defp first(text, from, marks) do
    case Search.find(text, from, marks) do
      {at, _size} -> at
      nil -> byte_size(text)
    end
  end

  defp up_to(text, from, marks, limit) when from <= limit, do: first(text, from, marks)
  defp up_to(_text, _from, _marks, _limit), do: nil

  defp not_kept(nil, _text, _from, _kept?), do: nil

  defp not_kept(to, text, from, kept?) do
    if to > from and to - from <= @short and kept?.(binary_part(text, from, to - from)),
      do: nil,
      else: to
  end

  # the last one of the line, for the value can have others; without it, the value has a line break
  defp last_of_line(text, from, mark) do
    line = first(text, from, @breaks)

    case line > from and Search.all(text, from, mark, line - from) do
      [_ | _] = found -> found |> List.last() |> elem(0)
      _none -> byte_size(text)
    end
  end

  # `(email` before `)=(`, on the same line and with a space before it: a formula, `f(x)=(a+b)`, has none
  defp columns?(text, to) do
    from = max(0, to - @columns)

    case Search.all(text, from, @columns_start, to - from) do
      [] -> false
      found -> match?({_at, 2}, List.last(found))
    end
  end

  # the parenthesis that ends the text, the line or what is between quotes
  defp row_end(text, from) do
    case Search.find(text, from, ")") do
      {at, _size} -> if closes?(text, at + 1), do: at, else: row_end(text, at + 1)
      nil -> byte_size(text)
    end
  end

  defp closes?(text, at) do
    at = if Search.byte(text, at) == ?., do: at + 1, else: at
    c = Search.byte(text, at)
    c == nil or c in ~c"\n\"'\\]"
  end

  # the quote that closes a piece of the query: the value can have quotes of its own
  defp near_end(text, from) do
    case Search.find(text, from, "\"") do
      {at, _size} ->
        c = Search.byte(text, at + 1)

        if c == nil or c in ~c"\\),.:;']}" or
             Search.space(binary_part(text, at + 1, byte_size(text) - at - 1)) > 0,
           do: at,
           else: near_end(text, at + 1)

      nil ->
        byte_size(text)
    end
  end

  # the end of a text written with `inspect`
  defp quote_end(text, at) do
    case Search.byte(text, at) do
      ?\\ -> quote_end(text, at + 2)
      c when c in [?", nil] -> min(at, byte_size(text))
      _other -> quote_end(text, at + 1)
    end
  end

  # ----- what is not a value -----

  # a word of SQL, or only signs, near a syntax error
  defp word?(value), do: letters?(value) or signs?(value)

  defp letters?(<<c, rest::binary>>) when c in ?a..?z or c in ?A..?Z or c == ?_,
    do: letters?(rest)

  defp letters?(rest), do: rest == ""

  defp signs?(<<c, _rest::binary>>)
       when c in ?a..?z or c in ?A..?Z or c in ?0..?9 or c in ~c"_'\"",
       do: false

  defp signs?(<<_c, rest::binary>>), do: signs?(rest)
  defp signs?(<<>>), do: true

  # the name of a column
  defp name?(value), do: Statements.name?(value, 0, byte_size(value))

  defp named?(<<c, _rest::binary>>) when c in ~c"\"'\\", do: true
  defp named?(line), do: only_name?(line)

  # up to the end of the line, or to a sign that closes it
  defp only_name?(<<c, rest::binary>>)
       when c in ?a..?z or c in ?A..?Z or c in ?0..?9 or c in ~c"_.$ -",
       do: only_name?(rest)

  defp only_name?(<<"\n", _rest::binary>>), do: true
  defp only_name?(<<"\\n", _rest::binary>>), do: true

  defp only_name?(<<c, rest::binary>>) when c in ~c"\"'\\)]},;:", do: not value?(rest)
  defp only_name?(<<"…", rest::binary>>), do: not value?(rest)
  defp only_name?(rest), do: rest == ""

  defp value?(<<c, _rest::binary>>),
    do: c in ?a..?z or c in ?A..?Z or c in ?0..?9 or c == ?_ or c >= 0x80

  defp value?(<<>>), do: false
end
