defmodule FitaSh.Redact.Known do
  @moduledoc """
  What an item says of its texts besides what is written in them: that its logger is the one of an ORM's queries, and
  that its error is of MySQL or MariaDB, where what is between double quotes is a text. What the app wrote beside such an
  error repeats the same statement.
  """

  alias FitaSh.Redact.{DriverText, QueryLog}

  # how many errors of a chain, and how many frames of each one, are looked at
  @max 100

  @doc "What the data of an item says of all of it."
  @spec of(atom() | String.t(), term()) :: DriverText.known()
  def of(type, data) do
    %{
      mysql: mysql_item?(data),
      query: to_string(type) == "log" and QueryLog.logger?(field(data, "logger"))
    }
  end

  @doc "What the fields of a map say of the ones inside it."
  @spec inside(DriverText.known(), Enumerable.t()) :: DriverText.known()
  def inside(%{mysql: true} = known, _fields), do: known

  def inside(known, fields),
    do: if(mysql_error?(fields), do: Map.put(known, :mysql, true), else: known)

  defp mysql_item?(data) do
    Enum.any?([data | Enum.map(~w(error err extra), &field(data, &1))], &mysql_error?/1) or
      data |> field("exception") |> field("values") |> some() |> Enum.any?(&raised?/1)
  end

  defp raised?(value) do
    mysql_error?(value) or
      value
      |> field("stacktrace")
      |> field("frames")
      |> some()
      |> Enum.any?(&(mysql?(field(&1, "filename")) or mysql?(field(&1, "module"))))
  end

  # the number of a MySQL driver's error with its state, its code, or its class
  defp mysql_error?(%module{}), do: mysql?(module)

  defp mysql_error?(fields) when is_map(fields) or is_list(fields) do
    found = found(fields)

    code?(found["code"]) or (is_integer(found["errno"]) and is_binary(found["sqlState"])) or
      mysql?(found["name"]) or mysql?(found["type"]) or stack?(found["stack"])
  end

  defp mysql_error?(_other), do: false

  # the first three, in a log, may be a field with the name of both
  @coded ~w(code errno sqlState)
  @names @coded ++ ~w(name type stack)

  defp found(fields) when is_map(fields) do
    for name <- @names, into: %{} do
      value = field(fields, name)
      {name, if(value == nil and name in @coded, do: field(fields, "error." <> name), else: value)}
    end
  end

  # an improper list, or one of anything else, has none
  defp found(list), do: list |> pairs() |> Map.new() |> found()

  defp pairs([{k, _v} = pair | rest]) when is_atom(k) or is_binary(k), do: [pair | pairs(rest)]
  defp pairs(_other), do: []

  defp code?("ER_" <> <<c, _rest::binary>>) when c in ?A..?Z, do: true
  defp code?(code) when is_atom(code) and code != nil, do: code |> Atom.to_string() |> code?()
  defp code?(_other), do: false

  defp stack?(stack) when is_binary(stack),
    do:
      String.contains?(
        stack,
        for(a <- ~w(/ \\), l <- ~w(mysql mysql2 mariadb myxql), b <- ~w(/ \\), do: a <> l <> b)
      )

  defp stack?(_other), do: false

  # the name of a class, of a module or of a file
  defp mysql?(name) when is_atom(name) and name != nil, do: name |> Atom.to_string() |> mysql?()

  defp mysql?(name) when is_binary(name) and byte_size(name) <= 1000,
    do: name |> String.downcase(:ascii) |> String.contains?(~w(mysql my_sql mariadb myxql))

  defp mysql?(_other), do: false

  defp field(%{} = map, name) when is_map_key(map, name), do: Map.fetch!(map, name)

  defp field(%{} = map, name) do
    # no atom is made of a name nobody wrote
    Map.get(map, String.to_existing_atom(name))
  rescue
    ArgumentError -> nil
  end

  defp field(_other, _name), do: nil

  defp some(list) when is_list(list), do: Enum.take(list, @max)
  defp some(_other), do: []
end
