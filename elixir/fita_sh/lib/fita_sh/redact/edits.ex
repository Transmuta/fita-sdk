defmodule FitaSh.Redact.Edits do
  @moduledoc """
  A rule that takes whole pieces out of a text, before the ones that look for a statement and for what a driver says
  around it: a piece may have the very words that tell the others what the text is. `insert … values ('ana', 'command
  {') - duplicate key`, read after the cut, is no longer a statement.

  So the others read the text twice, as it came and without the pieces, and only what both of them leave stays. It is so
  for any rule, and none of them has to know the others.

  It is the same with the readings of `FitaSh.Redact.DriverText`, each one on its own (`hide_any/2`).
  """

  alias FitaSh.Redact
  alias FitaSh.Redact.{Colors, Search}

  @typedoc """
  A piece of a text (`{from, to, instead, whole?}`) and what goes in its place. A whole one is a document: what starts
  inside it, as a sentence in one of its values, also ends inside it.
  """
  @type t :: {non_neg_integer(), non_neg_integer(), String.t(), boolean()}

  @doc """
  What `others` leave of the text and of the text without the pieces that `rule` takes, which come in order. They are
  told whether it took any: a text with a database's log in it is not only the app's.
  """
  @spec keep_both(String.t(), (String.t() -> [t()]), (String.t(), boolean() -> String.t())) ::
          String.t()
  def keep_both(text, rule, others) do
    case rule.(text) do
      [] ->
        others.(text, false)

      edits ->
        {without, places} = apply_edits(text, edits)
        first = others.(text, true)
        both(text, first, {edits, places}, without, others.(without, true), {rule, others})
    end
  end

  # nothing in the text as it came
  defp both(text, text, _edits, _without, read, _again), do: read

  defp both(text, first, {edits, places}, without, read, {rule, others}) do
    with [_ | _] = spans <- spans(text, first),
         kept when is_list(kept) <- spans(without, read) do
      more = carry(spans, Enum.zip(edits, places), 0, [])

      if inside?(more, kept),
        do: read,
        else: Search.hide(without, merge(kept ++ more))
    else
      _another_text ->
        without_colours(text, &keep_both(&1, rule, others))
    end
  end

  @doc """
  What any of the readings hides. `read` gives, for each one, the text it read and what it left of it: that text is the
  one that came, or one as long as it, where some words are blank.
  """
  @spec hide_any(String.t(), (String.t() -> [{String.t(), String.t()}])) :: String.t()
  def hide_any(text, read) do
    found = for {own, left} <- read.(text), do: spans(own, left)

    if nil in found,
      do: without_colours(text, &hide_any(&1, read)),
      else: Search.hide(text, found |> Enum.concat() |> merge())
  end

  @doc """
  The text with `x` in the place of each byte that is not in `hidden`, where each piece became the mark. The same text,
  when nothing was hidden, or when `hidden` is of another one.
  """
  @spec blank_hidden(String.t(), String.t()) :: String.t()
  def blank_hidden(text, text), do: text

  def blank_hidden(text, hidden) do
    case spans(text, hidden) do
      nil -> text
      spans -> Search.replace(text, spans, fn from, to -> String.duplicate("x", to - from) end)
    end
  end

  # the log of a query goes out without its colours
  defp without_colours(text, again) do
    plain = Colors.strip(text)

    # one inside another leaves a new one: taking them out one by one could take forever
    if plain != text and Colors.strip(plain) == plain,
      do: again.(plain),
      else: Redact.redacted()
  end

  # the text without the pieces, and where each one ends in it
  defp apply_edits(text, edits) do
    {out, ends, done, _size} =
      Enum.reduce(edits, {[], [], 0, 0}, fn {from, to, instead, _whole?}, {out, ends, done, size} ->
        size = size + from - done + byte_size(instead)
        {[out, binary_part(text, done, from - done), instead], [size | ends], to, size}
      end)

    {IO.iodata_to_binary([out, binary_part(text, done, byte_size(text) - done)]),
     Enum.reverse(ends)}
  end

  # which pieces of the text aren't in `hidden`, where each one became the mark, or `nil` when it is another text
  defp spans(text, hidden) do
    case :binary.split(hidden, Redact.redacted(), [:global]) do
      [^text] ->
        []

      [first, next | kept] ->
        if String.starts_with?(text, first), do: spans([next | kept], text, byte_size(first), [])

      _another ->
        nil
    end
  end

  defp spans([last], text, at, spans) do
    to = byte_size(text) - byte_size(last)
    if to >= at and String.ends_with?(text, last), do: Enum.reverse([{at, to} | spans])
  end

  defp spans(["" | kept], text, at, spans), do: spans(kept, text, at, [{at, at} | spans])

  defp spans([piece | kept], text, at, spans) do
    with {found, size} <- Search.find(text, at, piece),
         do: spans(kept, text, found + size, [{at, found} | spans])
  end

  # The first reading's, where they are in the text without the pieces, `by` further on: what is in a piece is gone.
  defp carry([], _edits, _by, more), do: Enum.reverse(more)

  defp carry([{from, to} | spans], edits, by, more) do
    {edits, by, more} = carry_one(from, {from, to}, edits, by, more)
    carry(spans, edits, by, more)
  end

  defp carry_one(at, {from, to} = span, [{{start, past, _instead, whole?}, place} | rest], by, more)
       when start < to do
    more = add(more, at, start, by)

    cond do
      # the next one may still start in it
      past > to -> {[{{start, past, "", whole?}, place} | rest], by, more}
      whole? and from >= start and from < past -> carry_one(to, span, rest, place - past, more)
      true -> carry_one(max(at, past), span, rest, place - past, more)
    end
  end

  defp carry_one(at, {_from, to}, edits, by, more), do: {edits, by, add(more, at, to, by)}

  defp add(more, from, to, by) when to > from, do: [{from + by, to + by} | more]
  defp add(more, _from, _to, _by), do: more

  # are all of them already in the others?
  defp inside?([], _kept), do: true
  defp inside?(_more, []), do: false

  defp inside?([{_from, to} | _rest] = more, [{_start, past} | kept]) when past < to,
    do: inside?(more, kept)

  defp inside?([{from, _to} | rest], [{start, _past} | _more] = kept),
    do: start <= from and inside?(rest, kept)

  @doc "The pieces in order, with each one that starts inside another, or right after it, joined to it."
  @spec merge([{non_neg_integer(), non_neg_integer()}]) :: [
          {non_neg_integer(), non_neg_integer()}
        ]
  def merge(spans) do
    spans
    |> Enum.sort()
    |> Enum.reduce([], fn
      {from, to}, [{start, past} | done] when from <= past -> [{start, max(past, to)} | done]
      span, done -> [span | done]
    end)
    |> Enum.reverse()
  end
end
