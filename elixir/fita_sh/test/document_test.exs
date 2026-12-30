defmodule FitaSh.DocumentTest do
  @moduledoc """
  The document of MongoDB without its values. The tracing package reads the query of its spans through the bridge, and
  has the contract's cases (`queries`, in `contract/driver_text.json`): here is what it asks for.
  """
  use ExUnit.Case, async: true

  alias FitaSh.Bridge

  test "a document, with and without a command" do
    for {input, rules, expected} <- [
          {~s({"find":"people","filter":{"age":41}}), {:command, nil},
           ~s({"find":"people","filter":{"age":"?"}})},
          {~s({"find":"people"}), :document, ~s({"find":"?"})},
          {~s({"find":"people"}), {:command, "find"}, ~s({"find":"people"})},
          {~s({"find":"people"}), {:command, "insert"}, ~s({"find":"?"})},
          {~s({"ana":"bia"}), {:command, "ana"}, ~s({"?":"?"})},
          {~s({"find":7}), {:command, nil}, ~s({"find":"?"})},
          {~s([-1.5e-3, .5, 1e+7, 0xFFe-1, -.5, {'a': 'x\\'y'}]), {:command, nil},
           ~s(["?", "?", "?", "?""?", -"?", {'a': "?"}])},
          {~s({"a":true,"b":"ana), {:command, nil}, ~s({"a":true,"b":"?")},
          {"{\"é\u2003x\":\u2003null}\xFF", {:command, nil}, "{\"?\":\u2003null}\xFF"},
          {"", :document, ""}
        ] do
      assert Bridge.hide_document(input, rules) == expected, input
    end
  end

  test "what comes after the size that goes out isn't read, and doesn't go" do
    text = "[" <> String.duplicate("a ", 80_000) <> "'ana'"
    out = Bridge.hide_document(text, :document)
    assert byte_size(out) == 128 * 1024 + 1
    refute out =~ "ana"
  end

  test "the lists of commands are the ones of the contract" do
    contract =
      "../../../contract/driver_text.json"
      |> Path.expand(__DIR__)
      |> File.read!()
      |> JSON.decode!()

    for {name, list} <- Bridge.mongodb_commands(), do: assert(list == Enum.sort(contract[name]))
    assert Bridge.mongodb_command?("findAndModify")
    refute Bridge.mongodb_command?("ana")
  end

  test "the pieces a query has too" do
    assert Bridge.name?("shop.people") and not Bridge.name?("ana@example.com")
    assert Bridge.number("1.5e-3, 7") == 6
    assert Bridge.number("0xFe-1") == 4
    assert Bridge.digits("41a") == 2
    assert Bridge.word("née x") == 4
    assert Bridge.character("é") == 2 and Bridge.character(<<255>>) == 1
    assert Bridge.skip_spaces(" \u2003\nx ") == "x "
    assert Bridge.space("\u2003x") == 3 and Bridge.space_before("x\u2003", 4) == 3
    assert Bridge.wide?("é") and not Bridge.wide?("\u2003")
    assert Bridge.escape_mark?("escape '\\' x", 8, ?')
    assert Bridge.table_quote("update ignore `t` set a = 1") == ?`
  end
end
