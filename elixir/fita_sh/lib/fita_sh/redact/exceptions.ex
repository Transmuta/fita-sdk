defmodule FitaSh.Redact.Exceptions do
  @moduledoc """
  The message of an exception without the data it quotes. Elixir and its libraries write the term that caused the
  error into the message, and a database writes the row: `no match of right hand side value: {:ok, %User{email:
  "ana@…"}}`, `Key (email)=(ana@…) already exists.`, the changeset, the query with its parameters. None of it
  helps group the error, and all of it is somebody's data.

    * **the term** (`MatchError`, `KeyError`, `CaseClauseError`…, and Ash's `value`) keeps its shape (the names,
      the atoms, the structs) and loses its values, which become `…`. The text of an `{:error, reason}`,
      of a throw and of an exit stays, outside a map: it says what went wrong;
    * **the row and the query** (Postgres's `DETAIL`, MySQL's duplicate entry, the SQL, Ecto's query, struct and
      parameters) are left out. The rest of the text, another error's message included, goes through
      `FitaSh.Redact.DriverText`.

  A field with a sensitive name is hidden before all of this (`FitaSh.Redact.scrub/2`).
  """

  alias FitaSh.Redact
  alias FitaSh.Redact.{DriverText, Search, Secrets}
  alias FitaSh.Text

  @hidden "…"
  @max_depth 12

  # the exceptions that write a term into the message, and the field with it
  @terms %{
    MatchError => :term,
    CaseClauseError => :term,
    WithClauseError => :term,
    TryClauseError => :term,
    KeyError => :term,
    BadMapError => :term,
    BadBooleanError => :term,
    BadStructError => :term,
    BadFunctionError => :term,
    Protocol.UndefinedError => :value
  }

  # what of a Postgres error goes into the message: never its `detail`, `hint` and `where`
  @said [:code, :pg_code, :severity, :message, :table, :column, :constraint, :schema]

  # what comes after each of these in Ecto's messages is the query, the struct, the changeset or the parameters
  @tails [
    " in query:\n",
    "\n\nParams\n",
    " a stale struct:\n",
    "\n\nThose are the parameters sent to the repository:"
  ]

  @doc "The message, redacted. Never raises."
  @spec message(Exception.t(), Redact.t()) :: String.t()
  def message(exception, policy) do
    clean = exception |> bare() |> Redact.scrub(policy)

    text =
      try do
        Exception.message(clean)
      catch
        _kind, _reason -> Text.describe(clean)
      end

    text |> Text.valid() |> cut(exception) |> Secrets.around(policy, &DriverText.hide/1)
  end

  # ----- the exception, without the values in its fields -----

  # a message kept in the struct (`Exception.blame/3` fills KeyError's) was built with the term
  defp bare(%KeyError{term: term} = e) when term != nil,
    do: %{e | term: shape(term), message: nil}

  # what was thrown or gave the exit says what went wrong, as in `{:error, reason}`
  defp bare(%ErlangError{original: original} = e), do: %{e | original: shape(original, :reason)}

  defp bare(%BadArityError{args: args} = e) when is_list(args),
    do: %{e | args: Enum.map(args, &shape(&1, :record))}

  defp bare(%{__struct__: Postgrex.Error, postgres: %{} = pg} = e),
    do: without_query(%{e | postgres: pg |> Map.take(@said) |> without_value()})

  defp bare(%{__struct__: module, __exception__: true} = e) when is_map_key(@terms, module),
    do: Map.update!(e, @terms[module], &shape/1)

  # Ecto's CastError writes the value and keeps it
  defp bare(%{message: message, value: value, type: _} = e) when is_binary(message),
    do: %{e | value: nil, message: String.replace(message, Text.describe(value), @hidden)}

  # Phoenix's ActionClauseError: the connection and the parameters
  defp bare(%{__exception__: true, args: args} = e) when is_list(args), do: %{e | args: nil}

  # the classes of Ash and Splode, whose message is the one of each error inside
  defp bare(%{__exception__: true, errors: errors} = e) when is_list(errors),
    do: %{e | errors: Enum.map(errors, &if(is_exception(&1), do: bare(&1), else: &1))}

  defp bare(%{__exception__: true} = e) do
    e = if is_map_key(e, :query), do: without_query(e), else: e

    Enum.reduce([:value, :primary_key], e, fn field, e ->
      if is_map_key(e, field), do: Map.update!(e, field, &shape(&1, :record)), else: e
    end)
  end

  defp bare(other), do: other

  # the value is the last thing Postgres writes, and it can have a quote or a line break in it
  defp without_value(%{message: message} = pg) when is_binary(message) do
    with [{at, size} | _] <- :binary.matches(message, [": \"", " at or near \""]),
         from = at + size,
         [_ | _] = quotes <-
           :binary.matches(message, "\"", scope: {from, byte_size(message) - from}),
         {to, 1} = List.last(quotes),
         false <- word?(binary_part(message, from, to - from)) do
      %{pg | message: Search.hide(message, [{from, to}])}
    else
      _none -> pg
    end
  end

  defp without_value(pg), do: pg

  # a keyword or a name near a syntax error, and not what was written there
  defp word?(text), do: text != "" and String.length(text) < 64 and text == only_word(text)

  defp only_word(text),
    do: for(<<c <- text>>, c in ?a..?z or c in ?A..?Z or c == ?_, into: "", do: <<c>>)

  defp without_query(e), do: if(is_binary(Map.get(e, :query)), do: %{e | query: nil}, else: e)

  @doc """
  The term with the values taken out: `{:ok, %{email: "ana@…", tags: [1]}}` is `{:ok, %{email: "…", tags:
  ["…"]}}`. `:reason` is the inside of an `{:error, …}`, where a text stays until a map begins.
  """
  @spec shape(term(), :term | :reason | :record) :: term()
  def shape(term, where \\ :term), do: shape(term, where, 0)

  defp shape(term, _where, _depth) when is_atom(term) or is_pid(term) or is_reference(term),
    do: term

  defp shape(term, _where, _depth) when is_port(term) or is_function(term), do: term
  defp shape(term, :reason, _depth) when is_binary(term) or is_number(term), do: term
  defp shape(_term, _where, depth) when depth > @max_depth, do: @hidden

  # an exception inside says what it is, and not what it carries, and a struct with a text of its own (a date,
  # a Decimal, a set) is a value
  defp shape(%module{} = struct, _where, depth) do
    if is_exception(struct) or Inspect.impl_for(struct) != Inspect.Any,
      do: {module, @hidden},
      else: fields(struct, Map.keys(struct) -- [:__struct__], depth)
  end

  defp shape(%{} = map, _where, depth), do: fields(map, Map.keys(map), depth)

  defp shape({:error, reason}, where, depth) when where != :record,
    do: {:error, shape(reason, :reason, depth + 1)}

  # the call that failed (`{GenServer, :call, [pid, {:charge, card}]}`): its arguments are data
  defp shape({module, fun, args}, _where, depth)
       when is_atom(module) and is_atom(fun) and is_list(args),
       do: {module, fun, shape(args, :record, depth + 1)}

  defp shape(tuple, where, depth) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> Enum.map(&shape(&1, where, depth + 1)) |> List.to_tuple()

  defp shape([{key, _value} | _rest] = list, where, depth) when is_atom(key) do
    if Keyword.keyword?(list),
      do: Enum.map(list, fn {k, v} -> {k, shape(v, :record, depth + 1)} end),
      else: items(list, where, depth)
  end

  defp shape(list, where, depth) when is_list(list), do: items(list, where, depth)
  defp shape(_value, _where, _depth), do: @hidden

  defp fields(map, keys, depth),
    do: Enum.reduce(keys, map, &Map.update!(&2, &1, fn v -> shape(v, :record, depth + 1) end))

  # a charlist is a text, and the list may not end in []
  defp items([], _where, _depth), do: []

  defp items(list, where, depth) do
    cond do
      where == :reason and List.ascii_printable?(list) -> list
      is_integer(hd(list)) -> [@hidden]
      true -> [shape(hd(list), where, depth + 1) | rest(tl(list), where, depth)]
    end
  end

  defp rest(tail, where, depth) when is_list(tail), do: items(tail, where, depth)
  defp rest(tail, where, depth), do: shape(tail, where, depth + 1)

  # ----- the text of the message -----

  defp cut(text, %{__struct__: Ecto.InvalidURLError}),
    do: before(text, ["invalid URL "]) <> "invalid URL"

  defp cut(text, %{__struct__: DBConnection.EncodeError}), do: before(text, [", got "])

  # `value `"ana@…"` for `User.email` in `insert` does not match type :id`
  defp cut("value `" <> rest = text, _exception) do
    case :binary.split(rest, "` ") do
      [_value, rest] -> before("value `#{@hidden}` " <> rest, @tails)
      _whole -> text
    end
  end

  defp cut(text, _exception), do: before(text, @tails)

  defp before(text, needles) do
    case :binary.match(text, needles) do
      {at, _size} -> binary_part(text, 0, at) <> kept(binary_part(text, at, byte_size(text) - at))
      :nomatch -> text
    end
  end

  # the sentence stays whole
  defp kept(" a stale struct" <> _rest), do: " a stale struct"
  defp kept(_tail), do: ""
end
