defmodule FitaSh.TextTest do
  @moduledoc "The text the `Logger` receives and the JSON that goes out: broken Unicode is repaired."
  use ExUnit.Case, async: true

  alias FitaSh.Text

  # the accents are the point here: valid multibyte characters must survive next to the stray bytes
  test "chardata with stray bytes inside, at any level" do
    assert Text.from_chardata(["café ", [?a, ["b" | "c"]]]) == "café abc"

    assert Text.from_chardata(["café ", [?é, <<255>>, ["b" | <<"c", 254>>]]]) ==
             "café é\uFFFDbc\uFFFD"
  end

  test "the JSON repairs only what it needs to" do
    bad = <<"a", 255>>
    term = %{bad => [bad, 1, nil, %{"b" => bad}], "data" => ~D[2026-12-19]}

    assert JSON.decode!(Text.encode!(Map.delete(term, "data"))) ==
             %{"a\uFFFD" => ["a\uFFFD", 1, nil, %{"b" => "a\uFFFD"}]}
  end
end
