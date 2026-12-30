defmodule FitaSh.Redact.Search do
  @moduledoc """
  The redaction's searches, which run on every text and every field name. Building one costs more than
  using it: they are built once, on first use, and stay in `:persistent_term`.
  """

  alias FitaSh.Redact.{
    CommandLog,
    DriverText,
    QueryFields,
    QueryLead,
    QueryLog,
    Rows,
    Statements,
    StatementShape
  }

  @key {__MODULE__, :patterns}

  @doc "Does the text have any of the words of `pattern`?"
  @spec has?(String.t(), atom()) :: boolean()
  def has?(text, pattern), do: :binary.match(text, Map.fetch!(patterns(), pattern)) != :nomatch

  @doc "Where the words of `pattern` are: `[{start, length}]`, in order."
  @spec matches(String.t(), atom()) :: [{non_neg_integer(), pos_integer()}]
  def matches(text, pattern), do: :binary.matches(text, Map.fetch!(patterns(), pattern))

  @doc "Where `marks` are in `length` bytes of the text from `from` on: `[{start, length}]`, in order."
  @spec all(String.t(), non_neg_integer(), String.t() | [String.t()], non_neg_integer()) ::
          [{non_neg_integer(), pos_integer()}]
  def all(text, from, marks, length),
    do: :binary.matches(text, compiled(marks), scope: {from, length})

  @doc "The first of `marks`, or of the words of a pattern, from `from` on, `within` that many bytes: `{start, length}`."
  @spec find(
          String.t(),
          non_neg_integer(),
          String.t() | [String.t()] | atom(),
          non_neg_integer() | :infinity
        ) ::
          {non_neg_integer(), pos_integer()} | nil
  def find(text, from, marks, within \\ :infinity) do
    left = min(within, byte_size(text) - from)

    case left > 0 and :binary.match(text, compiled(marks), scope: {from, left}) do
      {_start, _length} = found -> found
      _none -> nil
    end
  end

  @doc "The byte at that place, or `nil` outside the text."
  @spec byte(String.t(), integer()) :: byte() | nil
  def byte(text, at) when at >= 0 and at < byte_size(text), do: :binary.at(text, at)
  def byte(_text, _at), do: nil

  # the spaces outside ASCII, in UTF-8
  @wide_spaces for c <-
                     [0x85, 0xA0, 0x1680, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000, 0xFEFF] ++
                       Enum.to_list(0x2000..0x200A),
                   do: <<c::utf8>>

  @doc """
  How many bytes the space at the start of the text has, in any script, or 0: the ones of JavaScript's `\\s`, which the
  contract is in, and `\\u0085`. `\\x1c` isn't: a value that ended there would go out from it on.
  """
  @spec space(String.t()) :: 0..3
  def space(<<c, _rest::binary>>) when c < 128,
    do: if(c in ~c" \t\n\v\f\r", do: 1, else: 0)

  for space <- @wide_spaces do
    def space(<<unquote(space), _rest::binary>>), do: unquote(byte_size(space))
  end

  def space(_text), do: 0

  @doc """
  The same for a space inside a line, of the ones a text gets from the keyboard, a page, a document or a phone (`spaces`,
  in `contract/redact.json`): with no `\\n` and `\\r`.
  """
  @spec inline_space(String.t()) :: 0..3
  def inline_space(<<c, _rest::binary>>) when c in ~c"\n\r", do: 0
  def inline_space(text), do: space(text)

  @doc "Is what is there, outside ASCII, part of a word? Everything but the spaces."
  @spec wide?(String.t()) :: boolean()
  def wide?(<<c, _rest::binary>> = text) when c >= 0x80, do: inline_space(text) == 0
  def wide?(_text), do: false

  @doc "The same for the one that ends at `at`."
  @spec inline_space_before(String.t(), non_neg_integer()) :: 0..3
  def inline_space_before(text, at) do
    if byte(text, at - 1) in ~c"\n\r", do: 0, else: space_before(text, at)
  end

  @doc "The same as `space/1` for the space that ends at `at`."
  @spec space_before(String.t(), non_neg_integer()) :: 0..3
  def space_before(text, at) do
    case byte(text, at - 1) do
      nil -> 0
      c when c < 128 -> space(<<c>>)
      _wide -> Enum.find([2, 3], 0, &(at >= &1 and space(binary_part(text, at - &1, &1)) == &1))
    end
  end

  @doc """
  Replaces the pieces `[{start, end}]` of the text with `[redacted]`. One rule may hide again what another one hid, or a
  piece of it, and that never comes back.
  """
  @spec hide(String.t(), [{non_neg_integer(), non_neg_integer()}]) :: String.t()
  def hide(text, []), do: text
  def hide(text, spans), do: spans |> Enum.sort() |> hide(text, 0, [])

  defp hide([{from, to} | rest], text, at, out) when from >= at,
    do: hide(rest, text, to, [out, binary_part(text, at, from - at), FitaSh.Redact.redacted()])

  defp hide([{_from, to} | rest], text, at, out), do: hide(rest, text, max(at, to), out)

  defp hide([], text, at, out),
    do: IO.iodata_to_binary([out, binary_part(text, at, byte_size(text) - at)])

  @doc "The text with what `write` gives for each piece `[{start, end}]`, which come in order, in its place."
  @spec replace(String.t(), [{non_neg_integer(), non_neg_integer()}], (non_neg_integer(),
                                                                       non_neg_integer() ->
                                                                         iodata())) ::
          String.t()
  def replace(text, [], _write), do: text

  def replace(text, spans, write) do
    {at, out} =
      Enum.reduce(spans, {0, []}, fn {from, to}, {at, out} ->
        {to, [out, binary_part(text, at, from - at), write.(from, to)]}
      end)

    IO.iodata_to_binary([out, binary_part(text, at, byte_size(text) - at)])
  end

  @doc "After the spaces inside a line that start at `at`."
  @spec skip_inline(String.t(), non_neg_integer()) :: non_neg_integer()
  def skip_inline(text, at) do
    case text |> binary_part(at, byte_size(text) - at) |> inline_space() do
      0 -> at
      size -> skip_inline(text, at + size)
    end
  end

  # building the search for several marks costs more than most searches
  defp compiled(marks) when is_list(marks), do: Map.get(patterns(), marks, marks)
  defp compiled(pattern) when is_atom(pattern), do: Map.fetch!(patterns(), pattern)
  defp compiled(mark), do: mark

  defp patterns do
    case :persistent_term.get(@key, nil) do
      nil ->
        patterns =
          Map.new(words() ++ Enum.map(marks(), &{&1, &1}), fn {name, words} ->
            {name, :binary.compile_pattern(words)}
          end)

        :persistent_term.put(@key, patterns)
        patterns

      patterns ->
        patterns
    end
  end

  defp marks,
    do: Enum.flat_map([CommandLog, Rows, Statements, QueryLog, QueryLead, DriverText], & &1.marks())

  defp words do
    [
      # in a field name: the credentials, and a piece of every name of personal data (`FitaSh.Redact.Names`)
      credential:
        ~w(senha password passwd secret token apikey privatekey credential authorization cookie csrf xsrf),
      personal: ~w(cartao cartoes card cvv cpf cnpj),
      # in the name of a URL parameter
      params: ~w(token key senha secret password passwd code signature sig auth),
      bearer: casings("bearer"),
      jwt: ["eyJ"],
      token: ["eyJ" | casings("bearer")],
      # what hides a value with no sign beside it: a token, a statement before a dash, and the one Java's driver repeats
      unplain: ["eyJ", " - ", " in SQL " | casings("bearer")],
      query_clue: QueryLog.clues(),
      command_log: CommandLog.clues(),
      query_name: QueryFields.clues(),
      equal: ["="],
      # between the name and the value of an object turned into text
      separator: ["=>", ":", "="],
      # what a driver writes (`FitaSh.Redact.DriverText`), all of it and each kind
      driver:
        ["://", "failingDocumentId", "consideredValue"] ++
          Statements.starts() ++ Rows.starts() ++ DriverText.lines(),
      address: ["://"],
      row: Rows.starts(),
      # the same, with no quote to tell one from a sentence of the app
      sentence: Rows.sentences(),
      line: DriverText.lines(),
      digit: ~w(0 1 2 3 4 5 6 7 8 9)
    ] ++ StatementShape.words()
  end

  @doc "The word in every combination of upper and lower case."
  @spec casings(String.t()) :: [String.t()]
  def casings(""), do: [""]

  def casings(<<c, rest::binary>>),
    do: for(tail <- casings(rest), first <- [c, c - 32], do: <<first>> <> tail)
end
