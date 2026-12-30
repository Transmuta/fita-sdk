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
  # the same in a statement that nothing else says is one
  @after_whole ~w(values select default set overriding)
  @after_delete ~w(where using order limit returning)
  # what MySQL, SQLite and Postgres take between the first word and the table: `update or ignore t`
  @on_conflict ~w(abort fail ignore replace rollback)
  @before_updated ~w(low_priority ignore only)
  @before_replaced ~w(low_priority delayed)
  @before_deleted ~w(low_priority quick ignore)
  @functions ~w(cast convert sleep get_lock release_lock)

  # the letters of a space written out: `\n`
  defguard is_written(c) when c in ~c"nrt"
  defguard is_digit(c) when c in ?0..?9
  defguard is_letter(c) when c in ?a..?z or c in ?A..?Z or c == ?_
  defguardp in_name(c) when is_letter(c) or is_digit(c)

  @doc "What is looked for together (`FitaSh.Redact.Search`): the start of each word, in any case."
  def words,
    do: [
      first_word: starts(~w(ins rep mer upd del wit do cal cre alt sel)),
      any_from: starts(["fro"]),
      from_word: starts(["fro"]),
      table_word: starts(~w(fro int upd joi tab)),
      set_word: starts(["set"]),
      password_word: starts(~w(pas ide)),
      join_word: starts(["joi"])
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
  defp near?("replace", text, at), do: text |> after_replace(at) |> Enum.any?(&into?(text, &1))
  defp near?(<<"with", _rest::binary>>, text, at), do: with?(text, at + 4)
  defp near?(<<"call", _rest::binary>>, text, at), do: call?(text, at + 4)
  defp near?(<<"do", _rest::binary>>, text, at), do: do?(text, at + 2)

  defp near?(<<"merge", _rest::binary>>, text, at),
    do:
      table?(text, word(text, spaced(text, at + 5), "into"), fn at ->
        whole?(text, at, ["using"])
      end)

  defp near?(<<"delete", _rest::binary>>, text, at), do: deleted?(text, at, @after_delete)

  defp near?(_other, _text, _at), do: false

  # ----- the words before the table -----

  # After each of the words that are there, 0 to `most`, from the first: a table may have the name of one of them.
  defp past_words(text, at, words, most) do
    case most > 0 and past_word(text, spaced(text, at), words) do
      next when next in [false, nil] -> [at]
      next -> [at | past_words(text, next, words, most - 1)]
    end
  end

  defp past_word(_text, nil, _words), do: nil

  defp past_word(text, at, words) do
    size = name(text, at)

    cond do
      size not in 2..12 -> nil
      lower(from(text, at), size) in words -> at + size
      words == @before_updated -> past_conflict(text, spaced(text, word(text, at, "or")))
      true -> nil
    end
  end

  # `or ignore`
  defp past_conflict(text, at),
    do: if(whole?(text, at, @on_conflict), do: at + name(text, at))

  defp after_update(text, at), do: past_words(text, at + 6, @before_updated, 2)
  defp after_replace(text, at), do: past_words(text, at + 7, @before_replaced, 1)

  defp deleted?(text, at, then?) when is_function(then?) do
    text
    |> past_words(at + 6, @before_deleted, 3)
    |> Enum.map(&word(text, spaced(text, &1), "from"))
    |> Enum.any?(fn at ->
      at != nil and
        (table?(text, at, then?) or table?(text, word(text, spaced(text, at), "only"), then?))
    end)
  end

  defp deleted?(text, at, words), do: deleted?(text, at, &whole?(text, &1, words))

  # ----- each one -----

  # `insert or ignore into users (`
  defp insert?(text, at, words, into? \\ &into?/2) do
    next = spaced(text, at)

    cond do
      next == nil ->
        false

      word(text, next, "into") != nil and into?.(text, at) ->
        true

      words == 0 ->
        false

      true ->
        size = name(text, next)
        size in 1..20 and insert?(text, next + size, words - 1, into?)
    end
  end

  defp into?(text, at) do
    text
    |> table_ends(word(text, spaced(text, at), "into"))
    |> Enum.any?(fn at ->
      at = skip(text, at)
      at != nil and (Search.byte(text, at) == ?( or whole?(text, at, @after_table))
    end)
  end

  # the table, an alias or none, and then what `then?` says
  defp table?(text, at, then?) do
    text
    |> table_ends(at)
    |> Enum.any?(fn at ->
      at = spaced(text, at)
      as = spaced(text, word(text, at, "as"))

      Enum.any?(
        [at, spaced(text, alias_end(text, at)), spaced(text, alias_end(text, as))],
        &(&1 != nil and then?.(&1))
      )
    end)
  end

  # `u`, `"the users"`
  defp alias_end(_text, nil), do: nil

  defp alias_end(text, at) do
    case from(text, at) do
      <<c, _rest::binary>> when c in ~c"\"`" -> after_quoted(text, at, <<c>>)
      <<?[, _rest::binary>> -> after_quoted(text, at, "]")
      rest -> after_name(at, name_size(rest, 0))
    end
  end

  defp after_name(at, size) when size in 1..60, do: at + size
  defp after_name(_at, _size), do: nil

  defp after_quoted(text, at, close) do
    size = quoted(text, at, close, 60)
    if size, do: at + size
  end

  # `do sleep(5)`, in MySQL
  defp do?(text, at) do
    at = spaced(text, at)
    size = name(text, at || byte_size(text))

    at != nil and size in 4..35 and Search.byte(text, at + size) == ?( and
      case text |> from(at) |> lower(size) do
        <<"json_", rest::binary>> -> rest != ""
        name -> name in @functions
      end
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

  defp starts_of(what, _text, at) when what in [:password_word, :join_word], do: [at]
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
  defp with?(text, at, then? \\ fn _at -> true end),
    do: named?(text, at, then?) or named?(text, word(text, spaced(text, at), "recursive"), then?)

  defp named?(text, at, then?) do
    text
    |> table_ends(at)
    |> Enum.any?(fn at ->
      at = skip(text, at)

      at != nil and
        Enum.any?([as(text, at), as(text, columns(text, at))], &(&1 != nil and then?.(&1)))
    end)
  end

  defp columns(text, at, most \\ 1000) do
    with ?( <- Search.byte(text, at),
         {close, 1} <- Search.find(text, at + 1, ["(", ")"]),
         ?) <- Search.byte(text, close),
         size when size >= 1 and size <= most <- characters(text, at + 1, close, :all) do
      skip(text, close + 1)
    else
      _none -> nil
    end
  end

  # after the bracket that the `as` opens
  defp as(text, at) do
    with at when at != nil <- skip(text, word(text, at, "as")),
         not_at = spaced(text, word(text, at, "not")) || at,
         open when open != nil <-
           Enum.find([at, skip(text, word(text, not_at, "materialized"))], fn at ->
             at != nil and Search.byte(text, at) == ?(
           end),
         do: open + 1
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

  # ----- a whole one -----

  @doc "Is what starts at `at` a statement when nothing else says so? A `select` is told by its table (`from?/2`)."
  @spec whole?(String.t(), non_neg_integer()) :: boolean()
  def whole?(text, at), do: text |> from(at) |> lower(7) |> whole_one?(text, at)

  defp whole_one?(<<"insert", _rest::binary>>, text, at),
    do: insert?(text, at + 6, 3, &into_whole?/2)

  defp whole_one?("replace", text, at),
    do: text |> after_replace(at) |> Enum.any?(&into_whole?(text, &1))

  defp whole_one?(<<"update", _rest::binary>>, text, at),
    do: text |> after_update(at) |> Enum.any?(&table?(text, &1, fn at -> set?(text, at) end))

  defp whole_one?(<<"delete", _rest::binary>>, text, at),
    do: deleted?(text, at, &(condition?(text, &1) or whole?(text, &1, ["using"])))

  defp whole_one?(<<"merge", _rest::binary>>, text, at) do
    table?(text, word(text, spaced(text, at + 5), "into"), fn at ->
      merged?(text, word(text, at, "using"))
    end)
  end

  defp whole_one?(<<"with", _rest::binary>>, text, at) do
    with?(text, at + 4, fn at ->
      whole?(text, skip(text, at), ~w(select insert update delete values))
    end)
  end

  defp whole_one?(<<"do", _rest::binary>>, text, at), do: do?(text, at + 2)
  defp whole_one?(_other, _text, _at), do: false

  # `set name =`, or a join before it
  defp set?(text, at) do
    text |> gaps(word(text, at, "set")) |> Enum.any?(&set_name?(text, &1)) or
      join?(text, at, 3, &set_near?/2)
  end

  # what is near is all it reads
  defp set_near?(text, at) do
    near = binary_part(text, 0, min(byte_size(text), at + 8 * @far))
    near |> far?([at], %{}, :set_word) |> elem(0)
  end

  # `using (select`, `using shops s on p.id =`
  defp merged?(_text, nil), do: false

  defp merged?(text, at) do
    open = skip(text, at)

    if open != nil and Search.byte(text, open) == ?(,
      do: whole?(text, skip(text, open + 1), ~w(select values with)),
      else: table?(text, at, &(whole?(text, &1, ["on"]) and equals?(text, &1 + 2)))
  end

  defp equals?(text, at) do
    case Search.find(text, at + 1, "=", 4 * @far + 1) do
      {to, 1} -> is_integer(characters(text, at, to, @far))
      nil -> false
    end
  end

  # `into users (name) values`, `into users as u (name) values`
  defp into_whole?(text, at) do
    text
    |> table_ends(word(text, spaced(text, at), "into"))
    |> Enum.flat_map(&[&1, into_alias(text, spaced(text, word(text, spaced(text, &1), "as")))])
    |> Enum.any?(fn at ->
      at = skip(text, at)

      at != nil and
        (whole?(text, at, @after_whole) or whole?(text, columns(text, at, 2000), @after_whole))
    end)
  end

  @doc "Where the next ` from ` is, from `from` on, or the end of the text."
  @spec any_from(String.t(), non_neg_integer()) :: non_neg_integer()
  def any_from(text, from), do: look(text, from, :any_from)

  @doc """
  Does the table of a `select`, after the `from` at `at`, have after it what a statement does, and not a sentence
  ("select a plan from the list")?
  """
  @spec from?(String.t(), non_neg_integer()) :: boolean()
  def from?(text, at) do
    at = word(text, at, "from")

    rows?(text, at) or
      table?(text, at, fn at ->
        condition?(text, at) or join?(text, at, 3) or
          whole?(text, spaced(text, word(text, at, "order") || word(text, at, "group")), ["by"]) or
          limit?(text, spaced(text, word(text, at, "limit") || word(text, at, "offset")))
      end)
  end

  # `from a, (values (1, 'ana')) b`, right after the table or its alias
  defp rows?(text, at) do
    text
    |> table_ends(at)
    |> Enum.any?(fn at ->
      next = spaced(text, at)
      as = spaced(text, word(text, next, "as"))
      Enum.any?([at, alias_end(text, next), alias_end(text, as)], &values?(text, &1))
    end)
  end

  defp values?(_text, nil), do: false

  defp values?(text, at) do
    with ?, <- Search.byte(text, at),
         open when open != nil <- skip(text, at + 1),
         ?( <- Search.byte(text, open),
         at when at != nil <- skip(text, word(text, skip(text, open + 1), "values")) do
      Search.byte(text, at) == ?(
    else
      _other -> false
    end
  end

  defp limit?(_text, nil), do: false

  defp limit?(text, at) do
    c = Search.byte(text, at)
    c != nil and (is_digit(c) or c in ~c"$?:@")
  end

  defp into_alias(_text, nil), do: nil

  defp into_alias(text, at) do
    size = text |> from(at) |> into_name(0)
    if size in 1..60, do: at + size
  end

  defp into_name(<<c, rest::binary>>, n) when in_name(c) or c == ?", do: into_name(rest, n + 1)
  defp into_name(_rest, n), do: n

  # `left outer join orders o on`, and what comes after it
  defp join?(text, at, left, then? \\ fn _text, _at -> true end) do
    size = name(text, at)

    case size in 4..7 and text |> from(at) |> lower(size) do
      "join" ->
        table?(
          text,
          at + 4,
          &(whole?(text, &1, ["on", "using"]) and then?.(text, &1 + name(text, &1)))
        )

      word when word in ~w(left right full inner outer cross natural) and left > 0 ->
        next = spaced(text, at + size)
        next != nil and join?(text, next, left - 1, then?)

      _other ->
        false
    end
  end

  # `where id = 1`: what compares is near, and on the same line
  defp condition?(text, at) do
    case gaps(text, word(text, at, "where")) do
      [] -> false
      gaps -> compares?(text, List.last(gaps), @far)
    end
  end

  defp compares?(text, at, left) do
    case Search.byte(text, at) do
      c when c in [nil, ?\n] ->
        false

      c when c in ~c"=<>" ->
        true

      c ->
        (starts_name?(text, at, c) and comparison?(text, at)) or
          (left > 0 and compares?(text, at + 1, if(c in 0x80..0xBF, do: left, else: left - 1)))
    end
  end

  defp starts_name?(text, at, c) do
    before = Search.byte(text, at - 1)
    c in ~c"iIlLbB" and (before == nil or not in_name(before))
  end

  # `in (`, `like`, `between`, `is not null`
  defp comparison?(text, at) do
    next = spaced(text, word(text, at, "is"))
    list = skip(text, word(text, at, "in"))

    whole?(text, at, ~w(like ilike between)) or
      (list != nil and Search.byte(text, list) == ?() or
      whole?(text, next, ["null"]) or whole?(text, spaced(text, word(text, next, "not")), ["null"])
  end

  # ----- the ones with more words before the table -----

  @doc """
  The text with `x` in the place of each letter of the first word of a `merge`, and of the statements with more words than
  the plain ones: `update ignore t`, `delete quick from t`, `insert into t as u`, an `update` with a join.
  """
  @spec blank_words(String.t()) :: String.t()
  def blank_words(text) do
    spans = blanks(text, first_word(text, 0), %{}, [])
    Search.replace(text, spans, fn from, to -> String.duplicate("x", to - from) end)
  end

  defp blanks(text, at, _seen, spans) when at >= byte_size(text), do: Enum.reverse(spans)

  defp blanks(text, at, seen, spans) do
    before = Search.byte(text, at - 1)
    next = first_word(text, at + 1)

    if before != nil and in_name(before) do
      blanks(text, next, seen, spans)
    else
      {size, seen} = text |> from(at) |> lower(7) |> more_words(text, at, seen)
      blanks(text, next, seen, if(size > 0, do: [{at, at + size} | spans], else: spans))
    end
  end

  # how long the first word of one of them is, or 0
  defp more_words(<<"merge", _rest::binary>>, text, at, seen),
    do: {sized(whole?(text, spaced(text, at + 5), ["into"]), 5), seen}

  defp more_words("replace", text, at, seen),
    do: {sized(whole?(text, spaced(text, at + 7), @before_replaced), 7), seen}

  defp more_words(<<"delete", _rest::binary>>, text, at, seen) do
    at = spaced(text, at + 6)
    only? = whole?(text, spaced(text, word(text, at, "from")), ["only"])
    {sized(only? or whole?(text, at, @before_deleted), 6), seen}
  end

  defp more_words(<<"insert", _rest::binary>>, text, at, seen),
    do: {sized(insert?(text, at + 6, 3, &into_as?/2), 6), seen}

  defp more_words(<<"update", _rest::binary>>, text, at, seen) do
    if whole?(text, spaced(text, at + 6), ["or" | @before_updated]) do
      {6, seen}
    else
      {join?, seen} = far?(text, gaps(text, at + 6), seen, :join_word)
      {sized(join?, 6), seen}
    end
  end

  defp more_words(_other, _text, _at, seen), do: {0, seen}

  defp sized(more?, size), do: if(more?, do: size, else: 0)

  # `into users as`
  defp into_as?(text, at) do
    at = spaced(text, word(text, spaced(text, at), "into"))
    at != nil and as_near?(text, at, at, @far)
  end

  defp as_near?(text, from, at, left) do
    cond do
      at > from and whole?(text, spaced(text, at), ["as"]) -> true
      left == 0 or at >= byte_size(text) or text |> from(at) |> Search.space() > 0 -> false
      true -> as_near?(text, from, at + character(text, at), left - 1)
    end
  end

  defp character(text, at) do
    case from(text, at) do
      <<c::utf8, _rest::binary>> -> byte_size(<<c::utf8>>)
      _other -> 1
    end
  end

  # ----- the first table -----

  @before_table ~w(from into update join table)

  @doc """
  Where the name of the first table comes, from `from` on, and what is before it: a quote (`` ` ``, `"`), or anything
  else. Some libraries write a text between double quotes, and the quotes of their names say so.
  """
  @spec first_table(String.t(), non_neg_integer(), seen()) ::
          {{non_neg_integer(), byte() | nil}, seen()}
  def first_table(text, from, seen) do
    case seen do
      %{table: {asked, {at, _quote} = found}} when asked <= from and from <= at ->
        {found, seen}

      _not_yet ->
        found = look_table(text, from)
        {found, Map.put(seen, :table, {from, found})}
    end
  end

  defp look_table(text, from) do
    case Search.find(text, from, :table_word) do
      nil -> {byte_size(text), nil}
      {at, _size} -> table_at(text, at) || look_table(text, at + 1)
    end
  end

  defp table_at(text, at) do
    before = Search.byte(text, at - 1)

    if before == nil or not in_name(before) do
      Enum.find_value(@before_table, fn word ->
        case spaced(text, word(text, at, word)) do
          nil -> nil
          name -> {at, updated_quote(text, at, word) || unescaped(from(text, name))}
        end
      end)
    end
  end

  # update ignore `users`
  defp updated_quote(text, at, "update") do
    name = spaced(text, text |> after_update(at) |> List.last())
    if name != nil and unescaped(from(text, name)) == ?`, do: ?`
  end

  defp updated_quote(_text, _at, _word), do: nil

  defp unescaped(<<?\\, c, _rest::binary>>), do: c
  defp unescaped(<<c, _rest::binary>>), do: c
  defp unescaped(""), do: nil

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
        <<"do", _::binary>> -> 2
        _other -> nil
      end

    if size != nil and space(text, at + size) > 0, do: at
  end

  defp is?(:any_from, text, at) do
    after_from = word(text, at, "from")

    if after_from != nil and space(text, after_from) > 0 and spaces_before(text, at, 1) != [],
      do: at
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

  defp is?(:join_word, text, at) do
    before = Search.byte(text, at - 1)
    if (before == nil or not in_name(before)) and whole?(text, at, ["join"]), do: at
  end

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

  @doc "The same for the one that ends at `at`."
  @spec space_before(String.t(), non_neg_integer()) :: 0..3
  def space_before(text, at) do
    case {Search.byte(text, at - 2), Search.byte(text, at - 1)} do
      {?\\, c} when is_written(c) -> 2
      _other -> Search.space_before(text, at)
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
    size = space_before(text, at)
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
        <<c, _rest::binary>> when c in ~c"\"`" -> quoted(text, at, <<c>>, 100)
        <<?[, _rest::binary>> -> quoted(text, at, "]", 100)
        <<?(, _rest::binary>> -> nil
        <<c::utf8, _rest::binary>> = rest -> if Search.space(rest) == 0, do: byte_size(<<c::utf8>>)
        _end -> nil
      end

    if size, do: [at + size | table(text, at + size, left - 1)], else: []
  end

  # a name of up to that many characters, on the same line
  defp quoted(text, at, close, most) do
    with {to, 1} <- Search.find(text, at + 1, close, 401),
         size when is_integer(size) and size > 0 <- characters(text, at + 1, to, most) do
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
