defmodule FitaSh.Redact.StatementShape do
  @moduledoc """
  What a statement starts with (`statements_about`, in `contract/driver_text.json`). The first word isn't enough: an app
  also writes "select a plan" and "update the app".

  A space may be written out, as `\\n`, and there are at most 20 in a row. A letter may be a capital one. What is far
  from the first word is looked for once in the text, and `seen` carries where it was: a text with the same beginning
  thousands of times isn't read again from each one.
  """

  alias FitaSh.Redact.Search

  @typedoc "Where each thing was looked for, and where it is."
  @type seen :: %{optional(atom()) => {non_neg_integer(), non_neg_integer()}}

  @spaces 20
  # how far the `set` of an update is, and how long a table is
  @far 300

  @after_table ~w(as values select with default set overriding)
  @after_delete ~w(where using order limit returning)

  # the letters of a space written out: `\n`
  defguard is_written(c) when c in ~c"nrt"
  defguard is_digit(c) when c in ?0..?9
  defguard is_letter(c) when c in ?a..?z or c in ?A..?Z or c == ?_
  defguardp in_name(c) when is_letter(c) or is_digit(c)

  @doc "What is looked for together (`FitaSh.Redact.Search`): the start of each word, in any case."
  def words,
    do: [
      first_word: starts(~w(ins rep mer upd del wit cal cre alt sel)),
      from_word: starts(["fro"]),
      set_word: starts(["set"]),
      password_word: starts(~w(pas ide))
    ]

  defp starts(words), do: Enum.flat_map(words, &Search.casings/1)

  @doc "Does a statement start at `at`? The table of a `select` comes `before` what follows the statement."
  @spec starts?(String.t(), non_neg_integer(), non_neg_integer(), seen()) :: {boolean(), seen()}
  def starts?(text, at, before, seen) do
    case skip(text, at) do
      nil -> {false, seen}
      at -> text |> from(at) |> lower(7) |> shape(text, at, before, seen)
    end
  end

  # the first letters turn almost every text away
  defp shape(<<"select", _rest::binary>>, text, at, before, seen),
    do: select?(text, at + 6, before, seen)

  defp shape(<<"update", _rest::binary>>, text, at, _before, seen), do: update?(text, at + 6, seen)
  defp shape(<<"create", _rest::binary>>, text, at, _before, seen), do: user?(text, at + 6, seen)
  defp shape(<<"alter", _rest::binary>>, text, at, _before, seen), do: user?(text, at + 5, seen)
  defp shape(start, text, at, _before, seen), do: {near?(start, text, at), seen}

  defp near?(<<"insert", _rest::binary>>, text, at), do: insert?(text, at + 6, 3)
  defp near?("replace", text, at), do: into?(text, at + 7)
  defp near?(<<"with", _rest::binary>>, text, at), do: with?(text, at + 4)
  defp near?(<<"call", _rest::binary>>, text, at), do: call?(text, at + 4)

  defp near?(<<"merge", _rest::binary>>, text, at),
    do: table?(text, word(text, spaced(text, at + 5), "into"), ["using"])

  defp near?(<<"delete", _rest::binary>>, text, at),
    do: table?(text, word(text, spaced(text, at + 6), "from"), @after_delete)

  defp near?(_other, _text, _at), do: false

  # ----- each one -----

  # `insert or ignore into users (`
  defp insert?(text, at, words) do
    next = spaced(text, at)

    cond do
      next == nil -> false
      word(text, next, "into") != nil and into?(text, at) -> true
      words == 0 -> false
      true -> insert_word?(text, next, name(text, next), words)
    end
  end

  defp insert_word?(text, at, size, words) when size in 1..20,
    do: insert?(text, at + size, words - 1)

  defp insert_word?(_text, _at, _size, _words), do: false

  defp into?(text, at) do
    text
    |> table_ends(word(text, spaced(text, at), "into"))
    |> Enum.any?(fn at ->
      at = skip(text, at)
      at != nil and (Search.byte(text, at) == ?( or whole?(text, at, @after_table))
    end)
  end

  # the table, an alias or none, and then one of the words
  defp table?(text, at, words) do
    text
    |> table_ends(at)
    |> Enum.any?(fn at ->
      at = spaced(text, at)

      whole?(text, at, words) or alias?(text, at, words) or
        alias?(text, spaced(text, word(text, at, "as")), words)
    end)
  end

  defp alias?(_text, nil, _words), do: false

  defp alias?(text, at, words) do
    size = name(text, at)
    size in 1..60 and whole?(text, spaced(text, at + size), words)
  end

  # `update users set name = `: the `set` is near, and on the same line
  defp update?(text, at, seen), do: far?(text, gaps(text, at), seen, :set_word)

  # `create user ana password`, `alter role ana identified by`
  defp user?(text, at, seen) do
    at = spaced(text, at)
    far?(text, gaps(text, word(text, at, "user") || word(text, at, "role")), seen, :password_word)
  end

  defp far?(_text, [], seen, _what), do: {false, seen}
  defp far?(text, [first | _] = gaps, seen, what), do: far?(text, gaps, first + 1, seen, what)

  defp far?(text, gaps, from, seen, what) do
    {at, seen} = next(text, from, what, seen)

    # the spaces before the `set` may start at any of them
    near = for to <- starts_of(what, text, at), at < byte_size(text), do: near(text, gaps, to)

    cond do
      :near in near -> {true, seen}
      Enum.all?(near, &(&1 == :past)) -> {false, seen}
      true -> far?(text, gaps, at + 1, seen, what)
    end
  end

  defp starts_of(:password_word, _text, at), do: [at]
  defp starts_of(:set_word, text, at), do: spaces_before(text, at, @spaces)

  # Is there something from one of the gaps to `to`, on the same line and near? `:past` says that what comes after it
  # isn't either.
  defp near(text, gaps, to) do
    case Enum.filter(gaps, &(&1 < to)) do
      [] ->
        :no

      before ->
        at = List.last(before)

        case characters(text, at, to, @far) do
          :line -> if at == List.last(gaps), do: :past, else: :no
          :many -> :past
          _near -> :near
        end
    end
  end

  # `with recursive a (b) as not materialized (`
  defp with?(text, at),
    do: named?(text, at) or named?(text, word(text, spaced(text, at), "recursive"))

  defp named?(text, at) do
    text
    |> table_ends(at)
    |> Enum.any?(fn at ->
      at = skip(text, at)
      at != nil and (as?(text, at) or as?(text, columns(text, at)))
    end)
  end

  defp columns(text, at) do
    with ?( <- Search.byte(text, at),
         {close, 1} <- Search.find(text, at + 1, ["(", ")"]),
         ?) <- Search.byte(text, close),
         size when size in 1..1000 <- characters(text, at + 1, close, :all) do
      skip(text, close + 1)
    else
      _none -> nil
    end
  end

  defp as?(text, at) do
    case skip(text, word(text, at, "as")) do
      nil -> false
      at -> Search.byte(text, at) == ?( or materialized?(text, at)
    end
  end

  defp materialized?(text, at) do
    at = spaced(text, word(text, at, "not")) || at
    at = skip(text, word(text, at, "materialized"))
    at != nil and Search.byte(text, at) == ?(
  end

  defp call?(text, at) do
    at = spaced(text, at)
    size = dotted(text, at)
    size in 1..300 and Search.byte(text, at + size) == ?(
  end

  # ----- a select -----

  defp select?(text, at, before, seen) do
    cond do
      space(text, at) == 0 ->
        {false, seen}

      selected?(text, spaced(text, at)) ->
        {true, seen}

      true ->
        {table, seen} = next(text, at, :from_word, seen)
        {table < before, seen}
    end
  end

  # what it starts with when it reads from no table: a literal, a function or an operation
  defp selected?(_text, nil), do: false

  defp selected?(text, at) do
    case from(text, at) do
      <<c, _rest::binary>> when c in ~c"'\"$" -> true
      <<?\\, c, _rest::binary>> when c in ~c"'\"$" -> true
      <<?(, _rest::binary>> -> value?(text, skip(text, at + 1)) or select_in?(text, at + 1)
      <<c, _rest::binary>> -> operation?(text, at, dotted(text, at), is_digit(c))
      _nothing -> false
    end
  end

  defp select_in?(text, at) do
    at = skip(text, at)
    at != nil and (Search.byte(text, at) == ?( or whole?(text, at, ["select"]))
  end

  defp value?(_text, nil), do: false

  defp value?(text, at) do
    c = Search.byte(text, at)
    c != nil and (c in ~c"'\"" or is_digit(c))
  end

  # a number or a name, and what comes after it
  defp operation?(_text, _at, size, _digit?) when size not in 1..301, do: false

  defp operation?(text, at, size, digit?) do
    last = at + size
    next = skip(text, last)
    name? = size <= 300

    next != nil and
      (sign?(from(text, next), name?, digit?) or
         (next > last and spaced_operation?(text, next, Search.byte(text, next), name?, digit?)))
  end

  defp sign?(<<"::", _rest::binary>>, name?, digit?), do: name? or digit?
  defp sign?(<<"!=", _rest::binary>>, name?, _digit?), do: name?
  defp sign?(<<c, _rest::binary>>, _name?, true) when c in ~c",)", do: true
  defp sign?(<<c, _rest::binary>>, name?, _digit?) when c in ~c",(=<>|", do: name?
  defp sign?(_text, _name?, _digit?), do: false

  defp spaced_operation?(_text, _at, nil, _name?, _digit?), do: false

  defp spaced_operation?(text, at, c, name?, digit?) do
    (digit? and
       (whole?(text, at, ["as"]) or (c in ~c"-+*/%" and value?(text, spaced(text, at + 1))))) or
      (name? and c in ~c"+*/%~" and space(text, at + 1) > 0)
  end

  # ----- what is looked for further on -----

  @doc "Where the first word of a statement is, from `from` on, with a space after it, or the end of the text."
  @spec first_word(String.t(), non_neg_integer()) :: non_neg_integer()
  def first_word(text, from), do: look(text, from, :first_word)

  defp next(text, from, what, seen) do
    case seen do
      %{^what => {asked, at}} when asked <= from and from <= at ->
        {at, seen}

      _not_yet ->
        at = look(text, from, what)
        {at, Map.put(seen, what, {from, at})}
    end
  end

  defp look(text, from, what) do
    case Search.find(text, from, what) do
      nil ->
        byte_size(text)

      {at, _size} ->
        found = is?(what, text, at)
        if found != nil and found >= from, do: found, else: look(text, at + 1, what, from)
    end
  end

  defp look(text, next, what, from) do
    case look(text, next, what) do
      at when at >= from -> at
      at -> look(text, at + 1, what, from)
    end
  end

  # where it starts, or `nil`
  defp is?(:first_word, text, at) do
    size =
      case text |> from(at) |> lower(7) do
        "replace" -> 7
        <<w::binary-size(6), _::binary>> when w in ~w(insert update delete create select) -> 6
        <<w::binary-size(5), _::binary>> when w in ~w(merge alter) -> 5
        <<w::binary-size(4), _::binary>> when w in ~w(with call) -> 4
        _other -> nil
      end

    if size != nil and space(text, at + size) > 0, do: at
  end

  # ` from users`: where the space before it is
  defp is?(:from_word, text, at) do
    with [space] <- spaces_before(text, at, 1),
         true <- Enum.any?(gaps(text, word(text, at, "from")), &table_start?(from(text, &1))) do
      space
    else
      _none -> nil
    end
  end

  # the `set` of ` set name =`
  defp is?(:set_word, text, at) do
    if spaces_before(text, at, 1) != [] and
         Enum.any?(gaps(text, at + 3), &set_name?(text, &1)),
       do: at
  end

  defp is?(:password_word, text, at),
    do: if(whole?(text, at, ["password", "identified"]), do: at)

  defp set_name?(text, at) do
    size = set_name(from(text, at), 0)
    next = skip(text, at + size)

    size > 0 and next != nil and Search.byte(text, next) == ?= and
      is_integer(characters(text, at, at + size, @far))
  end

  defp set_name(<<c, rest::binary>> = text, n) when c != ?=,
    do: if(Search.space(text) > 0, do: n, else: set_name(rest, n + 1))

  defp set_name(_rest, n), do: n

  defp table_start?(<<c, _rest::binary>>) when is_letter(c) or c >= 0x80 or c in ~c"\"`[(\\",
    do: true

  defp table_start?(_text), do: false

  # ----- the pieces -----

  @doc "How many bytes the space there has, which may be written out, as `\\n`, or 0."
  @spec space(String.t(), non_neg_integer()) :: 0..3
  def space(text, at) do
    case from(text, at) do
      <<?\\, c, _rest::binary>> when is_written(c) -> 2
      rest -> Search.space(rest)
    end
  end

  # after the spaces there, 20 at most, or none
  defp skip(_text, nil), do: nil
  defp skip(text, at), do: skip(text, at, @spaces)

  defp skip(text, at, left) do
    case space(text, at) do
      0 -> at
      _size when left == 0 -> nil
      size -> skip(text, at + size, left - 1)
    end
  end

  # the same, with one at least
  defp spaced(_text, nil), do: nil
  defp spaced(text, at), do: if(space(text, at) > 0, do: skip(text, at))

  # After each of the spaces there. What comes next may start with a backslash, as the space may.
  defp gaps(_text, nil), do: []
  defp gaps(text, at), do: gaps(text, at, @spaces)

  defp gaps(text, at, left) do
    case left > 0 && space(text, at) do
      size when size in [false, 0] -> []
      size -> [at + size | gaps(text, at + size, left - 1)]
    end
  end

  # where each of the spaces before it starts, from the nearest one
  defp spaces_before(_text, _at, 0), do: []

  defp spaces_before(text, at, left) do
    size =
      case {Search.byte(text, at - 2), Search.byte(text, at - 1)} do
        {?\\, c} when is_written(c) -> 2
        _other -> Search.space_before(text, at)
      end

    if size > 0, do: [at - size | spaces_before(text, at - size, left - 1)], else: []
  end

  # after the word, when it is there
  defp word(_text, nil, _word), do: nil

  defp word(text, at, word) do
    size = byte_size(word)
    if text |> from(at) |> lower(size) == word, do: at + size
  end

  defp whole?(_text, nil, _words), do: false

  # is one of the words there, and does it end there?
  defp whole?(text, at, words) do
    size = name(text, at)
    size in 2..12 and lower(from(text, at), size) in words
  end

  defp name(text, at), do: text |> from(at) |> name_size(0)
  defp name_size(<<c, rest::binary>>, n) when in_name(c), do: name_size(rest, n + 1)
  defp name_size(_rest, n), do: n

  defp dotted(_text, nil), do: 0
  defp dotted(text, at), do: text |> from(at) |> dotted_size(0)

  defp dotted_size(<<c, rest::binary>>, n) when in_name(c) or c == ?.,
    do: dotted_size(rest, n + 1)

  defp dotted_size(_rest, n), do: n

  # Where a table may end, after the spaces before it: `"public"."full name"`, users, `shop`.`users`, [users].
  defp table_ends(text, at) do
    text |> gaps(at) |> Enum.flat_map(&table(text, &1, @far)) |> Enum.uniq()
  end

  defp table(_text, _at, 0), do: []

  defp table(text, at, left) do
    size =
      case from(text, at) do
        <<c, _rest::binary>> when c in ~c"\"`" -> quoted(text, at, <<c>>)
        <<?[, _rest::binary>> -> quoted(text, at, "]")
        <<?(, _rest::binary>> -> nil
        <<c::utf8, _rest::binary>> = rest -> if Search.space(rest) == 0, do: byte_size(<<c::utf8>>)
        _end -> nil
      end

    if size, do: [at + size | table(text, at + size, left - 1)], else: []
  end

  # a name of up to 100 characters, on the same line
  defp quoted(text, at, close) do
    with {to, 1} <- Search.find(text, at + 1, close, 401),
         size when size in 1..100 <- characters(text, at + 1, to, 100) do
      to + 1 - at
    else
      _none -> nil
    end
  end

  # How many there are between two places: `:line` when there is a line break before the limit, and `:many` past it.
  # With no limit, a line break is one of them.
  defp characters(text, from, to, :all) do
    text |> binary_part(from, to - from) |> count(0, :all)
  end

  defp characters(text, from, to, most), do: text |> binary_part(from, to - from) |> count(0, most)

  defp count(<<>>, n, _most), do: n
  defp count(<<c, rest::binary>>, n, most) when c in 0x80..0xBF, do: count(rest, n, most)
  defp count(<<?\n, _rest::binary>>, _n, most) when most != :all, do: :line
  defp count(_text, n, n), do: :many
  defp count(<<_c, rest::binary>>, n, most), do: count(rest, n + 1, most)

  defp lower(text, size),
    do: text |> binary_part(0, min(size, byte_size(text))) |> String.downcase(:ascii)

  defp from(text, at) when at < byte_size(text), do: binary_part(text, at, byte_size(text) - at)
  defp from(_text, _at), do: ""
end
