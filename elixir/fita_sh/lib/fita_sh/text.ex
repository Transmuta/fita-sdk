defmodule FitaSh.Text do
  @moduledoc """
  The text that goes out is always valid Unicode (`contract/text.json`). A stray byte in the middle of a
  text (a name cut by another library, a file in Latin-1) would make Fita reject the whole request, good
  items of the batch included: each invalid piece becomes a U+FFFD, and the rest of the text stays.

  The repair runs in the redaction (`FitaSh.Redact`), before the search for secrets, and again here,
  when writing the JSON, for what doesn't go through it (the service name, the resource of the metrics,
  the span of the traces).
  """

  @doc "The text with each invalid piece replaced by U+FFFD."
  @spec valid(binary()) :: String.t()
  def valid(text), do: if(String.valid?(text), do: text, else: String.replace_invalid(text))

  @doc "What stays in place of a value that can't even be read."
  @spec unreadable() :: String.t()
  def unreadable, do: "[unreadable]"

  @doc """
  The term as Elixir writes it, with a cap on items. `Inspect` can be the app's, and `inspect/2` doesn't
  catch what it throws (`throw`, `exit`): then the text is the one from `unreadable/0`.
  """
  @spec describe(term(), pos_integer()) :: String.t()
  def describe(term, limit \\ 50) do
    inspect(term, limit: limit)
  catch
    _kind, _reason -> unreadable()
  end

  @doc "A name the app gave (a text or an atom), of up to 200 characters."
  @spec name(term()) :: String.t()
  def name(name) when is_binary(name), do: name |> valid() |> String.slice(0, 200)
  def name(name) when is_atom(name) and name != nil, do: name |> Atom.to_string() |> name()
  def name(other), do: other |> describe() |> name()

  @doc "The term in JSON. Only what can't be written as it came is walked through and repaired."
  @spec encode!(term()) :: String.t()
  def encode!(term) do
    JSON.encode!(term)
  rescue
    ErlangError -> term |> repair() |> JSON.encode!()
  end

  defp repair(text) when is_binary(text), do: valid(text)
  defp repair(list) when is_list(list), do: Enum.map(list, &repair/1)
  defp repair(%{__struct__: _} = struct), do: struct
  defp repair(%{} = map), do: Map.new(map, fn {k, v} -> {repair(k), repair(v)} end)
  defp repair(other), do: other

  @doc "The text of a `chardata` (what the `Logger` receives), even with stray bytes inside."
  @spec from_chardata(IO.chardata()) :: String.t()
  def from_chardata(chardata) do
    IO.chardata_to_string(chardata)
  rescue
    UnicodeConversionError -> chardata |> flatten() |> IO.iodata_to_binary() |> valid()
  end

  defp flatten(text) when is_binary(text), do: text
  defp flatten(char) when is_integer(char), do: List.to_string([char])
  defp flatten([head | tail]), do: [flatten(head) | flatten(tail)]
  defp flatten([]), do: []
end
