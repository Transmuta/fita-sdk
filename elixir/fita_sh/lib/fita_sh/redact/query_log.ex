defmodule FitaSh.Redact.QueryLog do
  @moduledoc """
  The queries an ORM logs, without the values in them (`query_logs_about`, in `contract/driver_text.json`): the query
  stays, and its parameters, written after it, go, with the values the app wrote by hand.

  What says that a text is one of them is its shape: what the ORM writes before the query (`FitaSh.Redact.QueryLead`),
  or a whole statement at the beginning of the text or of a line. `User Load balancer (2ms)` and `args=(1, 2)` are the
  app's own words.
  """

  import FitaSh.Redact.StatementShape, only: [is_digit: 1, is_letter: 1]

  alias FitaSh.Redact.{Colors, Objects, Order, QueryLead, Search, Statements, StatementShape}

  # the loggers that only write queries, or where the queries go, by how their name starts
  @loggers ~w(django.db.backends sqlalchemy.engine org.hibernate.sql org.hibernate.sql_slow org.hibernate.type
              org.hibernate.orm.jdbc microsoft.entityframeworkcore.database.command activerecord ecto gorm prisma typeorm
              sequelize knex drizzle doctrine)

  # The last one of the contract is the row, in what Sequelize gives its logger. Beyond it, Ecto's telemetry has the
  # parameters twice.
  @binds ~w(params parameters binds bind bindings args values replacements instance cast_params)
  @fields ~w(sql query statement raw)

  # any of the words a query starts with, for a log that is known to be of one
  @verbs ~w(select insert replace merge update delete with call do create alter drop set show explain pragma truncate
            values exec execute begin)

  # `selct 'ana'`: a database repeats it, and the ORM logs it, only where something else says that it is a query
  @misspelt ~w(select insert update delete)
  # one letter away from them too, and words of an app: `invert 5 images`, `updated 5 users`
  @words ~w(elect invert inset) ++ for(word <- @misspelt, c <- ~w(s d r), do: word <> c)

  @args "; args="
  @alias "; alias="
  # a library's error, whose statement ends where it says
  @repeated ["[SQL: ", "### SQL: ", "Failed query: "]
  @engine [
    "[generated in",
    "[cached since",
    "[insertmanyvalues",
    "[no key",
    "[caching disabled",
    "[raw sql",
    "[dialect "
  ]
  @no_cache " does not support caching"
  @engine_ends ["]", "\n"]

  # what one of these texts has: a word of a statement, or of what an ORM writes around one
  @clues ~w(select insert update delete replace merge cast( execut args= query hibernate) ++
           ["syntax error"]
  # the ones with a space after them
  @spaced ~w(with call do create alter)
  # what is hidden, without the bracket that closes it
  @hidden "[redacted"
  @groups ["] [", "] (", "] {", "[rows:"]
  # what an ORM's parameters start with, in a log of their own
  @words_of_row ~w(None True False nil null true false)
  @initials (@clues ++ @spaced)
            |> Enum.map(&binary_part(&1, 0, min(3, byte_size(&1))))
            |> Enum.uniq()

  defguardp opens(c) when c in ~c"[({"

  @doc "The marks that are looked for together (`FitaSh.Redact.Search`)."
  def marks, do: [@engine, @engine_ends]

  @doc "What says there may be a query in the text (`FitaSh.Redact.Search`)."
  def clues, do: ["ms)", ") " | @groups] ++ Enum.flat_map(@initials, &Search.casings/1)

  # ----- the logger and the fields -----

  @doc "Is this the name of the logger of an ORM's queries?"
  @spec logger?(term()) :: boolean()
  def logger?(name) when is_binary(name) and byte_size(name) <= 300 do
    name = String.downcase(name, :ascii)
    # a module's name is written with the prefix of every Elixir one, or without it
    name = String.replace_prefix(name, "elixir.", "")
    name in @loggers or String.starts_with?(name, for(l <- @loggers, s <- [".", ":"], do: l <> s))
  end

  def logger?(name) when is_atom(name) and name != nil, do: name |> Atom.to_string() |> logger?()
  def logger?(_name), do: false

  @doc "Is the field the one with a query's parameters?"
  @spec bind?(String.t()) :: boolean()
  def bind?(name), do: one_of?(name, @binds)

  @doc "Is the field the one with the query?"
  @spec field?(String.t()) :: boolean()
  def field?(name), do: one_of?(name, @fields)

  defp one_of?(name, names),
    do: byte_size(name) in 3..12 and String.downcase(name, :ascii) in names

  @doc """
  Does the map have a query, with its parameters beside it? The one Sequelize gives its logger has them alone, and is
  known by its two flags.
  """
  @spec query?([{String.t(), term()}]) :: boolean()
  def query?(pairs) do
    gorm? = gorm?(pairs)

    Enum.any?(pairs, fn {name, value} ->
      is_binary(value) and field?(name) and starts?(value, gorm?)
    end) or
      Enum.count(pairs, fn {name, value} -> name in ["plain", "raw"] and is_boolean(value) end) > 1
  end

  defp starts?(text, gorm?) do
    text = FitaSh.Text.valid(text)
    {at, _seen} = past_comments(text, 0, %{})

    text |> StatementShape.starts?(at, byte_size(text), %{}) |> elem(0) or
      (gorm? and misspelt?(text, at))
  end

  @doc "Is it what GORM gives a structured logger, with `duration`, `rows` and `sql`?"
  @spec gorm?([{String.t(), term()}]) :: boolean()
  def gorm?(pairs) do
    names = for {name, value} <- pairs, name != "sql" or is_binary(value), do: name
    Enum.all?(~w(sql rows duration), &(&1 in names))
  end

  @doc """
  Is the message of an item a query that waits for its parameters? Laravel's `select … where "email" = ?`, which has
  them in the fields beside it (`listed?/2`).
  """
  @spec waits?(term()) :: boolean()
  def waits?(message) when is_binary(message),
    do: Statements.placeholder(message, 0) < byte_size(message) and starts?(message, false)

  def waits?(_message), do: false

  @doc "Is the field one with the parameters of the query in the message: numbered, or a list of them?"
  @spec listed?(String.t(), term()) :: boolean()
  def listed?(name, value), do: numbered?(name) or (context?(name) and list?(value))

  defp context?(name), do: byte_size(name) == 7 and String.downcase(name, :ascii) == "context"
  defp list?(value) when is_struct(value), do: false

  defp list?(value) when is_map(value),
    do: Enum.all?(value, fn {k, _v} -> is_integer(k) or (is_binary(k) and numbered?(k)) end)

  defp list?(value), do: is_list(value) and not Keyword.keyword?(value)

  defp numbered?(name),
    do: byte_size(name) in 1..9 and for(<<c <- name>>, not is_digit(c), do: c) == []

  @doc "A piece of a query alone (`where`, in what Sequelize gives its logger), without its values."
  @spec hide_piece(String.t()) :: String.t()
  def hide_piece(text) do
    text = FitaSh.Text.valid(text)
    {how, _seen} = Statements.quoting(text, 0, byte_size(text), %{mysql: false}, %{})
    {_at, spans} = Statements.read(text, 0, byte_size(text), how, [])
    Search.hide(text, Enum.reverse(spans))
  end

  # ----- the log -----

  @doc """
  The log of a query without its values, up to the first query with a sentence before it (`FitaSh.Redact.Order`).
  `known.query` is when the logger's name says it is one, and `known.gorm`, when it is GORM's.
  """
  @spec hide({String.t(), Order.t()}, FitaSh.Redact.DriverText.known()) ::
          {String.t(), Order.t()}
  def hide({text, order}, known) do
    query? = Map.get(known, :query, false)

    if query? or maybe?(text, 0) do
      log = new(Colors.strip(text), known, query?, Order.again(order))
      {query?, log} = read(log)
      {if(query?, do: Search.hide(log.text, log.spans), else: text), log.order}
    else
      {text, order}
    end
  end

  @doc "The same, of only the logs that what comes before the query, or the parameters, says are one."
  @spec hide_leads(String.t(), FitaSh.Redact.DriverText.known()) :: String.t()
  def hide_leads(text, known) do
    if known.query or maybe?(text, 0) do
      {found?, log} = text |> Colors.strip() |> new(known, known.query, nil) |> leads(0, false)
      if found?, do: Search.hide(log.text, log.spans), else: text
    else
      text
    end
  end

  @doc """
  The values of every whole statement of the text, and not only of the first one: errors come one inside another, and a
  log may have many. Each ends where the driver says something, at the start of a log, or at the quote it is between.
  `joined?` says that the text has something of a database's already: only then does a ` - ` or a `; ` start another one,
  as in an app's own `job 7 - insert …` it does not.
  """
  @spec hide_each(String.t(), FitaSh.Redact.DriverText.known(), boolean()) :: String.t()
  def hide_each(text, known, joined?) do
    if maybe?(text, 0),
      do: Search.hide(text, text |> new(known, false, nil) |> each(joined?, 0, -1)),
      else: text
  end

  defp each(log, joined?, from, table) do
    {at, table} = whole(log.text, from, joined?, table)

    if at < log.size do
      {to, log} = one(log, at, at, quote_end(log.text, at))
      each(log, joined?, max(to, at + 1), table)
    else
      log.spans
    end
  end

  # the statement that starts at `start`, from `at` on
  defp one(log, start, at, quote) do
    {lead, log} = next_lead(log, at)
    {caller, log} = seek(log, :caller, at)
    {said, log} = said(log, at)
    to = quote |> min(index(lead, log)) |> min(caller) |> min(said)

    if to < at do
      {to, log}
    else
      {how, shape} = Statements.quoting(log.text, start, to, log.how, log.shape)
      {past, spans} = Statements.read(log.text, at, to, how, log.spans)
      log = %{log | spans: spans, shape: shape}
      if past > to, do: one(log, start, past, quote), else: {to, log}
    end
  end

  # what closes the quote right before it, with its backslashes, or the end of the text
  defp quote_end(text, at) do
    with c when c in ~c"\"'`" <- Search.byte(text, at - 1),
         mark = binary_part(text, slashes(text, at - 1), at - slashes(text, at - 1)),
         past when past != nil <- Objects.closing(text, at, mark) do
      past - byte_size(mark)
    else
      _none -> byte_size(text)
    end
  end

  defp slashes(text, at),
    do: if(Search.byte(text, at - 1) == ?\\, do: slashes(text, at - 1), else: at)

  defp new(text, known, query?, order) do
    %{
      text: text,
      size: byte_size(text),
      query?: query?,
      first?: false,
      how: %{
        mysql: Map.get(known, :mysql, false),
        texts: Map.get(known, :gorm, false),
        log: true
      },
      spans: [],
      seen: %{},
      shape: %{},
      order: order
    }
  end

  @doc """
  The text of an ORM's logger without its values, when it is only a row, or an older SQLAlchemy's parameters:
  `('ana', 41)`.
  """
  @spec hide_row(String.t()) :: String.t()
  def hide_row(text) do
    hide_row(text, fn log, row ->
      whole_row?(log.text, row) and log |> next_lead(0) |> elem(0) |> index(log) > row
    end)
  end

  @doc """
  The text of an ORM's logger, already read, without what the bracket it opens with has: what may be a row, and may be
  the app's words before a whole statement (`[db] select …`). Not when an ORM's words are in it: `[1] Query: select …`.
  """
  @spec hide_opening(String.t()) :: String.t()
  def hide_opening(text),
    do: hide_row(text, fn log, _row -> log |> next_lead(0) |> elem(0) == nil end)

  defp hide_row(text, row?) do
    log = text |> Colors.strip() |> new(%{}, true, nil)
    row = row(log.text)

    if row != nil and row?.(log, row) do
      to = row_closer(log.text, row, log.size) || log.size
      Search.hide(log.text, [{row + 1, to}])
    else
      text
    end
  end

  defp maybe?(text, from) do
    case Search.find(text, from, :query_clue) do
      nil -> false
      {at, size} -> clue?(text, at, binary_part(text, at, size)) or maybe?(text, at + 1)
    end
  end

  defp clue?(_text, _at, group) when group in @groups, do: true
  defp clue?(text, at, "ms)"), do: digit?(Search.byte(text, at - 1))

  # Django's `(0.001) `
  defp clue?(text, at, ") ") do
    case at >= 4 and binary_part(text, at - 4, 4) do
      <<?., a, b, c>> -> is_digit(a) and is_digit(b) and is_digit(c)
      _other -> false
    end
  end

  defp clue?(text, at, _initial) do
    start =
      text |> binary_part(at, min(12, byte_size(text) - at)) |> String.downcase(:ascii)

    String.starts_with?(start, @clues) or
      Enum.any?(
        @spaced,
        &(String.starts_with?(start, &1) and Search.space(from(text, at + byte_size(&1))) > 0)
      )
  end

  # What comes first is what the text is: a lead further on may be in a value, which anybody writes.
  defp read(log) do
    {lead, log} = next_lead(log, 0)
    first = index(lead, log)
    {at, found?, log} = beginning(log, first)
    leads(log, at, found?)
  end

  # what is before any lead: what the logger's name says is a query, or a whole statement
  defp beginning(log, first) do
    {start, log} = if log.query?, do: after_comments(log, 0), else: {0, log}

    if log.query? and first > 0 and (verb?(log.text, start) or misspelt?(log.text, start)) do
      {at, log} = query(%{log | first?: true}, 0, :certain)
      {at, true, %{log | first?: false}}
    else
      {whole, _table} = whole(log.text, 0, false, -1)
      {after?, log} = if whole < first, do: after?(log, 0, whole), else: {true, log}

      if after? do
        {0, false, log}
      else
        {at, log} = query(%{log | first?: true}, whole, :alone)
        {at, true, %{log | first?: false}}
      end
    end
  end

  # does a sentence start before that query?
  defp after?(log, from, to) do
    {after?, order} = Order.after?(log.order, log.text, from, to)
    {after?, %{log | order: order}}
  end

  # up to a query with a sentence before it
  defp leads(log, from, found?) do
    with {lead, log} when lead != nil <- next_lead(log, from),
         {false, log} <- after?(log, from, index(lead, log)) do
      lead(log, lead)
    else
      {_none_or_after, log} -> {found?, log}
    end
  end

  defp lead(log, {:engine, _index, open}) do
    close = last_closer(log.text, open, first(log.text, open, "\n"))
    log |> cover(open + 1, close) |> leads(close, true)
  end

  defp lead(log, {kind, _index, at}) do
    {at, log} = query(log, at, kind)
    leads(log, at, true)
  end

  defp index(nil, log), do: log.size
  defp index({_kind, index, _to}, _log), do: index

  # Where the next log of a query starts, from `from` on, which only goes forward: at what the ORM writes before the
  # query, or before its parameters (SQLAlchemy's, `[generated in 0.00012s] ('ana', 41)`).
  defp next_lead(log, from) do
    {query, log} = next_of(log, :lead, from)
    {engine, log} = next_of(log, :engine, from)

    cond do
      engine == nil -> {query, log}
      query == nil or index(engine, log) < index(query, log) -> {engine, log}
      true -> {query, log}
    end
  end

  defp next_of(log, what, from) do
    case log.seen do
      %{^what => nil} ->
        {nil, log}

      %{^what => {_kind, index, _to} = lead} when index >= from ->
        {lead, log}

      _passed ->
        {lead, log} =
          if what == :lead, do: look_lead(log, from), else: {look_engine(log.text, from), log}

        {lead, %{log | seen: Map.put(log.seen, what, lead)}}
    end
  end

  # one with no query after it, where an app may write it, isn't one
  defp look_lead(log, from) do
    case QueryLead.next(log.text, from) do
      nil ->
        {nil, log}

      {kind, _index, to} = lead ->
        {one?, log} = if repeated?(log.text, to), do: {false, log}, else: query?(log, kind, to)
        if one?, do: {lead, log}, else: look_lead(log, to)
    end
  end

  defp look_engine(text, from) do
    with {at, size} <- Search.find(text, from, @engine) do
      case engine_opens(text, at + size, binary_part(text, at, size)) do
        nil -> look_engine(text, at + 1)
        open -> {:engine, at, open}
      end
    end
  end

  defp query?(log, kind, _at) when kind in [:certain, :gorm], do: {true, log}

  defp query?(log, kind, at) do
    {start, log} = after_comments(log, at)
    {statement?, shape} = StatementShape.starts?(log.text, start, log.size, log.shape)
    log = %{log | shape: shape}

    cond do
      statement? or misspelt?(log.text, start) -> {true, log}
      kind == :django -> django?(log, start)
      log.query? or kind in [:sequelize, :sqlite] -> {verb?(log.text, start), log}
      true -> {false, log}
    end
  end

  # what comes after it says so
  defp django?(log, start) do
    {alias, log} = seek(log, @alias, start)
    {args, log} = seek(log, @args, start)
    {alias < log.size or ((log.query? or args < log.size) and verb?(log.text, start)), log}
  end

  # the row, or an older SQLAlchemy's parameters, after what is already hidden
  defp row(text) do
    at = past_hidden(text, 0)
    at = if match?("Row " <> _rest, from(text, at)), do: at + 4, else: at
    c = Search.byte(text, at)
    if c != nil and opens(c) and not hidden?(text, at), do: at
  end

  defp past_hidden(text, at) do
    at = past_spaces(text, at)
    if hidden?(text, at), do: past_hidden(text, at + byte_size(@hidden) + 1), else: at
  end

  defp hidden?(text, at), do: String.starts_with?(from(text, at), @hidden <> "]")

  # the bracket of what is already hidden closes nothing
  defp row_closer(text, open, to) do
    at = last(text, open + 1, closer(text, open), to)
    size = byte_size(@hidden)

    if at != nil and at >= size and binary_part(text, at - size, size) == @hidden,
      do: row_closer(text, open, at - size),
      else: at
  end

  # only that, from the start to the end: `[app] (0.001) SELECT …` and `[2026-12-28] insert … ('ana')` are not
  defp whole_row?(text, open) do
    at = past_spaces(text, open + 1)
    last = before_spaces(text, byte_size(text)) - 1
    last > at and row_closer(text, open, byte_size(text)) == last and value_of_row?(from(text, at))
  end

  defp value_of_row?(<<c, _rest::binary>>) when is_digit(c) or c in ~c"\"'[({<-", do: true

  defp value_of_row?(text) do
    String.starts_with?(text, @words_of_row) or call?(text)
  end

  # `Decimal(`
  defp call?(<<?(, _rest::binary>>), do: true
  defp call?(<<c, rest::binary>>) when is_letter(c) or is_digit(c), do: call?(rest)
  defp call?(_rest), do: false

  # ----- the query, and what comes after it -----

  # The query that starts at `at`, up to where it was called from, and the parameters after it. What looks like any of
  # them inside a value isn't one. When nothing before the query says that it is one (`:alone`), what comes after it may
  # be what the driver says.
  defp query(log, at, kind), do: query(log, at, kind, at)

  defp query(log, at, kind, start) do
    {caller, log} = seek(log, :caller, at)
    {opens, log} = parameters(log, kind, at)
    {said, log} = if kind == :alone, do: said(log, at), else: {log.size, log}
    # what is before any lead ends at the next one
    {lead, log} = if log.first?, do: next_lead(log, at), else: {nil, log}
    to = caller |> min(opens) |> min(said) |> min(index(lead, log))
    how = if kind == :gorm, do: %{log.how | texts: true}, else: log.how
    {how, shape} = Statements.quoting(log.text, start, to, how, log.shape)
    {at, spans} = Statements.read(log.text, at, to, how, log.spans)
    log = %{log | spans: spans, shape: shape}

    cond do
      at > to -> query(log, at, kind, start)
      to == log.size or to != opens -> {to, log}
      kind == :sequelize -> {log.size, cover(log, opens + 2, log.size)}
      true -> arguments(log, opens + byte_size(@args))
    end
  end

  defp parameters(log, kind, at) when kind in [:sequelize, :django], do: seek(log, kind, at)
  defp parameters(log, _kind, _at), do: {log.size, log}

  defp said(log, at) do
    {dash, log} = seek(log, :dash, at)
    {said, log} = seek(log, :said, at)
    {min(dash, said), log}
  end

  # Django's `args=('ana', 41); alias=default`
  defp arguments(log, open) do
    line = first(log.text, open, "\n")
    alias = last(log.text, open, @alias, line)

    to =
      if alias != nil and alias?(log.text, alias + byte_size(@alias), line), do: alias, else: line

    {line, cover(log, open + 1, last_closer(log.text, open, to))}
  end

  # the database's name, which ends the line in the newer ones, and may be written in a value of the older ones
  defp alias?(text, from, line) do
    to = from + alias_size(from(text, from), 0)
    to > from and past_spaces(text, to) >= line
  end

  defp alias_size(<<c, _rest::binary>>, n) when c in ~c"'\"()[]{},;", do: n
  defp alias_size("", n), do: n

  defp alias_size(<<_c, rest::binary>> = text, n),
    do: if(Search.space(text) > 0, do: n, else: alias_size(rest, n + 1))

  # where the parameters of SQLAlchemy's open
  defp engine_opens(text, at, "[dialect ") do
    size = text |> from(at) |> not_space_size(0)

    if size in 1..400 and
         String.starts_with?(from(text, at + size), @no_cache),
       do: engine_opens(text, at + size + byte_size(@no_cache), nil)
  end

  defp engine_opens(text, at, _mark) do
    at =
      case from(text, at) do
        <<?\s, c, _rest::binary>> when c not in ~c"]\n" ->
          case Search.find(text, at, @engine_ends, 802) do
            {close, 1} -> close
            nil -> at
          end

        _none ->
          at
      end

    case from(text, at) do
      <<"] ", c, _rest::binary>> when opens(c) -> at + 2
      _other -> nil
    end
  end

  defp not_space_size("", n), do: n

  defp not_space_size(<<_c, rest::binary>> = text, n),
    do: if(Search.space(text) > 0 or n > 400, do: n, else: not_space_size(rest, n + 1))

  # what closes the group that opens there: the last one of the line, since a value has them too
  defp last_closer(text, open, to) do
    last(text, open + 1, closer(text, open), to) || to
  end

  defp closer(text, open) do
    case Search.byte(text, open) do
      ?[ -> "]"
      ?( -> ")"
      ?{ -> "}"
    end
  end

  # ----- a whole statement -----

  # Where the first one starts, from `from` on, or the end of the text, and where the last ` from ` that was looked for
  # is. What is before it may also be what a program writes between two errors (`joined?`).
  defp whole(text, from, joined?, table),
    do: next_whole(text, StatementShape.first_word(text, from), joined?, table)

  defp next_whole(text, at, _joined?, table) when at >= byte_size(text), do: {at, table}

  defp next_whole(text, at, joined?, table) do
    cond do
      repeated?(text, at) or not starts_piece?(text, at, joined?, 0) ->
        whole(text, at + 1, joined?, table)

      StatementShape.whole?(text, at) ->
        {at, table}

      :binary.at(text, at) in ~c"sS" ->
        table = if table < at, do: StatementShape.any_from(text, at), else: table

        if table < byte_size(text) and StatementShape.from?(text, table),
          do: {at, table},
          else: whole(text, at + 1, joined?, table)

      true ->
        whole(text, at + 1, joined?, table)
    end
  end

  # is what is before it the beginning, a line, or what a logger writes (`DEBUG: `, `[db] `)?
  defp starts_piece?(_text, 0, _joined?, _n), do: true

  defp starts_piece?(text, at, joined?, n) do
    case {Search.byte(text, at - 2), Search.byte(text, at - 1)} do
      {_before, c} when c in ~c"\n:])>|" -> true
      {?*, ?/} -> true
      {?\\, ?n} -> true
      {_before, c} -> (joined? and joins?(text, at, c)) or spaced_piece?(text, at, joined?, n)
    end
  end

  # what a program writes between two texts
  defp joins?(_text, _at, c) when c in ~c";,([\"'`", do: true
  defp joins?(text, at, ?-), do: Search.space_before(text, at - 1) > 0
  defp joins?(text, at, c) when c in ~c"yY", do: caused_by?(text, at)
  defp joins?(_text, _at, _c), do: false

  defp spaced_piece?(text, at, joined?, n) do
    size = Search.space_before(text, at)
    size > 0 and n < 4 and starts_piece?(text, at - size, joined?, n + 1)
  end

  defp caused_by?(text, at),
    do: at >= 9 and text |> binary_part(at - 9, 9) |> String.downcase(:ascii) == "caused by"

  defp repeated?(text, at) do
    Enum.any?(@repeated, fn mark ->
      size = byte_size(mark)
      at >= size and binary_part(text, at - size, size) == mark
    end)
  end

  # ----- the first word -----

  defp verb?(text, at) do
    at = past_spaces(text, at)
    size = word_size(from(text, at), 0)
    size in 2..8 and String.downcase(binary_part(text, at, size), :ascii) in @verbs
  end

  defp misspelt?(text, at) do
    at = past_spaces(text, at, 20)
    size = letters(from(text, at), 0)

    size in 5..7 and Search.space(from(text, at + size)) > 0 and
      text |> binary_part(at, size) |> String.downcase(:ascii) |> misspelt?()
  end

  defp misspelt?(word), do: word not in @words and Enum.any?(@misspelt, &near?(word, &1))

  # is it the other with one letter missing, added or changed, or with two neighbours swapped?
  defp near?(word, word), do: false
  defp near?(<<c, word::binary>>, <<c, other::binary>>), do: near?(word, other)
  defp near?(<<a, b, rest::binary>>, <<b, a, rest::binary>>), do: true
  defp near?(<<_c, rest::binary>>, <<_other, rest::binary>>), do: true
  defp near?(<<_c, rest::binary>>, rest), do: true
  defp near?(rest, <<_c, rest::binary>>), do: true
  defp near?(_word, _other), do: false

  defp letters(<<c, rest::binary>>, n) when is_letter(c) and c != ?_ and n < 8,
    do: letters(rest, n + 1)

  defp letters(_rest, n), do: n

  defp word_size(<<c, rest::binary>>, n) when (is_letter(c) or is_digit(c)) and n < 9,
    do: word_size(rest, n + 1)

  defp word_size(_rest, n), do: n

  # ----- what is looked for further on, once in the text -----

  defp seek(log, what, from) do
    case log.seen do
      %{^what => at} when at >= from ->
        {at, log}

      _not_yet ->
        at = look(log.text, what, from)
        {at, %{log | seen: Map.put(log.seen, what, at)}}
    end
  end

  defp look(text, :caller, from), do: Statements.caller(text, from)
  defp look(text, :dash, from), do: Statements.said_by_dash(text, from)
  defp look(text, :said, from), do: Statements.said(text, from)

  defp look(text, :django, from) do
    case Search.find(text, from, @args) do
      nil ->
        byte_size(text)

      {at, size} ->
        c = Search.byte(text, at + size)
        if c != nil and opens(c), do: at, else: look(text, :django, at + 1)
    end
  end

  # Sequelize's `; "ana", 41`
  defp look(text, :sequelize, from) do
    case Search.find(text, from, "; ") do
      nil ->
        byte_size(text)

      {at, size} ->
        if value?(from(text, at + size)), do: at, else: look(text, :sequelize, at + 1)
    end
  end

  defp look(text, mark, from), do: first(text, from, mark)

  defp value?(<<c, _rest::binary>>) when is_digit(c) or c in ~c"\"{[-", do: true

  # in a text inside another
  defp value?(<<?\\, rest::binary>>), do: quoted?(rest)

  defp value?(text) do
    size = word_size(text, 0)
    binary_part(text, 0, size) in ~w(null true false)
  end

  defp quoted?(<<?\\, rest::binary>>), do: quoted?(rest)
  defp quoted?(rest), do: match?(<<?", _rest::binary>>, rest)

  # what comes after the comments there: Rails and sqlcommenter write some before the statement
  defp after_comments(log, at) do
    {at, seen} = past_comments(log.text, at, log.seen)
    {at, %{log | seen: seen}}
  end

  defp past_comments(text, at, seen) do
    open = past_spaces(text, at, 20)

    if match?("/*" <> _rest, from(text, open)) do
      {close, seen} =
        case seen do
          %{comment: close} when close >= open + 2 ->
            {close, seen}

          _not_yet ->
            close = first(text, open + 2, "*/")
            {close, Map.put(seen, :comment, close)}
        end

      if close < byte_size(text), do: past_comments(text, close + 2, seen), else: {at, seen}
    else
      {at, seen}
    end
  end

  # ----- the text -----

  defp cover(log, from, to), do: %{log | spans: Statements.cover(log.spans, from, to)}

  defp past_spaces(text, at, left \\ :all) do
    case left != 0 and Search.space(from(text, at)) do
      size when size in [false, 0] -> at
      size -> past_spaces(text, at + size, if(left == :all, do: :all, else: left - 1))
    end
  end

  defp before_spaces(text, at) do
    case Search.space_before(text, at) do
      0 -> at
      size -> before_spaces(text, at - size)
    end
  end

  defp digit?(c), do: c != nil and is_digit(c)

  defp first(text, from, mark) do
    case Search.find(text, from, mark) do
      {at, _size} -> at
      nil -> byte_size(text)
    end
  end

  defp last(text, from, mark, to) do
    case from < to && Search.all(text, from, mark, to - from) do
      [_ | _] = found -> found |> List.last() |> elem(0)
      _none -> nil
    end
  end

  defp from(text, at) when at < byte_size(text), do: binary_part(text, at, byte_size(text) - at)
  defp from(_text, _at), do: ""
end
