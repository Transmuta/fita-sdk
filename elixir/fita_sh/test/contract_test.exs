# The contract's types, with the name the contract expects.
defmodule Error do
  defexception [:message, :cause]
end

defmodule TypeError do
  defexception [:message, :cause]
end

defmodule FitaSh.ContractTest do
  @moduledoc """
  The contract (`contract/` at the root of the repository): the files, and not a copy, case by case.
  """
  use ExUnit.Case, async: true

  import FitaSh.Cost, only: [pieces: 1, assert_linear: 4]

  alias FitaSh.{Cost, Errors, Flags, Keys, Redact}
  alias FitaSh.Redact.QueryLog

  @dir Path.expand("../../../contract", __DIR__)

  defp read(name), do: @dir |> Path.join(name) |> File.read!() |> JSON.decode!()

  # version 2 of the rule: its cases take the place of the ones it replaces
  defp redact_cases(section) do
    %{^section => cases, "v2" => %{^section => v2, "replaces" => replaced}} = read("redact.json")
    Enum.reject(cases, &(&1["name"] in replaced)) ++ v2
  end

  describe "flags.json" do
    test "the bucket of each user" do
      %{"buckets" => buckets} = read("flags.json")
      assert buckets != []

      for %{"bucket" => expected, "id" => id, "key" => key} <- buckets do
        assert Flags.bucket(key, id) == expected, "#{key}:#{id}"
      end
    end

    test "the variant and the value of each case" do
      %{"cases" => cases} = read("flags.json")
      assert cases != []

      for %{"name" => name, "flag" => flag, "context" => context, "expected" => expected} <- cases do
        got = Flags.evaluate(flag, context)
        assert %{"variant" => got.variant, "value" => got.value} == expected, name
      end
    end
  end

  describe "redact.json" do
    test "the text" do
      assert %{"redacted" => "[redacted]"} = read("redact.json")

      for %{"name" => name, "input" => input, "expected" => expected} = c <- redact_cases("text") do
        policy = Redact.policy(options(c["options"] || %{"patterns" => c["patterns"]}))
        assert Redact.text(input, policy) == expected, name
      end
    end

    test "the object turned into text, and the second pass, which changes nothing" do
      cases = redact_cases("objects")
      assert length(cases) >= 40

      for %{"name" => name, "input" => input, "expected" => expected} = c <- cases do
        policy = Redact.policy(options(c["options"] || %{}))
        assert Redact.text(input, policy) == expected, name
        assert Redact.text(expected, policy) == expected, name
      end
    end

    # a text that comes from outside (the URL of a request) can't stall the app's process
    test "the time: linear in the size of the text" do
      %{"cost" => cost, "objects_cost" => objects, "cost_growth" => growth} = read("redact.json")
      assert length(cost) >= 10 and length(objects) >= 7
      policy = Redact.policy()

      for %{"name" => name, "input" => input, "expected" => expected} <- cost ++ objects do
        assert Redact.text(pieces(input), policy) == pieces(expected), name
        assert_linear(name, input, growth, &Redact.text(&1, policy))
      end
    end

    test "the fields" do
      for %{"name" => name, "options" => options, "input" => input} = c <- redact_cases("fields") do
        policy = Redact.policy(options(options))
        assert Redact.redact(input, policy) == c["expected"], name
        assert policy.released == (c["released"] || []), name
      end
    end

    test "the SDK's ids" do
      %{"ids" => cases} = read("redact.json")

      for %{"name" => name, "type" => type, "input" => input, "expected" => expected} <- cases do
        assert Redact.redact_item(type, input, Redact.policy()) == expected, name
      end
    end

    test "the limits" do
      %{"limits" => cases} = read("redact.json")

      for %{"name" => name, "input" => input, "expected" => expected} <- cases do
        assert Redact.redact(input, Redact.policy()) == expected, name
      end
    end
  end

  # the JSON writes the expression as {"regex": "..."}; in Elixir, it is a Regex
  defp options(options) do
    Map.new(options, fn
      {"fields", fields} ->
        {"fields",
         Enum.map(fields, fn
           %{"regex" => source} -> Regex.compile!(source)
           name -> name
         end)}

      other ->
        other
    end)
  end

  describe "keys.json" do
    test "the keys" do
      %{"keys" => cases} = read("keys.json")

      for %{"input" => input, "expected" => expected} <- cases do
        case expected do
          %{"error" => true} ->
            assert {:error, _} = Keys.parse(input), inspect(input)

          %{"value" => value, "region" => region, "kind" => kind} ->
            assert {:ok, key} = Keys.parse(input)
            assert key == %{value: value, region: region, kind: String.to_existing_atom(kind)}
        end
      end
    end

    test "the addresses" do
      %{"hosts" => cases} = read("keys.json")

      for %{"input" => input, "expected" => expected} <- cases do
        assert Keys.safe_host(input) == expected, inspect(input)
      end
    end

    test "the regions" do
      %{"regions" => cases} = read("keys.json")

      for %{"region" => r, "expected" => expected} <- cases,
          do: assert(Keys.region_host(r) == expected)
    end
  end

  describe "errors.json" do
    test "the chain of causes" do
      %{"chains" => cases} = read("errors.json")

      for %{"name" => name, "chain" => chain, "expected" => expected} <- cases do
        error = build(chain)
        values = Errors.exception_values(error, [])
        assert Enum.map(values, &Map.take(&1, ["type", "value"])) == expected, name
      end
    end

    test "the size of the event in the envelope is in bytes" do
      %{"envelopes" => cases} = read("errors.json")

      for %{"event" => event, "expected_length" => expected} <- cases do
        [_header, item, body, ""] = event |> Errors.envelope(%{}) |> String.split("\n")
        assert byte_size(body) == expected
        assert JSON.decode!(item) == %{"type" => "event", "length" => expected}
      end
    end
  end

  describe "driver_text.json" do
    # no option lets it through
    @strict Redact.policy(patterns: false, allow: ["password"])

    test "the password of an address, the row a database quotes and a repeated statement; the second pass changes nothing" do
      %{"passwords" => passwords, "rows" => rows, "statements" => statements} =
        read("driver_text.json")

      assert length(passwords) >= 17 and length(rows) >= 117 and length(statements) >= 96

      for %{"name" => name, "input" => input, "expected" => expected} <-
            passwords ++ rows ++ statements do
        assert Redact.text(input, @strict) == expected, name
        assert Redact.text(expected, @strict) == expected, "#{name}, again"
      end
    end

    test "the queries an ORM logs, also by the logger's name; the second pass changes nothing" do
      %{"query_logs" => logs, "query_loggers" => loggers} = read("driver_text.json")
      assert length(logs) >= 167

      for %{"name" => name, "input" => input, "expected" => expected} = c <- logs do
        known = %{query: QueryLog.logger?(c["logger"])}
        assert Redact.text(input, @strict, known) == expected, name
        assert Redact.text(expected, @strict, known) == expected, "#{name}, again"
      end

      for name <- loggers do
        assert QueryLog.logger?(name) and QueryLog.logger?(name <> ".x")
        assert QueryLog.logger?(String.upcase(name) <> ":x")
        refute QueryLog.logger?(name <> "x") or QueryLog.logger?("x." <> name)
      end
    end

    test "whole items: the parameters beside a query, and what one text says of another" do
      %{"items" => items} = read("driver_text.json")
      assert length(items) >= 22

      for %{"name" => name, "input" => input, "expected" => expected} = c <- items do
        assert Redact.redact_item(c["type"] || "log", input, Redact.policy()) == expected, name
      end
    end

    test "the texts built to hang the search" do
      %{"cost" => cases, "cost_growth" => growth} = read("driver_text.json")
      assert length(cases) >= 40

      for %{"name" => name, "input" => input, "expected" => expected} = c <- cases do
        known = %{query: QueryLog.logger?(c["logger"])}
        assert Redact.text(pieces(input), @strict, known) == pieces(expected), name
        assert_linear(name, input, growth, &Redact.text(&1, @strict, known))
      end
    end

    test "how the cost is measured: a quadratic rule is seen, and a linear one passes" do
      %{"cost_growth" => growth} = read("driver_text.json")
      linear = fn text -> for <<c <- text>>, reduce: 0, do: (n -> n + c) end
      quadratic = fn text -> for <<_c <- text>>, reduce: 0, do: (n -> n + linear.(text)) end
      assert Cost.ratio([["a", 100_000]], growth, linear) <= growth["max_ratio"]
      assert Cost.ratio([["a", 4000]], growth, quadratic) > growth["max_ratio"]
    end
  end

  describe "outside the contract, what Elixir brings" do
    test "the frame of an anonymous function, the file as text and what isn't a frame" do
      frames =
        Errors.frames([
          {fn -> 1 end, [1, 2], [file: "app.ex", line: 3]},
          {MyApp, :login, 1, []},
          :not_a_frame
        ])

      assert [
               %{"function" => "MyApp.login/1", "module" => "MyApp"} = without_file,
               %{"function" => "fn/2", "filename" => "app.ex", "lineno" => 3, "in_app" => true}
             ] = frames

      refute Map.has_key?(without_file, "filename")
      assert Errors.frames(nil) == []
    end

    test "a flag with a strange shape answers with its fallback" do
      flag = fn rules, variants ->
        %{"key" => "a", "on" => true, "fallback" => "off", "rules" => rules, "variants" => variants}
      end

      everyone = %{"who" => %{"kind" => "everyone"}, "percent" => 100}
      variants = [7, %{"key" => "on"}, %{"key" => "off", "value" => "x"}]

      for rules <- [
            [:malformed],
            [%{everyone | "percent" => "half"}],
            [Map.put(everyone, "split", [])],
            # a split that adds up to nothing, and a variant that doesn't exist
            [Map.put(everyone, "split", %{"on" => 0})],
            [Map.put(everyone, "split", %{"deleted" => 100})]
          ],
          do:
            assert(
              Flags.evaluate(flag.(rules, variants), %{"id" => "u1"}) ==
                %{variant: "off", value: "x"}
            )
    end

    test "a host that isn't a text won't do" do
      assert Keys.safe_host({:a, 1}) == nil
    end
  end

  # the chain as the app sees it: the error first, then its cause, each one in the :cause field
  defp build(chain) do
    chain
    |> Enum.reverse()
    |> Enum.reduce(nil, fn %{"type" => type, "value" => value}, cause ->
      module = Map.fetch!(%{"Error" => Error, "TypeError" => TypeError}, type)
      struct(module, message: value, cause: cause)
    end)
  end
end
