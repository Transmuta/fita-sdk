defmodule FitaSh.Errors.Details do
  @moduledoc """
  What an error says besides its type, message and stack (`contract/error_details.json`): the code and the names
  that the system, the database drivers and Plug put on it. They go in the event's `extra` as `error.<name>`.

  A closed list, and never everything on the error: a driver also keeps the row's values and the query there.

    * **Postgrex**: `code` (the SQLSTATE, `23505`), `severity`, `schema`, `table`, `column` and `constraint`;
      **MyXQL**: `errno` and `code`; **Ecto.ConstraintError**: `constraint`;
    * an error whose `:reason` is an atom (`Mint.TransportError`, `Req.TransportError`, `File.Error`,
      `DBConnection.ConnectionError`): `code`;
    * `status`, from the exception's `plug_status`; and any of the names, in the exceptions of the app that have
      them (`status_code` is `statusCode`, and `sql_state`, `sqlState`).
  """

  @names ~w(code errno syscall hostname address port status statusCode severity sqlState schema table column constraint)
  @aliases %{status_code: "statusCode", sql_state: "sqlState", plug_status: "status"}
  @fields Map.merge(Map.new(@names, &{String.to_atom(&1), &1}), @aliases)
  @max_text 200

  @doc "The names an error can have, in the contract's order."
  @spec names() :: [String.t()]
  def names, do: @names

  @doc "The details on this error alone."
  @spec own(term()) :: %{String.t() => String.t() | number()}
  def own(%{__struct__: Postgrex.Error, postgres: %{} = pg}),
    do: pick(Map.put(pg, :code, Map.get(pg, :pg_code)))

  def own(%{__struct__: MyXQL.Error, mysql: %{} = mysql}),
    do: pick(%{errno: Map.get(mysql, :code), code: Map.get(mysql, :name)})

  def own(%{__exception__: true} = error) do
    reason = Map.get(error, :reason)
    own = pick(error)
    # DBConnection's `:error` says nothing the exception doesn't
    if is_map_key(own, "code") or reason == :error,
      do: own,
      else: Map.merge(own, pick(%{code: reason}))
  end

  def own(_other), do: %{}

  defp pick(source) do
    for {field, name} <- @fields,
        value = detail(Map.get(source, field)),
        into: %{},
        do: {name, value}
  end

  defp detail(value) when is_boolean(value) or value == nil, do: nil
  defp detail(value) when is_number(value), do: value

  defp detail(value) when is_atom(value),
    do: value |> Atom.to_string() |> String.replace_prefix("Elixir.", "") |> detail()

  defp detail(value) when is_binary(value) and value != "",
    do: value |> FitaSh.Text.valid() |> String.slice(0, @max_text)

  defp detail(_other), do: nil
end
