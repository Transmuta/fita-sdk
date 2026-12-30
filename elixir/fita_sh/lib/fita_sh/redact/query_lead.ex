defmodule FitaSh.Redact.QueryLead do
  @moduledoc """
  What an ORM writes before a query it logs (`query_logs_about`, in `contract/driver_text.json`). Each one is found by a
  piece of it that few texts have, and what is around the piece says whether it is one.
  """

  import FitaSh.Redact.StatementShape, only: [is_digit: 1, is_letter: 1]

  alias FitaSh.Redact.Search

  @typedoc """
  `:certain`, when nothing else is written after it; `:gorm`, the same, whose values may be between double quotes;
  `:sqlite`, which did not understand the statement; `:sequelize`, which writes the parameters after the query with
  nothing around them (`…; "ana", 41`); `:django` (`(0.001) SELECT …; args=('ana',); alias=default`); and `:maybe`, what
  an app may write too, and is one only before a statement.
  """
  @type kind :: :certain | :gorm | :sqlite | :sequelize | :django | :maybe

  @certain ["prisma:query ", "typeorm:query:log ", "typeorm:query:error ", "typeorm:query:slow "]
  @maybe ["Hibernate: ", "[Hibernate] "]
  @queries for c <- ["Q", "q"], tail <- ["", " failed", " is slow"], do: "#{c}uery#{tail}: "
  # the statement that SQLite did not understand comes in the next line, or in GRDB's error between backticks
  @sqlite ["\": syntax error\n", "\": syntax error\\n"]
  @executing "while executing `"
  # the same, for what only a statement has
  @no_such for what <- ~w(function table column module), do: "no such #{what}: "
  @marks @certain ++
           @sqlite ++
           [@executing | @no_such] ++
           @maybe ++
           @queries ++
           [
             "QUERY OK",
             "QUERY ERROR",
             "ms] [rows:",
             "CommandTimeout='",
             "__knexQueryUid",
             "Executing (",
             "Executed (",
             ") ",
             "ms)",
             "Slow query took ",
             "SlowQuery: "
           ]

  @verbs ~w(select insert update delete with)

  @doc "The marks that are looked for together (`FitaSh.Redact.Search`)."
  def marks, do: [@marks]

  @doc "The next one from `from` on: what kind it is, where it starts, and where the query does."
  @spec next(String.t(), non_neg_integer()) ::
          {kind(), non_neg_integer(), non_neg_integer()} | nil
  def next(text, from), do: next_after(text, from, from)

  # the start of a lead may be before its mark, and never before `from`
  defp next_after(text, from, at) do
    with {at, size} <- Search.find(text, at, @marks) do
      case lead(binary_part(text, at, size), text, at, at + size) do
        {_kind, start, _to} = found when start >= from -> found
        {kind, to} -> {kind, at, to}
        _not_one -> next_after(text, from, at + 1)
      end
    end
  end

  defp lead(mark, _text, _at, to) when mark in @certain, do: {:certain, to}
  defp lead(mark, _text, _at, to) when mark in @maybe, do: {:maybe, to}
  defp lead(mark, text, at, to) when mark in @queries, do: if(starts?(text, at), do: {:maybe, to})

  defp lead(mark, _text, _at, to) when mark in @sqlite, do: {:sqlite, to}
  defp lead(@executing, text, at, to), do: if(starts?(text, at), do: {:sqlite, to})

  defp lead(mark, text, at, to) when mark in @no_such do
    query = if starts?(text, at), do: next_line(from(text, to), to, 0)
    if query, do: {:maybe, query}
  end

  # Ecto: `QUERY OK source="users" db=0.5ms idle=12.3ms`, and the query in the next line
  defp lead("QUERY " <> _rest, text, _at, to) do
    if timed?(text, to, min(line(text, to), to + 1200)), do: certain(ecto(from(text, to), to, 2000))
  end

  # GORM: `[0.512ms] [rows:1] `
  defp lead("ms] [rows:", text, at, to) do
    rest = from(text, to)
    sign = if match?("-" <> _digits, rest), do: 1, else: 0
    size = sign + digits(from(rest, sign), 0, 18)

    start = decimal_before(text, at, ?[)

    if start != nil and match?("] " <> _query, from(rest, size)),
      do: {:gorm, start, to + size + 2}
  end

  # EF Core
  defp lead("CommandTimeout='", text, _at, to) do
    size = digits(from(text, to), 0, 9)

    if size > 0 and match?("']" <> _rest, from(text, to + size)),
      do: {:certain, spaces(text, to + size + 2, 4)}
  end

  # knex's debug, up to its `sql: '`
  defp lead("__knexQueryUid", text, _at, to) do
    with {:ok, to} <- to |> maybe_quote(text) |> take(text, ":"),
         {:ok, to} <- to |> maybe_space(text) |> quote_at(text),
         size when size in 1..50 <- uid(from(text, to), 0),
         {:ok, to} <- quote_at(to + size, text),
         {:ok, to} <- take(to, text, ","),
         {:ok, to} <- text |> spaces(to, 20) |> maybe_quote(text) |> take(text, "sql"),
         {:ok, to} <- to |> maybe_quote(text) |> take(text, ":"),
         {:ok, to} <- to |> maybe_space(text) |> open_quote(text) do
      {:certain, to}
    else
      _not_one -> nil
    end
  end

  defp lead("Execut" <> _rest, text, _at, to) do
    size =
      case from(text, to) do
        "default" <> _rest -> 7
        rest -> hexadecimal(rest, 0)
      end

    if size in [7, 36] and match?("): " <> _query, from(text, to + size)),
      do: {:sequelize, to + size + 3}
  end

  # Django: `(0.001) `
  defp lead(") ", text, at, to) do
    case at >= 4 and binary_part(text, at - 4, 4) do
      <<?., a, b, c>> when is_digit(a) and is_digit(b) and is_digit(c) ->
        start = digits_before(text, at - 4, ?()
        if start, do: {:django, start, to}

      _other ->
        nil
    end
  end

  # Rails: `User Load (0.5ms)  SELECT …`
  defp lead("ms)", text, at, to) do
    query = spaces(text, to, 4)
    start = if query > to, do: decimal_before(text, at, ?()
    if start, do: {:maybe, start, query}
  end

  # Hibernate's
  defp lead(slow, text, at, to) when slow in ["Slow query took ", "SlowQuery: "] do
    size = digits(from(text, to), 0, 18)
    mark = if slow == "SlowQuery: ", do: " milliseconds. SQL: '", else: " milliseconds ["

    if starts?(text, at) and size > 0 and String.starts_with?(from(text, to + size), mark),
      do: {:maybe, to + size + byte_size(mark)}
  end

  defp certain(nil), do: nil
  defp certain(to), do: {:certain, to}

  # ` db=0.5ms`, in the same line
  defp timed?(text, from, to) do
    case Search.find(text, from, " db=", to - from) do
      nil -> false
      {at, size} -> digits(from(text, at + size), 0, 1) == 1 or timed?(text, at + 1, to)
    end
  end

  # after something, in the line of what was not found
  defp next_line("\n" <> _rest, at, n), do: if(n > 0, do: at + 1)
  defp next_line("\\n" <> _rest, at, n), do: if(n > 0, do: at + 2)
  defp next_line(<<c, _rest::binary>>, _at, n) when c == ?\\ or n == 1200, do: nil
  defp next_line(<<_c, rest::binary>>, at, n), do: next_line(rest, at + 1, n + 1)
  defp next_line("", _at, _n), do: nil

  # after the line break, or before the query in the same line
  defp ecto("", _at, _left), do: nil
  defp ecto(_text, _at, 0), do: nil
  defp ecto("\n" <> _rest, at, _left), do: at + 1
  defp ecto("\\n" <> _rest, at, _left), do: at + 2

  defp ecto(<<?\s, rest::binary>>, at, left),
    do: if(verb?(rest), do: at + 1, else: ecto(rest, at + 1, left - 1))

  defp ecto(<<_c, rest::binary>>, at, left), do: ecto(rest, at + 1, left - 1)

  defp verb?(text) do
    text = text |> binary_part(0, min(9, byte_size(text))) |> String.downcase(:ascii)

    Enum.any?(@verbs, fn verb ->
      String.starts_with?(text, verb) and Search.space(from(text, byte_size(verb))) > 0
    end)
  end

  defp line(text, from) do
    case Search.find(text, from, "\n") do
      {at, _size} -> at
      nil -> byte_size(text)
    end
  end

  # ----- the pieces -----

  defp starts?(text, at) do
    c = Search.byte(text, at - 1)
    c == nil or not (is_letter(c) or is_digit(c))
  end

  # where the `[0.5` or `(12` right before `at` starts
  defp decimal_before(text, at, open) do
    start = before_digits(text, at, 9)

    cond do
      start == at -> nil
      Search.byte(text, start - 1) == open -> start - 1
      Search.byte(text, start - 1) == ?. -> digits_before(text, start - 1, open)
      true -> nil
    end
  end

  defp digits_before(text, at, open) do
    start = before_digits(text, at, 9)
    if start < at and Search.byte(text, start - 1) == open, do: start - 1
  end

  defp before_digits(_text, at, 0), do: at

  defp before_digits(text, at, left) do
    c = Search.byte(text, at - 1)
    if c != nil and is_digit(c), do: before_digits(text, at - 1, left - 1), else: at
  end

  defp digits(<<c, rest::binary>>, n, most) when is_digit(c) and n < most,
    do: digits(rest, n + 1, most)

  defp digits(_rest, n, _most), do: n

  defp hexadecimal(<<c, rest::binary>>, n)
       when (is_digit(c) or c in ?a..?f or c == ?-) and n < 36,
       do: hexadecimal(rest, n + 1)

  defp hexadecimal(_rest, n), do: n

  defp uid(<<c, rest::binary>>, n) when (is_letter(c) or is_digit(c) or c == ?-) and n < 51,
    do: uid(rest, n + 1)

  defp uid(_rest, n), do: n

  defp spaces(_text, at, 0), do: at

  defp spaces(text, at, left) do
    case Search.space(from(text, at)) do
      0 -> at
      size -> spaces(text, at + size, left - 1)
    end
  end

  defp take(at, text, mark),
    do: if(String.starts_with?(from(text, at), mark), do: {:ok, at + byte_size(mark)}, else: nil)

  defp maybe_space(at, text), do: if(Search.byte(text, at) == ?\s, do: at + 1, else: at)

  # a quote, which an `inspect` may have escaped
  defp quote_at(at, text) do
    case from(text, at) do
      <<?\\, c, _rest::binary>> when c in ~c"\"'" -> {:ok, at + 2}
      <<c, _rest::binary>> when c in ~c"\"'" -> {:ok, at + 1}
      _other -> nil
    end
  end

  defp maybe_quote(at, text) do
    case quote_at(at, text) do
      {:ok, at} -> at
      nil -> at
    end
  end

  # the one of the query, which may be a backtick
  defp open_quote(at, text) do
    case from(text, at) do
      <<?`, _rest::binary>> -> {:ok, at + 1}
      <<?\\, ?`, _rest::binary>> -> {:ok, at + 2}
      _other -> quote_at(at, text)
    end
  end

  defp from(text, at) when at < byte_size(text), do: binary_part(text, at, byte_size(text) - at)
  defp from(_text, _at), do: ""
end
