defmodule FitaSh.Person do
  @moduledoc """
  Who the user is, as the app says it (`FitaSh.with_user/3`, `FitaSh.identify/2`), and the two things made of it
  (`contract/person.json`): what decides a flag (`context/2`) and what `identify` sends to be kept in Analytics
  (`kept/2`). The properties only decide flags; the ones the app names in `keep_properties` are also kept, because
  a free field can hold what nobody meant to store.
  """

  alias FitaSh.{Fields, Text}

  # what an app without a signed-in user writes by accident
  @nobody ["", "undefined", "null", "nil", "NaN"]

  @type t :: %{
          required(:id) => String.t(),
          optional(:email) => String.t(),
          optional(:company) => String.t() | number(),
          optional(:properties) => %{String.t() => String.t() | number() | boolean()},
          optional(:device) => String.t()
        }

  @doc """
  The id of a user as text, or `""` for nobody: every visitor without a session would become one user called
  "nil". A struct or a map isn't an id: `with_user(current_user, …)` has no user, and not one named after all its
  fields.
  """
  @spec id(term()) :: String.t()
  def id(id) when is_boolean(id), do: ""
  def id(id) when is_integer(id) or is_atom(id), do: id |> to_string() |> id()

  def id(id) when is_binary(id) do
    text = Text.valid(id)
    if String.trim(text) in @nobody, do: "", else: text
  end

  def id(_other), do: ""

  @doc "The traits the app gave, the ones the SDK reads and only when they have a value it can use."
  @spec traits(term()) :: map()
  def traits(input) do
    fields = Fields.new(input)

    %{}
    |> Fields.put_if(:email, value(fields["email"]))
    |> Fields.put_if(:company, value(fields["company"]))
    |> Fields.put_if(:device, value(fields["device"]))
    |> Fields.put_if(:properties, properties(fields["properties"]))
  end

  defp properties(input) do
    known =
      for {name, raw} <- Fields.new(input),
          value <- [property(raw)],
          value != nil,
          into: %{},
          do: {name, value}

    if known != %{}, do: known
  end

  # `beta: false` is a property too
  defp property(value) when is_boolean(value), do: value
  defp property(value) when is_binary(value), do: Text.valid(value)
  defp property(value), do: value(value)

  defp value(value) when value in [nil, "", true, false], do: nil
  defp value(value) when is_binary(value), do: Text.valid(value)
  defp value(value) when is_number(value), do: value
  defp value(value) when is_atom(value), do: Atom.to_string(value)
  defp value(_other), do: nil

  @doc "Adds what `identify` said to who the user already was: the new properties join the others."
  @spec merge(t(), map()) :: t()
  def merge(user, traits) do
    Map.merge(user, traits, fn
      :properties, before, new -> Map.merge(before, new)
      _name, _before, new -> new
    end)
  end

  @doc "What a flag is decided with. `device` is the request's, for when the app didn't say one."
  @spec context(t() | nil, String.t() | nil) :: map()
  def context(user, device) do
    user = user || %{}

    %{}
    |> Fields.put_if("id", user[:id])
    |> Fields.put_if("email", user[:email])
    |> Fields.put_if("company", user[:company])
    |> Fields.put_if("properties", user[:properties])
    |> Fields.put_if("device", user[:device] || device)
  end

  @doc "The `traits` of the `identify` event: of the properties, only those the app chose to keep."
  @spec kept(map(), [String.t()]) :: map()
  def kept(traits, keep) do
    properties = Map.take(traits[:properties] || %{}, keep)

    %{}
    |> Fields.put_if("email", traits[:email])
    |> Fields.put_if("company", traits[:company])
    |> Fields.put_if("properties", if(properties != %{}, do: properties))
  end
end
