defmodule FitaSh.EditsTest do
  @moduledoc "What two readings of a text leave of it: as it came, and without the pieces a rule takes."
  use ExUnit.Case, async: true

  alias FitaSh.Redact
  alias FitaSh.Redact.Edits

  # hides every `aN`, with no letter before it
  defp hide(text, _found? \\ true), do: String.replace(text, ~r/\ba\d/, "[redacted]")

  # takes each `<…>`, a whole document, and each `{…}`
  defp rule(text) do
    for [{from, size}] <- Regex.scan(~r/<[^>]*>|\{[^}]*\}/, text, return: :index),
        do: {from, from + size, "#", :binary.at(text, from) == ?<}
  end

  test "what either of the readings hides is hidden" do
    for {text, expected} <- [
          {"a1 b", "[redacted] b"},
          {"b {c} d", "b # d"},
          {"a1 {a2} a3 <a4> b a5", "[redacted] # [redacted] # b [redacted]"},
          {"{a1}", "#"}
        ] do
      assert Edits.keep_both(text, &rule/1, &hide/2) == expected
    end
  end

  test "a piece hidden only in the text as it came goes to its place in the other" do
    # from `x` to `y`, when both are there: the rule takes one of them
    hide = fn text, _found? -> String.replace(text, ~r/x.*?y/, "[redacted]") end

    for {text, expected} <- [
          # it ends in a piece, starts in one, goes over two, and is all in one
          {"b xc {y} d", "b [redacted]# d"},
          {"b {x} c y d", "b #[redacted] d"},
          {"b xc {1} d {y} e {2} f", "b [redacted]#[redacted]# e # f"},
          {"b {xy} c", "b # c"},
          # one ends in the piece in which the next one starts
          {"xc {y xd} e y f", "[redacted] f"},
          # what starts in a whole document ends with it
          {"b <x> c y d", "b # c y d"}
        ] do
      assert Edits.keep_both(text, &rule/1, hide) == expected, text
    end
  end

  test "a reading that gives another text: again without the colours, or all of it goes" do
    plain = fn text, _found? -> text |> String.replace("\e[1m", "") |> hide() end
    assert Edits.keep_both("\e[1ma1 {c}", &rule/1, plain) == "[redacted] #"

    for change <- [
          &(&1 <> "!"),
          &("[redacted]" <> &1 <> "!"),
          fn _text -> "b[redacted]c[redacted]" end
        ] do
      others = fn text, _found? -> change.(text) end
      assert Edits.keep_both("a1 {c}", &rule/1, others) == "[redacted]"
    end
  end

  test "colours one inside the other are taken out only once" do
    policy = Redact.policy(patterns: false)
    query = "QUERY OK db=0.5ms SELECT a FROM t WHERE b = 'ana' "
    command = " Command started find shop {\"a\": \"bia\"}"

    assert Redact.text("#{query}\e\e[0m[0m#{command}", policy) == "[redacted]"

    pieces = [[query, 1], ["\e", 3000], ["[0m", 3000], [command, 1]]
    assert Redact.text(FitaSh.Cost.pieces(pieces), policy) == "[redacted]"

    %{"cost_growth" => growth} =
      "../../../contract/driver_text.json" |> Path.expand(__DIR__) |> File.read!() |> JSON.decode!()

    FitaSh.Cost.assert_linear("nested colours", pieces, growth, &Redact.text(&1, policy))
  end

  test "a statement with the opening of a command's log in a value" do
    policy = Redact.policy(patterns: false)

    for opening <- [
          "%Mongo.Events.CommandStartedEvent{",
          "QUERY OK db=1ms\\nFIND query=[",
          "CMD explain [",
          "CMD insert \"a\" ["
        ],
        {before, rest} <- [{"save ", " - boom"}, {"", ": Error 1062 (23000): Duplicate"}] do
      text = "#{before}insert into people (a, b) values ('ana', '#{opening}')#{rest}"
      out = Redact.text(text, policy)
      refute out =~ "ana", text
      assert out =~ "insert into people (a, b) values ('[redacted]', '[redacted]"
      assert Redact.text(out, policy) == out
    end
  end

  test "an error inside a value, and a dash after it" do
    policy = Redact.policy(patterns: false)
    text = "save insert into t (a, b) values ('x: ERROR: y', 'ana') - boom"
    refute Redact.text(text, policy) =~ "ana"
  end
end
