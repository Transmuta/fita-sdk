defmodule FitaSh.CommandLogTest do
  @moduledoc """
  What MongoDB's own drivers log of each command (`contract/command_log.json`), and what Elixir brings of its own: the
  fields as atoms, the log of `mongodb_driver`, and the texts that are almost one of these logs.
  """
  use ExUnit.Case, async: true

  import FitaSh.Cost, only: [pieces: 1, assert_linear: 4]

  alias FitaSh.Redact

  @dir Path.expand("../../../contract", __DIR__)
  # no option lets it through
  @strict Redact.policy(patterns: false)
  @lead "commandName find requestId 7 command "

  defp read(name), do: @dir |> Path.join(name) |> File.read!() |> JSON.decode!()

  test "the contract's texts; the second pass changes nothing" do
    %{"texts" => texts} = read("command_log.json")
    assert length(texts) >= 46

    for %{"name" => name, "input" => input, "expected" => expected} <- texts do
      assert Redact.text(input, @strict) == expected, name
      assert Redact.text(expected, @strict) == expected, "#{name}, again"
    end
  end

  test "the contract's items" do
    %{"items" => items} = read("command_log.json")
    assert length(items) >= 15

    for %{"name" => name, "type" => type, "input" => input, "expected" => expected} <- items do
      assert Redact.redact_item(type, input, @strict) == expected, name
      assert Redact.redact_item(type, expected, @strict) == expected, "#{name}, again"
    end
  end

  test "a document cut anywhere goes whole" do
    %{"cuts" => documents} = read("command_log.json")
    assert length(documents) >= 5

    left =
      for document <- documents,
          size <- 1..(String.length(document) - 1),
          cut = String.slice(document, 0, size) <> "...",
          fields = %{"commandName" => "find", "requestId" => 7, "command" => cut},
          text <- [cut, JSON.encode!(cut)],
          Redact.redact(fields, @strict)["command"] != "[redacted]" or
            Redact.text(@lead <> text <> " serverPort 27017", @strict) != @lead <> "[redacted]",
          do: text

    assert left == []
  end

  test "the texts built to hang the search" do
    %{"cost" => cases} = read("command_log.json")
    %{"cost_growth" => growth} = read("driver_text.json")
    assert length(cases) >= 8

    for %{"name" => name, "input" => input, "expected" => expected} <- cases do
      assert Redact.text(pieces(input), @strict) == pieces(expected), name
      assert_linear(name, input, growth, &Redact.text(&1, @strict))
    end
  end

  test "a document with more values than what goes out holds is not half read" do
    command = ~s({"insert":"people","documents":[#{String.duplicate("7,", 16_000)}41771]})
    refute Redact.text(@lead <> command, @strict) =~ ~r/7,|41771/

    for command <- [command, String.duplicate("é", 70_000)] do
      fields = %{"commandName" => "insert", "requestId" => 7, "command" => command}
      assert %{"command" => "[redacted]"} = Redact.redact(fields, @strict)
    end
  end

  test "the fields as an app in Elixir writes them" do
    document = ~s({"find":"people","filter":{"name":"ana","age":-4.1e3}})
    clean = ~s({"find":"people","filter":{"name":"?","age":"?"}})

    for id <- [7, 7.0, "7", "-7"], name <- ["find", :find] do
      assert %{"command" => ^clean} =
               Redact.redact(%{commandName: name, requestId: id, command: document}, @strict)
    end

    # another log's
    for fields <- [
          %{commandName: "find", requestId: "7f"},
          %{commandName: "find", requestId: ""},
          %{commandName: "find", requestId: 7.5},
          %{commandName: "find", requestId: nil},
          %{commandName: nil, requestId: 7},
          %{commandName: 7, requestId: 7},
          %{requestId: 7}
        ] do
      assert %{"command" => ^document} =
               Redact.redact(Map.put(fields, :command, document), @strict)
    end

    # the event the app listens to has the document as a map; and what has no value stays
    for {value, expected} <- [
          {%{find: "people"}, "[redacted]"},
          {[find: "people"], "[redacted]"},
          {<<?{, 255, ?}>>, "[redacted]"},
          {document <> " x", "[redacted]"},
          {document <> "\n", clean <> "\n"},
          {nil, nil},
          {true, true},
          {[], []}
        ] do
      assert %{"reply" => ^expected} =
               Redact.redact(%{commandName: "find", requestId: 7, reply: value}, @strict)
    end
  end

  test "what says it is found past the limit of fields" do
    fields =
      Map.merge(Map.new(1..250, &{"d#{&1}", 1}), %{
        "commandName" => "find",
        "requestId" => 7,
        "command" => "ana"
      })

    assert %{"command" => "[redacted]"} = clean = Redact.redact(fields, @strict)
    refute Map.has_key?(clean, "requestId")
  end

  test "each piece of the text, and what is almost one" do
    long = String.duplicate("a", 1300)

    for {input, expected} <- [
          # the number of the request
          {"commandName requestId7 command {}", "commandName requestId7 command {}"},
          {~s(commandName requestId: -7, command: {"a":7}),
           ~s(commandName requestId: -7, command: {"a":"?"})},
          {~s(commandName requestId: 7-a, command: {"a":7}),
           ~s(commandName requestId: 7-a, command: {"a":7})},
          {~s(commandName requestId: x, requestId=7 command: {"a":7}),
           ~s(commandName requestId: x, requestId=7 command: {"a":"?"})},
          {~s(command {"a":7} commandName requestId), ~s(command {"a":7} commandName requestId)},
          {~s(The request ID is -7. Command: {"a":7}),
           ~s(The request ID is -7. Command: {"a":"?"})},
          {~s(The request ID is ana. Command: {"a":7}),
           ~s(The request ID is ana. Command: {"a":7})},
          {~s(Command: {"a":7} The request ID is ), ~s(Command: {"a":7} The request ID is )},
          # .NET's sentence
          {~s(Command succeeded find shop 1.5E-3 {"a":7}),
           ~s(Command succeeded find shop 1.5E-3 {"a":"?"})},
          {~S(Command started find shop \"{\\\"a\\\":7}\"),
           ~S(Command started find shop \"{\\\"a\\\":\\\"?\\\"}\")},
          {~s(Command started find {"a":7}), ~s(Command started find {"a":7})},
          {~s(Command started #{long} shop {"a":7}), ~s(Command started #{long} shop {"a":7})},
          {~s(Command started find shop, and then {"a":7}),
           ~s(Command started find shop, and then {"a":7})},
          {~s(Command started a b; the command stopped {"a":7}),
           ~s(Command started a b; the command stopped {"a":7})},
          # Ruby's
          {~s(req:7 conn:1 | shop.find | STARTED | {"a"=>7}),
           ~s(req:7 conn:1 | shop.find | STARTED | [redacted])},
          {~s(req:7 conn:1 | shop.find | STARTED | {"a":7}),
           ~s(req:7 conn:1 | shop.find | STARTED | {"a":"?"})},
          {~s(xreq:7 conn:1 | shop.find | STARTED | {"a":7}),
           ~s(xreq:7 conn:1 | shop.find | STARTED | {"a":7})},
          {~s(req:7 conn:1\n | shop.find | STARTED | {"a":7}),
           ~s(req:7 conn:1\n | shop.find | STARTED | {"a":7})},
          # the document
          {@lead <> ~s({"a":"}\\"{"} command {"b":7}), @lead <> ~s({"a":"?"} command {"b":"?"})},
          {@lead <> ~s({"a":"x\\), @lead <> "[redacted]"},
          {@lead <> ~s({"a":{"b":7}), @lead <> "[redacted]"},
          {@lead <> ~s('{"a":"d'agua"}'), @lead <> "[redacted]"},
          {@lead <> ~s('{"a":"d\\'agua \\u00e9 \\ud83d\\ude00"}'), @lead <> ~s('{"a":"?"}')},
          {@lead <> ~S({\"a\":\"\ud83d\ude00\ud83dx\ud83d\u0041\udc00\"}),
           @lead <> ~S({\"a\":\"?\"})},
          {@lead <> ~S({\"a\":\"\x41\xzz\uzzzz\/\t\r\b\f\"}), @lead <> "[redacted]"},
          {@lead <> ~S({\n\"a\": \"\x41\u00e9 é\"\t}), @lead <> "{\n\\\"a\\\": \\\"?\\\"\t}"},
          # Elixir's driver
          {~s(CMD find "people" [filter: %{a: 7}] db=1.5ms),
           ~s(CMD find "people" [redacted] db=1.5ms)},
          {~s(\e[36mCMD find - [filter: 7] db=ms), ~s(\e[36mCMD find - [redacted])},
          {~s([mCMD find - [filter: 7]), ~s([mCMD find - [filter: 7])},
          {~s(1mCMD find - [filter: 7]), ~s(1mCMD find - [filter: 7])},
          {~s(CMD getMore 41771 [a: " db=1ms"] db=2.0e-3ms tail),
           ~s(CMD getMore 41771 [redacted] db=2.0e-3ms tail)},
          {~S("CMD find \"people\" [a: 7]"), ~S("CMD find \"people\" [redacted])},
          {~s(the CMD key, CMD find "a\n" [7], CMD find "a, CMD 7 [7], CMD a b [7], CMD a "b" 7),
           ~s(the CMD key, CMD find "a\n" [7], CMD find "a, CMD 7 [7], CMD a b [7], CMD a "b" 7)},
          {~s(xCMD find "people" [a: 7]), ~s(xCMD find "people" [a: 7])}
        ] do
      assert Redact.text(input, @strict) == expected, input
    end
  end

  test "what Elixir's libraries write besides that log" do
    find = ~s([find: "people", filter: %{name: "ana", age: 41}])
    started = "%Mongo.Events.CommandStartedEvent"
    query = "QUERY OK source=\"people\" db=1.2ms"
    far = String.duplicate("a", 1300)

    for {input, expected} <- [
          # a command with another one in it, or with no collection
          {"CMD explain #{find} [verbosity: 7] db=0.4ms", "CMD explain [redacted] db=0.4ms"},
          {~s(CMD explain %{"find" => "people"} [a: 7]), "CMD explain [redacted]"},
          {"CMD explain #{inspect(find)} [verbosity: 7] db=0.4ms",
           "CMD explain \"[redacted] db=0.4ms"},
          {"CMD run #{find} db=0.4ms", "CMD run #{find} db=0.4ms"},
          {"CMD a nil [b: 7] db=0.4ms", "CMD a nil [redacted] db=0.4ms"},
          {"CMD a true [b: 7]", "CMD a true [redacted]"},
          # the driver's event, with its fields in the order they were written, or in the one of their names
          {"Received command: #{started}{command: #{find}, command_name: :find, request_id: 7}",
           "Received command: #{started}{[redacted], command_name: :find, request_id: 7}"},
          {"#{started}{command: [a: \"ana, command_name: :x, \", b: \"bia\"], command_name: :find}",
           "#{started}{[redacted], command_name: :find}"},
          {"%Mongo.Events.CommandSucceededEvent{command_name: :find, duration: 7, reply: #{find}}",
           "%Mongo.Events.CommandSucceededEvent{[redacted]"},
          {"%Mongo.Events.CommandFailedEvent{failure: %{a: \"ana\"}",
           "%Mongo.Events.CommandFailedEvent{[redacted]"},
          {"%Mongo.Events.TopologyClosedEvent{a: \"ana\"}",
           "%Mongo.Events.TopologyClosedEvent{a: \"ana\"}"},
          {"%Mongo.Events.TopologyClosedEvent{a: 7} %Mongo.Events.RetryReadEvent{command: #{find}",
           "%Mongo.Events.TopologyClosedEvent{a: 7} %Mongo.Events.RetryReadEvent{[redacted]"},
          # Ecto's adapter
          {"#{query}\nFIND query=[name: \"ana\"] projection=[a: 1] [[name: \"ana\"]]",
           "#{query}\nFIND [redacted]"},
          {"#{query}\\nUPDATE filter=[_id: 7] update=[a: \"ana\"] [7]",
           "#{query}\\nUPDATE [redacted]"},
          {"QUERY ERROR db=1.2ms\nCOMMAND [ping: 7, a: \"ana\"] []",
           "QUERY ERROR db=1.2ms\nCOMMAND [redacted]"},
          {"FIND it\nFIND query=[\"ana\"]", "FIND it\nFIND query=[\"ana\"]"},
          {"QUERY OK #{far}\nFIND query=[\"ana\"]", "QUERY OK #{far}\nFIND query=[\"ana\"]"}
        ] do
      assert Redact.text(input, @strict) == expected, input
      assert Redact.text(expected, @strict) == expected, "#{input}, again"
    end

    # the event as it is, in a field
    event = %{command: [find: "people"], command_name: :find, request_id: 7}
    assert %{"command" => "[redacted]", "command_name" => "find"} = Redact.redact(event, @strict)
  end

  test "the time of Elixir's own: linear in the size of the text" do
    %{"cost_growth" => growth} = read("driver_text.json")

    for {name, input} <- [
          {"events", [["%Mongo.Events.CommandStartedEvent{a, command_name: ", 700]]},
          {"events of no command", [["%Mongo.Events.A{", 2000]]},
          {"the adapter's query, with no log", [["\nFIND query=", 2500]]},
          {"an explain that never opens", [["CMD explain ", 2500]]}
        ] do
      assert_linear(name, input, growth, &Redact.text(&1, @strict))
    end
  end
end
