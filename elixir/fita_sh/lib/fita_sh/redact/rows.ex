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

  # what comes after a value Ash writes in lines of its own: another error, or the stacktrace
  @value_ends ["\n\n", "\n  ("]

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
    {"[parameters: ", nil, {:last_written, "]"}},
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
    {" (Connection: ", {", SQL: ", nil, @type_name}, {:last_of_text, ")"}},
    {" (SQL: ", nil, {:last_of_text, ")"}},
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
    # a number that does not fit, with the expression around it, in MySQL
    {" value is out of range in ", "'", {:last, "'"}},
    # what Postgres says of a JSON, in `DETAIL`, which Postgrex writes with no label
    {"Token ", "\"", {:up_to, ["\" is invalid", "\\\" is invalid"]}},
    {"Expected JSON value, but found ", "\"", {:last, "\""}},
    {"Expected end of input, but found ", "\"", {:last, "\""}},
    {"Expected string, but found ", "\"", {:last, "\""}},
    {"\":\", but found ", "\"", {:last, "\""}},
    {"\"}\", but found ", "\"", {:last, "\""}},
    {"\"]\", but found ", "\"", {:last, "\""}},
    {"JSON data, line ", {": ", nil, @type_name}, :line},
    # asyncpg, which cuts the value: `$1: 'ana' ('str' object cannot be interpreted as an integer)`
    {"invalid input for query argument $", {": ", nil, @type_name}, :reason},
    # pgx, which writes any value of Go there
    {"unable to encode ", nil, :format},
    {"invalid UUID ", "'", {:last, "'"}},
    {"invalid UUID ", "\"", {:last, "\""}},
    # a piece of the statement, in a database that says nothing after it
    {"near ", "\"", :near_quoted},
    # MongoDB, the query it could not run
    {"error processing query: ", {"Tree: ", nil, @code},
     {:first, ["\nSort: ", "\\nSort: ", " planner returned error"]}},
    # Hibernate's parameters, and what it read
    {"binding parameter ", {"- [", nil, @type_name}, {:last_of_text, "]"}},
    {"extracted value ", {"-> [", nil, @type_name}, {:last_of_text, "]"}},
    {"extracted value ", {"- [", nil, @type_name}, {:last_of_text, "]"}},
    # EF Core's
    {"[Parameters=[", nil, {:command, ["], CommandType='"]}},
    # TypeORM's and Drizzle's, when the query is in a text of its own
    {"-- PARAMETERS: [", nil, {:last, "]"}},
    {"-- params: [", nil, {:last, "]"}},
    # knex's
    {"bindings: [", nil, :knex},
    {"bindings\":[", nil, :knex},
    {"bindings\\\":[", nil, :knex},
    # Prisma: the object of the call, with the values in it, up to the blank line
    {"` invocation", {"{\n", nil, @code}, {:first, "\n\n"}},
    {"` invocation", {"{\\n", nil, @code}, {:first, "\\n\\n"}},
    # Beyond the contract: Postgrex
    {"\n    query: ", nil, {:first, "\n\n"}},
    {"detail: \"", nil, :inspected},
    {"}, connection_id: ", {", query: ", "\"", 60}, :inspected},
    # what Postgres says in `DETAIL` of a row with no partition, which Postgrex writes with no label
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
    {"CastError{message: ", {", value: ", nil, @near}, {:last, "}"}},
    # the statement of the drivers that keep it in the error
    {"%Exqlite.Error{", {", statement: ", "\"", @code}, :inspected},
    {"%MyXQL.Error{", {", statement: ", "\"", @code}, :inspected},
    # Ash, in the list of its errors, and alone
    {"* record with ", nil, {:within, [" not found"]}},
    {"NotFound) record with ", nil, {:within, [" not found"]}},
    {"Invalid value provided for ", {"\n\nValue: ", nil, @type_name}, {:first, @value_ends}},
    {"Invalid value provided for ", {".\n\n", nil, @type_name}, :value_alone},
    {"Invalid filter value `", nil, {:first, ["` supplied in `", "`: ", "`."]}},
    {"` supplied in `", nil, {:first, ["`\n", "`: "]}},
    {"Invalid value provided as a keyset", {": ", nil, @type_name}, :line},
    {"Failed to load Ash.", {" value ", nil, @type_name}, :line},
    {"Failed to dump Ash.", {" value ", nil, @type_name}, :line},
    {"invalid primary key ", nil, {:within, [" provided"]}},
    {" stale record of ", {" with filter: ", nil, @type_name}, :line},
    # and written with `inspect`
    {"NotFound{primary_key: ", nil, {:first, ", resource: "}},
    {"InvalidAttribute{field: ", {", value: ", nil, @near}, {:first, ", has_value?: "}},
    {"InvalidArgument{field: ", {", value: ", nil, @near}, {:first, ", splode: "}},
    {"InvalidFilterValue{message: ", {", value: ", nil, @near}, {:first, ", splode: "}}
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

  @doc "What the sentences start with, without the quote that opens the value (`FitaSh.Redact.Search`)."
  def sentences,
    do: Enum.uniq(["failingDocumentId", "consideredValue" | Enum.map(@sentences, &elem(&1, 0))])

  @doc "Where the line of `at` starts, or `from`, when it starts before it."
  @spec line_start(String.t(), non_neg_integer(), non_neg_integer()) :: non_neg_integer()
  def line_start(text, from, at) do
    case last_in(text, from, "\n", at) do
      nil -> from
      break -> break + 1
    end
  end

  @doc "The text without the values of the sentences that start before the last `rest` bytes."
  @spec hide(String.t(), non_neg_integer()) :: String.t()
  def hide(text, rest) do
    text
    |> Search.matches(:row)
    |> Enum.map(fn {at, size} -> binary_part(text, at, size) end)
    |> Enum.uniq()
    |> Enum.flat_map(&Map.fetch!(@sentences_of, &1))
    |> Enum.uniq()
    |> Enum.reject(&(&1 == @expression and not String.contains?(text, "$")))
    |> Enum.sort()
    |> Enum.reduce(text, &hide(Map.fetch!(@by_place, &1), &2, rest))
  end

  defp hide({start, opening, ending}, text, rest) do
    limit = byte_size(text) - rest

    case text |> :binary.matches(start) |> Enum.take_while(&(elem(&1, 0) < limit)) do
      [] -> text
      found -> Search.hide(text, spans(found, text, 0, {opening, ending, limit(ending, text)}, []))
    end
  end

  # Where the last of the marks is: from there on, no value of this sentence ends. Without this, a text with the same
  # beginning thousands of times would be read to the end each time.
  defp limit({kind, marks}, text)
       when kind in [:key, :up_to, :unless_name, :unless_word, :command] do
    case Search.all(text, 0, marks, byte_size(text)) do
      [] -> -1
      found -> found |> List.last() |> elem(0)
    end
  end

  # where each `'` is, and what closes a piece of the statement
  defp limit(:near_quoted, text) do
    {places(text, "'"), for(at <- places(text, "\""), near_end?(text, at), do: at)}
  end

  # where each format is, and each line ends
  defp limit(:format, text),
    do: {places(text, [" into binary format for ", " into text format for "]), places(text, "\n")}

  # what only knex writes next, and the bracket right before it
  defp limit(:knex, text) do
    text
    |> places("__knexQueryUid")
    |> Enum.map_reduce({places(text, "]"), nil}, fn uid, {brackets, last} ->
      {before, rest} = Enum.split_while(brackets, &(&1 < uid))
      last = List.last(before) || last
      {{uid, last}, {rest, last}}
    end)
    |> elem(0)
  end

  defp limit(_ending, _text), do: nil

  defp places(text, mark), do: for({at, _size} <- :binary.matches(text, mark), do: at)

  # what is behind is not looked at again
  defp ahead({quotes, ends}, from), do: {ahead_of(quotes, from), ahead_of(ends, from)}
  defp ahead([_ | _] = uids, from), do: Enum.drop_while(uids, &(elem(&1, 0) < from))
  defp ahead(limit, _from), do: limit
  defp ahead_of(places, from), do: Enum.drop_while(places, &(&1 < from))

  defp spans([], _text, _past, _sentence, spans), do: Enum.reverse(spans)

  defp spans([{at, size} | rest], text, past, {opening, ending, limit}, spans) do
    limit = ahead(limit, at)
    sentence = {opening, ending, limit}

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
         not named?(from(text, from)),
       do: first(text, from, @breaks)
  end

  defp ending(:near, text, from, _),
    do: text |> near_end(from + 1) |> not_kept(text, from, &word?/1)

  defp ending({:last, mark}, text, from, _), do: last_of_line(text, from, mark)
  defp ending({:first, mark}, text, from, _), do: first(text, from, mark)
  defp ending(:row, text, from, _), do: row_end(text, from)
  defp ending(:rest, text, _from, _), do: byte_size(text)
  defp ending(:line, text, from, _), do: first(text, from, @breaks)

  # only a real line break ends the line, where the value is written with its own as `\n`
  defp ending({:last_written, mark}, text, from, _),
    do: last_in(text, from, mark, first(text, from, "\n")) || byte_size(text)

  # the last ` (` says what is wrong with the value, and may repeat it
  defp ending(:reason, text, from, _) do
    line = first(text, from, "\n")

    last_in(text, from, " does not appear to be an IPv4 or IPv6 ", line) ||
      last_in(text, from, " (", line) || byte_size(text)
  end

  # what comes next may not be a value: the stacktrace, another error, or the label of a value already hidden
  defp ending(:value_alone, text, from, _) do
    if not starts_with?(text, from, ["  (", "* ", "Value: "]), do: first(text, from, @value_ends)
  end

  defp ending(:near_quoted, text, from, {quotes, ends}) do
    to = ends |> ahead_of(from) |> List.first(byte_size(text))
    if quotes |> ahead_of(from) |> List.first(to) < to, do: to
  end

  # the last format of the line: the value may have one
  defp ending(:format, text, from, {formats, breaks}) do
    line = breaks |> ahead_of(from) |> List.first(byte_size(text))
    formats |> ahead_of(from) |> Enum.take_while(&(&1 < line)) |> List.last()
  end

  defp ending(:knex, _text, from, uids) do
    case Enum.find(uids, fn {uid, _bracket} -> uid >= from end) do
      {_uid, bracket} -> bracket
      nil -> nil
    end
  end

  # The last mark of the line, because a value may have one, or the first one further on. With none the text was cut,
  # and it goes to the end, unless EF Core hid the values itself: `@p='?'`.
  defp ending({:command, [mark] = marks}, text, from, limit) do
    case up_to(text, from, marks, limit) do
      nil -> if not hidden_values?(from(text, from), 0), do: byte_size(text)
      next -> last_in(text, from, mark, first(text, from, "\n")) || next
    end
  end

  # or the end of the text
  defp ending({:last_of_text, mark}, text, from, _) do
    case Search.all(text, from, mark, byte_size(text) - from) do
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

  defp starts_with?(text, from, marks) do
    size = min(10, byte_size(text) - from)
    text |> binary_part(from, size) |> String.starts_with?(marks)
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
    last_in(text, from, mark, first(text, from, @breaks)) || byte_size(text)
  end

  defp last_in(text, from, mark, to) do
    case to > from and Search.all(text, from, mark, to - from) do
      [_ | _] = found -> found |> List.last() |> elem(0)
      _none -> nil
    end
  end

  # `@p0='?' (DbType = Int32), @p1='?']`
  defp hidden_values?(text, n) do
    text = String.replace_prefix(text, "@", "")
    size = word_size(text, 0)

    if n < 300 and size in 1..100 do
      case from(text, size) do
        "='?'" <> rest -> rest |> past_types() |> String.replace_prefix(", ", "") |> hidden_end?(n)
        _other -> false
      end
    else
      false
    end
  end

  defp hidden_end?("]" <> _rest, _n), do: true
  defp hidden_end?(rest, n), do: hidden_values?(rest, n + 1)

  defp past_types(" (" <> rest = text) do
    case Search.find(rest, 0, ["(", ")"], 101) do
      {at, 1} -> if :binary.at(rest, at) == ?), do: past_types(from(rest, at + 1)), else: text
      nil -> text
    end
  end

  defp past_types(text), do: text

  defp word_size(<<c, rest::binary>>, n)
       when c in ?a..?z or c in ?A..?Z or c in ?0..?9 or c == ?_,
       do: word_size(rest, n + 1)

  defp word_size(_rest, n), do: n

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
      {at, _size} -> if near_end?(text, at), do: at, else: near_end(text, at + 1)
      nil -> byte_size(text)
    end
  end

  defp near_end?(text, at) do
    c = Search.byte(text, at + 1)

    c == nil or c in ~c"\\),.:;']}\n\r" or
      Search.inline_space(binary_part(text, at + 1, byte_size(text) - at - 1)) > 0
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

  defp value?(text), do: word_size(text, 0) > 0 or Search.wide?(text)

  defp from(text, at) when at < byte_size(text), do: binary_part(text, at, byte_size(text) - at)
  defp from(_text, _at), do: ""
end
