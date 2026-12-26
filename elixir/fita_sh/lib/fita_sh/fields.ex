defmodule FitaSh.Fields do
  @moduledoc """
  The fields the app passes (the map or the keyword list of the second argument), in the shape the rest
  of the SDK uses: a map with text names.
  """

  alias FitaSh.Text

  @doc """
  The fields of a log, which may be the error itself: `FitaSh.error("charge failed", e)`. A struct has no fields to
  spread, and the error would be lost.
  """
  @spec of_log(term()) :: map()
  def of_log(error) when is_exception(error), do: %{"error" => error}
  def of_log(fields), do: new(fields)

  @doc "The fields in a map with text names. Whatever isn't a map or a list of pairs has no fields."
  @spec new(term()) :: map()
  def new(%{} = map) when not is_struct(map), do: Map.new(map, &named/1)

  def new(list) when is_list(list),
    do: if(Keyword.keyword?(list), do: Map.new(list, &named/1), else: %{})

  def new(_other), do: %{}

  defp named({name, value}) when is_binary(name), do: {name, value}
  defp named({name, value}) when is_atom(name), do: {Atom.to_string(name), value}
  defp named({name, value}), do: {Text.describe(name), value}

  @doc "Puts the field in the map, if it has a value."
  @spec put_if(map(), term(), term()) :: map()
  def put_if(map, _name, nil), do: map
  def put_if(map, name, value), do: Map.put(map, name, value)
end
