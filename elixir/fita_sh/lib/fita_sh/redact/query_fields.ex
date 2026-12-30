defmodule FitaSh.Redact.QueryFields do
  @moduledoc """
  An object with a query that the app turned into text, a JSON or an `inspect` (`query_logs_about`, in
  `contract/driver_text.json`): `{"query":"select … = ?","bindings":["ana"],"time":0.5}`. The query stays without its
  values, and the parameters beside it go. With no statement in it, the text is the app's.
  """

  import FitaSh.Redact.StatementShape, only: [is_digit: 1, is_letter: 1]

  alias FitaSh.Redact
  alias FitaSh.Redact.{Objects, Order, QueryLog, Search, Statements, StatementShape}

  @quotes ~c"\"'`"

  @doc "What says there may be one in the text (`FitaSh.Redact.Search`)."
  def clues, do: Enum.flat_map(~w(sql query sta raw), &Search.casings/1)

  @doc """
  The text without the values of the query, and without its parameters, up to the first query with a sentence before it
  (`FitaSh.Redact.Order`).
  """
  @spec hide({String.t(), Order.t()}, boolean()) :: {String.t(), Order.t()}
  def hide({text, order}, mysql) do
    # knex's has a rule of its own
    if Search.has?(text, :query_name) and String.contains?(text, ["{", "["]) and
         not String.contains?(text, "__knexQueryUid") do
      state = %{past: 0, seen: %{}, fields: [], order: Order.again(order)}
      %{fields: fields, order: order} = text |> Search.matches(:separator) |> fields(text, state)

      if Enum.any?(fields, &(elem(&1, 0) == :query)),
        do: {Search.hide(text, Enum.flat_map(fields, &spans(&1, text, mysql))), order},
        else: {text, order}
    else
      {text, order}
    end
  end

  # each query on its own: a quote that never closes would be looked for in the rest of the text, for each of them
  defp spans({:query, from, to}, text, mysql) do
    query = binary_part(text, from, to - from)
    {how, _seen} = Statements.quoting(query, 0, to - from, %{mysql: mysql}, %{})
    {_past, spans} = Statements.read(query, 0, to - from, how, [])
    Enum.map(spans, fn {first, last} -> {from + first, from + last} end)
  end

  defp spans({:parameters, from, to}, text, _mysql),
    do: if(past_spaces(text, from, -1) < to, do: [{from, to}], else: [])

  # each one with what it has, and where that is
  defp fields([], _text, state), do: state

  defp fields([{at, size} | rest], text, %{past: past} = state) do
    with true <- at >= past and binary_part(text, at, size) in [":", "=>"],
         {kind, open} <- kind(text, before_spaces(text, at, 4)),
         start = past_spaces(text, at + size, 20),
         {from, to} <- value(text, start),
         {true, seen} <- field?(kind, text, start, from, state.seen),
         {false, order} <- after?(kind, text, open, state) do
      fields = [{kind, from, to} | state.fields]
      fields(rest, text, %{past: to, seen: seen, fields: fields, order: order})
    else
      {false, seen} -> fields(rest, text, %{state | seen: seen})
      {true, order} -> %{state | order: order}
      _not_one -> fields(rest, text, state)
    end
  end

  # what separates the name from what is before it goes with it
  defp after?(:query, text, open, state),
    do: Order.after?(state.order, text, state.past, max(open - 1, 0))

  defp after?(:parameters, _text, _open, state), do: {false, state.order}

  # a query is a text where a statement starts
  defp field?(:query, text, start, from, seen) do
    if from > start and Search.byte(text, from - 1) in @quotes,
      do: StatementShape.starts?(text, from, byte_size(text), seen),
      else: {false, seen}
  end

  defp field?(:parameters, _text, _start, _from, seen), do: {true, seen}

  # ----- the name, which ends at `to`: with the same quote on both sides, or with none -----

  defp kind(text, to) do
    last = if Search.byte(text, to - 1) in ~c"\"'", do: before_slashes(text, to - 1), else: to
    mark = binary_part(text, last, to - last)
    first = name_start(text, last, 13)
    open = first - byte_size(mark)
    name = binary_part(text, first, last - first)

    if open >= 0 and binary_part(text, open, byte_size(mark)) == mark and starts?(text, open) do
      cond do
        QueryLog.field?(name) -> {:query, open}
        QueryLog.bind?(name) -> {:parameters, open}
        true -> nil
      end
    end
  end

  defp starts?(text, at),
    do: at == 0 or Search.byte(text, at - 1) in ~c",{([" or Search.space_before(text, at) > 0

  defp name_start(_text, at, 0), do: at

  defp name_start(text, at, left) do
    c = Search.byte(text, at - 1)
    if c != nil and is_letter(c), do: name_start(text, at - 1, left - 1), else: at
  end

  defp before_slashes(text, at),
    do: if(Search.byte(text, at - 1) == ?\\, do: before_slashes(text, at - 1), else: at)

  # ----- the value: what is inside the quotes, or the pair of brackets, or the number -----

  defp value(text, start) do
    quote = past_slashes(text, start)
    rest = from(text, start)

    cond do
      String.starts_with?(rest, Redact.redacted()) ->
        nil

      Search.byte(text, quote) in @quotes ->
        from = quote + 1
        mark = binary_part(text, start, from - start)
        past = Objects.closing(text, from, mark)
        {from, if(past, do: past - byte_size(mark), else: byte_size(text))}

      match?(<<c, _rest::binary>> when c in ~c"[{", rest) ->
        past = Objects.end_of_group(text, start)
        {start + 1, if(past, do: past - 1, else: byte_size(text))}

      true ->
        size = number_size(rest)
        if size > 0, do: {start, start + size}
    end
  end

  defp number_size(<<?-, c, rest::binary>>) when is_digit(c), do: 2 + digits(rest, 0)
  defp number_size(<<c, rest::binary>>) when is_digit(c), do: 1 + digits(rest, 0)
  defp number_size(_rest), do: 0

  defp digits(<<c, rest::binary>>, n) when is_digit(c) or is_letter(c) or c == ?.,
    do: digits(rest, n + 1)

  defp digits(_rest, n), do: n

  defp past_slashes(text, at),
    do: if(Search.byte(text, at) == ?\\, do: past_slashes(text, at + 1), else: at)

  defp before_spaces(_text, at, 0), do: at

  defp before_spaces(text, at, left) do
    case Search.space_before(text, at) do
      0 -> at
      size -> before_spaces(text, at - size, left - 1)
    end
  end

  defp past_spaces(_text, at, 0), do: at

  defp past_spaces(text, at, left) do
    case Search.space(from(text, at)) do
      0 -> at
      size -> past_spaces(text, at + size, left - 1)
    end
  end

  defp from(text, at) when at < byte_size(text), do: binary_part(text, at, byte_size(text) - at)
  defp from(_text, _at), do: ""
end
