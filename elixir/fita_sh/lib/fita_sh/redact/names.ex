defmodule FitaSh.Redact.Names do
  @moduledoc """
  What the name of a field says about its value (version 2 of `contract/redact.json`):

    * a **credential** counts anywhere in the name (`accesstoken`, `user_password`);
    * **personal data** (CPF, CNPJ, card and CVV) counts as a whole word of the name, in the singular or the
      plural: `card_number` and `cardNumber`, and not `discard`;
    * what **can't be a secret** stays (`harmless?/3`): `true`, `false` and a count of tokens
      (`prompt_tokens: 812`). Any other number may be one (`reset_token: 482913`).
  """

  alias FitaSh.Redact.Search

  # the last three are the ones people write together
  @personal ~w(cartao cartoes card cards cvv cvvs cpf cpfs cnpj cnpjs creditcard creditcards debitcard debitcards
               cardnumber cardnumbers)

  @doc "The name in lower case, with only its letters and digits."
  @spec normalize(String.t()) :: String.t()
  def normalize(name),
    do: for(<<c <- String.downcase(name)>>, c in ?a..?z or c in ?0..?9, into: "", do: <<c>>)

  @doc "Does the normalized name have a credential's?"
  @spec credential?(String.t()) :: boolean()
  def credential?(normalized), do: Search.has?(normalized, :credential)

  @doc "Is the name (`normalized` is the same one, normalized) hidden by the built-in lists?"
  @spec built_in?(String.t(), String.t()) :: boolean()
  def built_in?(name, normalized),
    do: credential?(normalized) or personal?(name, normalized)

  # the words are only split when one of them can be there
  defp personal?(name, normalized),
    do: Search.has?(normalized, :personal) and Enum.any?(words(name), &(&1 in @personal))

  @doc "Is it the name of a secret parameter (`?code=…`), whose list is longer?"
  @spec param?(String.t()) :: boolean()
  def param?(name), do: name |> String.downcase() |> Search.has?(:params)

  @doc """
  Can't the value be a secret? A boolean, or a number under `tokens`, in the plural, with nothing else in the
  name that `secret?` takes for one.
  """
  @spec harmless?(String.t(), term(), (String.t() -> boolean())) :: boolean()
  def harmless?(_name, value, _secret?) when is_boolean(value), do: true

  def harmless?(name, value, secret?) when is_number(value) do
    words = words(name)
    rest = Enum.reject(words, &(&1 == "tokens"))
    length(rest) < length(words) and not secret?.(Enum.join(rest))
  end

  def harmless?(_name, _value, _secret?), do: false

  @doc """
  What a value written without quotes in a text is: a boolean, a number or the text itself. What comes after it
  in a sentence or closes the object (`500,`, `500}`) isn't part of it.
  """
  @spec bare(String.t()) :: boolean() | number() | String.t()
  def bare(text) do
    value = strip(text, byte_size(text))

    cond do
      value in ["true", "false"] -> value == "true"
      byte_size(value) in 4..5 and String.downcase(value) in ["true", "false"] -> true
      number?(value) -> 0
      true -> text
    end
  end

  defp strip(text, size) do
    if size > 0 and :binary.at(text, size - 1) in ~c",;)}]",
      do: strip(text, size - 1),
      else: binary_part(text, 0, size)
  end

  # digits, with a minus before and a fraction after, or without them
  defp number?(<<?-, rest::binary>>), do: digits(rest, false, false)
  defp number?(text), do: digits(text, false, false)

  defp digits(<<c, rest::binary>>, _any?, dot?) when c in ?0..?9, do: digits(rest, true, dot?)
  defp digits(<<?., rest::binary>>, true, false), do: digits(rest, false, true)
  defp digits(<<>>, any?, _dot?), do: any?
  defp digits(_other, _any?, _dot?), do: false

  # `cardNumber`, `CPFCliente` and `user.card_2` have `card`, `cpf` and `card`
  defp words(name), do: name |> split(nil, []) |> String.split(" ", trim: true)

  defp split(<<c, rest::binary>>, _before, out) when c in ?a..?z, do: split(rest, c, [out, c])

  defp split(<<c, rest::binary>>, before, out) when c in ?A..?Z do
    capital? = upper?(before) and match?(<<n, _::binary>> when n in ?a..?z, rest)
    gap = if lower?(before) or capital?, do: " ", else: ""
    split(rest, c, [out, gap, c + 32])
  end

  defp split(<<_c, rest::binary>>, _before, out), do: split(rest, nil, [out, " "])
  defp split(<<>>, _before, out), do: IO.iodata_to_binary(out)

  defp lower?(c), do: c in ?a..?z
  defp upper?(c), do: c in ?A..?Z
end
