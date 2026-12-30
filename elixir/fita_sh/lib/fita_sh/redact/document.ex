defmodule FitaSh.Redact.Document do
  @moduledoc """
  A document of MongoDB, or of another database like it, without the values in it: the names of the fields stay, with
  the command and its collection. It is how a span's query (the tracing package) and the log of MongoDB's own drivers
  (`FitaSh.Redact.CommandLog`) are read.

  It goes forward over the bytes, once, and an end that isn't there takes everything up to the end.
  """

  alias FitaSh.Redact.Search

  # What goes out has at most 32 thousand characters, of up to 4 bytes each: what comes after that isn't read.
  @max_out 4 * 32 * 1024
  # how long a name between quotes is, at most
  @name 300

  # MongoDB's commands, and the names its drivers give to an operation. The lists are the ones of
  # `contract/driver_text.json`, and a test of the tracing package compares them.
  @commands MapSet.new(~w(
    aborttransaction aggregate authenticate buildinfo bulkwrite collmod collstats committransaction compact
    connectionstatus count countdocuments create createcollection createindex createindexes createuser
    currentop dbstats delete deletemany deleteone distinct drop dropcollection dropdatabase dropindex
    dropindexes endsessions estimateddocumentcount explain find findandmodify findone findoneanddelete
    findoneandreplace findoneandupdate getmore getparameter hello hostinfo insert insertmany insertone
    ismaster killcursors killop listcollections listdatabases listindexes mapreduce ping reindex remove
    renamecollection replaceone runcommand rungetmore saslcontinue saslstart save serverstatus startsession
    update updatemany updateone usersinfo validate watch
  ))
  # the ones whose first field has the name of the collection: `{"find":"users"}`
  @on_collection MapSet.new(~w(
    aggregate collmod collstats compact count create createindexes delete distinct drop dropindexes find
    findandmodify insert listindexes mapreduce reindex update validate
  ))

  defguardp is_digit(c) when c in ?0..?9
  defguardp is_letter(c) when c in ?a..?z or c in ?A..?Z

  @doc "The lists of commands, by their name in the contract."
  @spec commands() :: %{String.t() => [String.t()]}
  def commands,
    do: %{
      "mongodb_commands" => Enum.sort(@commands),
      "mongodb_on_collection" => Enum.sort(@on_collection)
    }

  @spec command?(String.t()) :: boolean()
  def command?(word), do: MapSet.member?(@commands, String.downcase(word, :ascii))

  @typedoc "Is the first field a command, and which one does whoever wrote the document say it is?"
  @type rules :: :document | {:command, String.t() | nil}

  @doc "The document without the values in it."
  @spec hide(String.t(), rules()) :: String.t()
  def hide(text, rules), do: hide(text, rules, 0, 0, 0, [])

  # Each piece says how many bytes it has and what goes in its place, or `nil` when it stays.
  defp hide(text, rules, at, done, size, out)
       when at < byte_size(text) and size + at - done <= @max_out do
    rest = from(text, at)
    next = next_rules(rules, rest)

    case piece(rest, rules) do
      {length, nil} ->
        hide(text, next, at + length, done, size, out)

      {length, instead} ->
        size = size + at - done + byte_size(instead)
        end_of = min(at + length, byte_size(text))
        hide(text, next, end_of, end_of, size, [out, binary_part(text, done, at - done), instead])
    end
  end

  # past what goes out, nothing that wasn't read
  defp hide(text, _rules, _at, done, size, out) do
    left = min(byte_size(text) - done, max(@max_out + 1 - size, 0))
    IO.iodata_to_binary([out, binary_part(text, done, left)])
  end

  # the first text of a document is the command, after only spaces, `{` and `[`
  defp next_rules(:document, _rest), do: :document
  defp next_rules(rules, <<c, _rest::binary>>) when c in ~c"{[" or is_digit(c), do: rules
  defp next_rules(rules, <<c, d, _rest::binary>>) when c in ~c"-." and is_digit(d), do: rules
  defp next_rules(rules, rest), do: if(Search.space(rest) > 0, do: rules, else: :document)

  defp piece(<<quote, rest::binary>> = text, rules) when quote in ~c"\"'" do
    case string(rest, quote, 1) do
      nil ->
        {byte_size(text), "\"?\""}

      close ->
        name = binary_part(text, 1, close - 1)

        if name?(name) and field?(from(text, close + 1)),
          do: field(text, name, close + 1, rules),
          else: {close + 1, "\"?\""}
    end
  end

  defp piece(<<?-, c, _rest::binary>> = text, _rules) when is_digit(c),
    do: {1 + number(from(text, 1)), "\"?\""}

  defp piece(<<c, _rest::binary>> = text, _rules) when is_digit(c), do: {number(text), "\"?\""}

  defp piece(<<?., c, _rest::binary>> = text, _rules) when is_digit(c),
    do: {number(text), "\"?\""}

  defp piece(text, _rules) do
    size = word(text)
    {if(size > 0, do: size, else: character(text)), nil}
  end

  defp field(_text, _name, size, :document), do: {size, nil}

  defp field(text, name, size, {:command, operation}) do
    cond do
      # a command that isn't one is what somebody sent
      operation == name and not command?(name) -> {size, "\"?\""}
      operation in [name, nil, ""] -> {collection_end(text, name, size), nil}
      true -> {size, nil}
    end
  end

  # The value of a command is the name of the collection: where it ends.
  defp collection_end(text, command, at) do
    with true <- MapSet.member?(@on_collection, String.downcase(command, :ascii)),
         <<?:, rest::binary>> <- text |> from(at) |> skip_spaces(),
         <<quote, rest::binary>> when quote in ~c"\"'" <- skip_spaces(rest),
         {close, 1} <- :binary.match(rest, <<quote>>),
         true <- name?(binary_part(rest, 0, close)) do
      byte_size(text) - byte_size(rest) + close + 1
    else
      _not_one -> at
    end
  end

  defp string(<<?\\, _c, rest::binary>>, quote, n), do: string(rest, quote, n + 2)
  defp string(<<quote, _rest::binary>>, quote, n), do: n
  defp string(<<_c, rest::binary>>, quote, n), do: string(rest, quote, n + 1)
  defp string(<<>>, _quote, _n), do: nil

  defp field?(rest), do: match?(<<?:, _rest::binary>>, skip_spaces(rest))

  # ----- what a query has too -----

  @doc "Is it a name, and not the value of who mixed up the quotes?"
  @spec name?(String.t()) :: boolean()
  def name?(name), do: name != "" and byte_size(name) <= @name and name_rest?(name)

  defp name_rest?(<<c, rest::binary>>) when is_letter(c) or is_digit(c) or c in ~c"_.$ -",
    do: name_rest?(rest)

  defp name_rest?(rest), do: rest == ""

  @doc "How many bytes the number at the start of the text has: `1.5`, `0xFF`, `1e-5`."
  @spec number(String.t()) :: pos_integer()
  def number(text) do
    size = number(from(text, 1), 1)

    with true <- :binary.at(text, size - 1) in ~c"eE" and not hex?(text),
         <<sign, digit, rest::binary>> when sign in ~c"+-" and is_digit(digit) <- from(text, size) do
      size + 2 + digits(rest)
    else
      _no_exponent -> size
    end
  end

  defp number(<<c, rest::binary>>, n) when is_letter(c) or is_digit(c) or c in ~c"_.",
    do: number(rest, n + 1)

  defp number(_rest, n), do: n

  defp hex?(<<?0, x, _rest::binary>>), do: x in ~c"xX"
  defp hex?(_text), do: false

  @doc "How many digits the text starts with."
  @spec digits(String.t(), non_neg_integer()) :: non_neg_integer()
  def digits(text, n \\ 0)
  def digits(<<c, rest::binary>>, n) when is_digit(c), do: digits(rest, n + 1)
  def digits(_rest, n), do: n

  @doc "How many bytes the word at the start of the text has, or 0."
  @spec word(String.t(), non_neg_integer()) :: non_neg_integer()
  def word(text, n \\ 0)

  def word(<<c, rest::binary>>, n) when is_letter(c) or is_digit(c) or c in ~c"_$@#",
    do: word(rest, n + 1)

  def word(<<_c, rest::binary>> = text, n),
    do: if(Search.wide?(text), do: word(rest, n + 1), else: n)

  def word(_rest, n), do: n

  @doc "How many bytes the first character has: the second one of a space would look like a letter."
  @spec character(String.t()) :: 1..4
  def character(<<c::utf8, _rest::binary>>), do: byte_size(<<c::utf8>>)
  def character(_text), do: 1

  @doc "The text without the spaces it starts with, in any script."
  @spec skip_spaces(String.t()) :: String.t()
  def skip_spaces(text) do
    case Search.space(text) do
      0 -> text
      size -> text |> from(size) |> skip_spaces()
    end
  end

  defp from(text, at) when at < byte_size(text),
    do: binary_part(text, at, byte_size(text) - at)

  defp from(_text, _at), do: ""
end
