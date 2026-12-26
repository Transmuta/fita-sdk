defmodule FitaSh.ServersContractTest do
  @moduledoc "The contract of what only a server SDK does: the files of `contract/`, and not a copy, case by case."
  use FitaSh.Case, async: false

  alias FitaSh.{
    Burst,
    Config,
    Context,
    Device,
    DriverError,
    Errors,
    Flags,
    GroupError,
    Outgoing,
    Patterns,
    Person,
    Routine
  }

  @key "fita_br_sec_test1234567890"
  @dir Path.expand("../../../contract", __DIR__)
  defp read(name), do: @dir |> Path.join(name <> ".json") |> File.read!() |> JSON.decode!()

  test "person: what decides a flag, the ids and what is kept" do
    %{"contexts" => contexts, "ids" => ids, "kept" => kept} = read("person")

    for %{"name" => name, "id" => id, "traits" => traits, "expected" => expected} = c <- contexts do
      user = if id, do: Map.put(Person.traits(traits), :id, id)
      assert Person.context(user, c["request_device"]) == expected, name
    end

    for %{"name" => name, "id" => id, "expected" => expected} <- ids,
        do: assert(Person.id(id) == (expected || ""), name)

    for %{"name" => name, "traits" => traits, "keep_properties" => keep, "expected" => expected} <-
          kept,
        do: assert(Person.kept(Person.traits(traits), keep) == expected, name)
  end

  test "devices" do
    for %{"user_agent" => agent, "expected" => expected} <- read("devices")["cases"],
        do: assert(Device.of(agent) == expected, inspect(agent))
  end

  test "static-assets: the cases and the variable" do
    %{"cases" => cases, "env" => env} = read("static-assets")

    for %{"method" => method, "path" => path, "expected" => expected, "note" => note} = c <- cases do
      config = %{ignore_static_assets: c["ignore_static_assets"] != false, ignore_paths: []}
      assert Routine.left_out?(config, method, path) == expected, "#{path}: #{note}"
    end

    on_exit(fn -> System.delete_env("FITA_IGNORE_STATIC_ASSETS") end)

    for %{"value" => value, "expected" => expected} <- env, code <- [true, false] do
      System.put_env("FITA_IGNORE_STATIC_ASSETS", value)
      {:ok, config, _notes} = Config.resolve(key: @key, ignore_static_assets: code)
      assert config.ignore_static_assets == if(expected == nil, do: code, else: expected)
    end
  end

  test "flag_rules: which rules an answer brings" do
    for %{"name" => name, "body" => body, "expected" => %{"keys" => keys}} <-
          read("flag_rules")["cases"] do
      got =
        case Flags.read(body) do
          {:ok, flags} -> Enum.map(flags, & &1["key"])
          :refused -> nil
        end

      assert got == keys, name
    end
  end

  test "error_details: the driver's code and names, the errors inside, and nothing" do
    contract = read("error_details")
    assert Errors.Details.names() == contract["names"]

    for %{"name" => name, "chain" => chain, "expected" => expected} <- contract["cases"] do
      error =
        chain
        |> Enum.reverse()
        |> Enum.reduce(nil, fn fields, cause ->
          fields = Map.new(fields, fn {key, value} -> {String.to_existing_atom(key), value} end)
          struct(DriverError, Map.merge(fields, %{cause: cause, message: "x"}))
        end)

      assert Errors.details(error) == expected, name
    end

    long = %DriverError{message: "x", code: String.duplicate("c", 300)}
    assert String.length(Errors.details(long)["error.code"]) == contract["max_text"]

    for %{"name" => name, "errors" => inside, "message" => message, "expected" => expected} <-
          contract["groups"] do
      group = %GroupError{message: message, errors: Enum.map(inside, &%RuntimeError{message: &1})}
      assert Enum.map(Errors.exception_values(group), & &1["value"]) == expected, name
    end

    many = %GroupError{message: "all", errors: for(n <- 1..30, do: %RuntimeError{message: "#{n}"})}
    assert length(Errors.exception_values(many)) == contract["max_errors"]
    assert List.last(Errors.exception_values(many))["value"] == "all"

    assert [%{"type" => "Error", "value" => value}] = Errors.exception_values(nil)
    assert value == contract["nothing"] <> " (nil)"
  end

  test "burst: what goes, and what the SDK says it dropped" do
    %{"default" => default, "cases" => cases} = read("burst")
    assert {%{max: max, period: period}, []} = Burst.limits(nil)
    assert %{"max" => max, "period_ms" => period} == default

    for %{"name" => name, "limits" => limits, "logs" => logs, "flush_at" => flush_at} = c <- cases do
      {limits, []} = Burst.limits(max: limits["max"], period: limits["period_ms"])
      burst = Burst.new(limits, 0)
      levels = c["levels"] || Enum.map(logs, fn _log -> "info" end)

      logs =
        logs |> Enum.zip(levels) |> Enum.with_index() |> Enum.map(fn {{at, l}, i} -> {at, i, l} end)

      moments =
        if flush_at, do: Enum.sort_by([{flush_at, :flush, nil} | logs], &elem(&1, 0)), else: logs

      {kept, summaries} =
        Enum.reduce(moments, {[], []}, fn
          {_at, :flush, _level}, {kept, summaries} ->
            {kept, summaries ++ said("flush", Burst.drain(burst))}

          {at, i, level}, {kept, summaries} ->
            {keep?, dropped} = Burst.admit(burst, level in ["warn", "error"], at)
            {if(keep?, do: kept ++ [i], else: kept), summaries ++ said(i, dropped)}
        end)

      assert kept == c["kept"], name
      assert summaries == c["summaries"], name
    end
  end

  defp said(_before, 0), do: []
  defp said(before, dropped), do: [%{"before" => before, "dropped" => dropped}]

  test "breadcrumbs: the address of a step" do
    contract = read("breadcrumbs")

    for %{"name" => name, "input" => input, "expected" => expected, "full" => full} <-
          contract["urls"] do
      assert Outgoing.clean_url(input) == expected, name
      assert Outgoing.clean_url(input, true) == full, name
    end

    for "" <> host <- contract["secret_hosts"] do
      host = String.replace(host, "*", "team")
      assert Outgoing.clean_url("https://#{host}/a/b") == "https://#{host}/[redacted]"
    end

    Context.open()
    for n <- 1..200, do: Context.add(%{"message" => n})
    crumbs = Context.crumbs(Context.get())
    assert length(crumbs) == contract["max"]
    assert List.last(crumbs)["message"] == 200
    assert hd(crumbs)["message"] == 151
    Context.close()
  end

  test "targets: who gets the traceparent, and the variable" do
    %{"cases" => cases, "env" => env} = read("targets")

    for %{"name" => name, "url" => url, "targets" => targets, "expected" => expected} <- cases do
      {targets, []} = targets |> Enum.map(&pattern/1) |> Patterns.targets()
      assert Patterns.target?(targets, url) == expected, name
    end

    on_exit(fn -> System.delete_env("FITA_TRACE_PROPAGATION_TARGETS") end)

    for %{"name" => name, "env" => value, "code" => code, "expected" => expected} = c <- env do
      if value,
        do: System.put_env("FITA_TRACE_PROPAGATION_TARGETS", value),
        else: System.delete_env("FITA_TRACE_PROPAGATION_TARGETS")

      opts = [key: @key, release: "r", trace_propagation_targets: code]
      {:ok, config, notes} = Config.resolve(opts)
      assert config.trace_propagation_targets == expected, name
      assert Enum.any?(notes, &(&1 =~ "trace_propagation_targets")) == (c["warns"] || false), name
    end
  end

  defp pattern(%{"regex" => source}), do: Regex.compile!(source)
  defp pattern(text), do: text

  test "ignore_errors" do
    for %{"name" => name, "patterns" => patterns, "error" => error, "ignored" => ignored} <-
          read("ignore_errors")["cases"] do
      {patterns, []} = patterns |> Enum.map(&pattern/1) |> Patterns.errors()
      assert Patterns.ignored?(patterns, error["type"], error["message"]) == ignored, name
    end
  end

  test "heartbeats: the check-in of each case", %{fake: fake, key: key} do
    start(fake)

    for %{"name" => name, "slug" => slug, "expected" => expected} = c <-
          read("heartbeats")["cases"] do
      before = length(FakeFita.requests(fake, "/api/1/envelope/"))
      status = if c["status"] == "error", do: :error, else: :ok
      assert FitaSh.heartbeat(slug, status, duration: c["duration_ms"]) == :ok
      assert FitaSh.flush(2000)
      sent = fake |> FakeFita.requests("/api/1/envelope/") |> Enum.drop(before)

      case expected do
        nil ->
          assert sent == [], name

        expected ->
          assert [%{body: body, headers: headers}] = sent
          assert headers["x-sentry-auth"] =~ key or headers["authorization"] =~ key
          assert [header, item, check_in, ""] = String.split(body, "\n")
          assert %{"sdk" => %{"name" => _}, "sent_at" => _} = JSON.decode!(header)
          assert JSON.decode!(item) == %{"type" => "check_in"}
          check_in = JSON.decode!(check_in)
          assert check_in["check_in_id"] =~ ~r/^[0-9a-f]{32}$/
          assert %{"environment" => "production", "release" => "test"} = check_in
          assert Map.drop(check_in, ~w(check_in_id environment release)) == expected, name
      end
    end

    assert Enum.any?(warnings(), &(&1 =~ "heartbeat needs the heartbeat's slug"))
  end

  test "sending: errors go together, and all of them arrive when the app closes", %{fake: fake} do
    %{"case" => %{"errors" => n, "answer_ms" => answer, "within_ms" => within}} = read("sending")

    FakeFita.respond(fake, "/api/1/envelope/", {:after, answer, {200, [], "{}"}})

    start(fake)
    for i <- 1..n, do: FitaSh.capture_error(%RuntimeError{message: "error #{i}"})
    assert FitaSh.close(within)
    assert length(FakeFita.requests(fake, "/api/1/envelope/")) == n
  end
end
