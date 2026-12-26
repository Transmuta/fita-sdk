defmodule FitaSh.Html do
  @moduledoc """
  A value as JSON that can go inside the page's HTML, in a `<script>` or an attribute: `<`, `>` and `&` become their
  `\\u` escapes, so that nothing in a value (a flag's is written in Fita, not in the app) can close the tag or open a
  comment, and so do U+2028 and U+2029, which end a line in older JavaScript. It reads back as the same value.
  """

  alias FitaSh.Text

  @doc "The JSON. What JSON can't say (a tuple, a pid) becomes `null`: it never raises."
  @spec encode(term()) :: String.t()
  def encode(value) do
    value |> Text.encode!() |> escape()
  catch
    _kind, _reason -> "null"
  end

  # each of them only shows up inside a text of the JSON, where the escape means the same
  defp escape(json) do
    String.replace(json, ["<", ">", "&", "\u2028", "\u2029"], fn
      "<" -> "\\u003c"
      ">" -> "\\u003e"
      "&" -> "\\u0026"
      "\u2028" -> "\\u2028"
      "\u2029" -> "\\u2029"
    end)
  end
end
