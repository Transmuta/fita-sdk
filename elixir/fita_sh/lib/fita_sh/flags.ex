defmodule FitaSh.Flags do
  @moduledoc """
  The evaluation of a flag for a user, the same as Fita's. The cases in `contract/flags.json` are
  computed by the api, and every SDK that decides on the server has to reach the same answer. When you
  change any line here, run the contract.

    * **Off**, everyone gets the `fallback`.
    * **On**, the rules are read from top to bottom, and the first one that catches the user decides:
      who it catches (`who`), how many get in (`percent`, from 0 to 100) and how it splits (`split`). A
      user the rule catches but who falls outside the percentage moves on to the next one; a user no
      rule catches gets the rest (`rest`).
    * **The draw is fixed:** the user's bucket is the first 4 bytes of the SHA-256 of `"<flag>:<id>"`,
      modulo 10 thousand, and the split's is that of `"<flag>:split:<id>"`. The split follows the byte
      order of the variant name, and the rounding is `round/1` (halves go away from zero).
    * **Without an id**, only the 100% rule catches.

  The flag and the context arrive as the api's JSON: maps with text keys.
  """

  @type decision :: %{variant: String.t(), value: String.t()}

  @doc "The variant and the value the user gets."
  @spec evaluate(map(), map()) :: decision()
  def evaluate(%{} = flag, %{} = context) do
    fallback = text(flag["fallback"])

    variant =
      if flag["on"] == true,
        do: decide(flag, context) || flag["rest"] || fallback,
        else: fallback

    variants = if is_list(flag["variants"]), do: flag["variants"], else: []
    variant = if Enum.any?(variants, &(variant_key(&1) == variant)), do: variant, else: fallback

    value =
      Enum.find_value(variants, "", fn v ->
        variant_key(v) == variant and is_binary(v["value"]) and v["value"]
      end)

    %{variant: text(variant), value: value}
  end

  @doc "The bucket from 0 to 9999 of `id` in the flag `key`."
  @spec bucket(String.t(), String.t()) :: non_neg_integer()
  def bucket(key, id) do
    <<n::unsigned-big-32, _rest::binary>> = :crypto.hash(:sha256, key <> ":" <> id)
    rem(n, 10_000)
  end

  @doc "Do the rules of this flag ask for the cohort (which only the api knows)?"
  @spec cites_cohort?(map()) :: boolean()
  def cites_cohort?(%{} = flag) do
    flag["on"] == true and is_list(flag["rules"]) and
      Enum.any?(flag["rules"], &match?(%{"who" => %{"kind" => "cohort"}}, &1))
  end

  @doc "Is it a flag as `GET /v1/flags/rules` delivers it?"
  @spec rules?(term()) :: boolean()
  def rules?(%{"key" => key, "fallback" => fallback, "on" => on, "variants" => v, "rules" => r})
      when is_binary(key) and is_binary(fallback) and is_boolean(on) and is_list(v) and is_list(r),
      do: true

  def rules?(_other), do: false

  @doc """
  The rules in the body of `GET /v1/flags/rules` (`contract/flag_rules.json`), or `:refused` when it has a shape this
  SDK wasn't written for: it understands schema 1, and a body without `schema` is schema 1. A flag without the shape
  of a rule is skipped, and the others apply.
  """
  @spec read(term()) :: {:ok, [map()]} | :refused | :error
  def read(%{} = body) do
    case {Map.get(body, "schema", 1), Map.get(body, "flags", [])} do
      {1, flags} when is_list(flags) -> {:ok, Enum.filter(flags, &rules?/1)}
      # it said a schema this SDK knows, and it isn't one: an answer from something in the way
      {1, _not_a_list} -> :error
      _other -> :refused
    end
  end

  def read(_other), do: :refused

  defp variant_key(%{"key" => key}), do: key
  defp variant_key(_other), do: nil

  defp decide(flag, context) do
    key = text(flag["key"])
    id = text(context["id"])

    Enum.find_value(List.wrap(flag["rules"]), fn
      %{} = rule ->
        if matches?(rule["who"] || %{}, context) and inside?(key, id, rule["percent"]),
          do: split(key, id, rule["split"] || %{})

      _other ->
        nil
    end)
  end

  # 100 and 100.0 are the same in JSON
  defp inside?(_key, _id, percent) when is_number(percent) and percent >= 100, do: true
  defp inside?(_key, "", _percent), do: false
  defp inside?(key, id, percent) when is_number(percent), do: bucket(key, id) < round(percent * 100)
  defp inside?(_key, _id, _percent), do: false

  defp split(key, id, %{} = shares) do
    point = if id == "", do: 0, else: bucket(key <> ":split", id)

    shares
    |> Enum.filter(fn {variant, pct} -> is_binary(variant) and is_number(pct) and pct > 0 end)
    |> Enum.sort()
    |> Enum.reduce_while(0, fn {variant, pct}, upto ->
      upto = upto + round(pct * 100)
      if point < upto, do: {:halt, {:found, variant}}, else: {:cont, upto}
    end)
    |> case do
      {:found, variant} -> variant
      _none -> nil
    end
  end

  defp split(_key, _id, _shares), do: nil

  defp matches?(%{"kind" => "everyone"}, _context), do: true

  defp matches?(%{"kind" => "people", "value" => list}, context) do
    wanted =
      list |> text() |> String.split(",") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))

    email = text(context["email"])
    text(context["id"]) in wanted or (email != "" and email in wanted)
  end

  defp matches?(%{"kind" => "company", "value" => company}, context),
    do: text(company) != "" and text(context["company"]) == text(company)

  defp matches?(%{"kind" => "property", "prop" => prop, "op" => op, "value" => value}, context) do
    actual =
      case context["properties"] do
        %{} = properties -> text(Map.get(properties, text(prop)))
        _none -> ""
      end

    if op == "!=", do: actual != text(value), else: actual == text(value)
  end

  defp matches?(%{"kind" => "device", "value" => device}, context),
    do: text(context["device"]) == text(device)

  defp matches?(%{"kind" => "cohort", "value" => cohort}, context),
    do: text(cohort) in List.wrap(context["cohorts"])

  defp matches?(_who, _context), do: false

  @doc "The text of a value: numbers and booleans become text; the rest, empty."
  @spec text(term()) :: String.t()
  def text(value) when is_binary(value), do: value
  def text(value) when is_number(value) or is_boolean(value), do: to_string(value)
  def text(_none), do: ""
end
