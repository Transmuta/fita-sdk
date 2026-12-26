defmodule FitaSh.Redact.Search do
  @moduledoc """
  The redaction's searches, which run on every text and every field name. Building one costs more than
  using it: they are built once, on first use, and stay in `:persistent_term`.
  """

  @key {__MODULE__, :patterns}

  @doc "Does the text have any of the words of `pattern`?"
  @spec has?(String.t(), atom()) :: boolean()
  def has?(text, pattern), do: :binary.match(text, Map.fetch!(patterns(), pattern)) != :nomatch

  @doc "Where the words of `pattern` are: `[{start, length}]`, in order."
  @spec matches(String.t(), atom()) :: [{non_neg_integer(), pos_integer()}]
  def matches(text, pattern), do: :binary.matches(text, Map.fetch!(patterns(), pattern))

  @doc "Replaces the pieces `[{start, end}]` of the text, in order, with `[redacted]`."
  @spec hide(String.t(), [{non_neg_integer(), non_neg_integer()}]) :: String.t()
  def hide(text, []), do: text
  def hide(text, spans), do: hide(spans, text, 0, [])

  defp hide([{from, to} | rest], text, at, out),
    do: hide(rest, text, to, [out, binary_part(text, at, from - at), FitaSh.Redact.redacted()])

  defp hide([], text, at, out),
    do: IO.iodata_to_binary([out, binary_part(text, at, byte_size(text) - at)])

  defp patterns do
    case :persistent_term.get(@key, nil) do
      nil ->
        patterns = Map.new(words(), fn {name, words} -> {name, :binary.compile_pattern(words)} end)
        :persistent_term.put(@key, patterns)
        patterns

      patterns ->
        patterns
    end
  end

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
      equal: ["="],
      # between the name and the value of an object turned into text
      separator: ["=>", ":", "="],
      # where the message of a database error starts to quote the row or the query (`FitaSh.Redact.Exceptions`)
      row:
        [
          "Key (",
          "Failing row contains (",
          "Duplicate entry '",
          "\n    query: ",
          "detail: \"",
          "}, connection_id: "
        ] ++
          [
            "invalid input syntax for ",
            "invalid input value for ",
            "time field value out of range: ",
            "malformed array literal: "
          ] ++
          [
            "value \"",
            "value \\\"",
            "syntax error at or near ",
            "Incorrect ",
            "Postgrex expected ",
            "value `"
          ] ++
          [" in query:\n", "\n\nApplied changes\n", "\n\nParams\n", " a stale struct:\n"],
      digit: ~w(0 1 2 3 4 5 6 7 8 9)
    ]
  end

  # the word in every combination of upper and lower case
  defp casings(""), do: [""]

  defp casings(<<c, rest::binary>>),
    do: for(tail <- casings(rest), first <- [c, c - 32], do: <<first>> <> tail)
end
