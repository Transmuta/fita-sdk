defmodule FitaSh.OptionsTest do
  @moduledoc "The options and the calls a server SDK has besides the basic ones, end to end."
  use FitaSh.Case, async: false

  alias FitaSh.{Client, Config, Guard, Metrics}

  @key "fita_br_sec_test1234567890"

  defp resolve(opts), do: Config.resolve([key: @key, release: "r"] ++ opts)
  defp logs(fake), do: FitaSh.flush(2000) && items(FakeFita.requests(fake, "/v1/logs"))

  defp errors(fake) do
    assert FitaSh.flush(2000)
    fake |> FakeFita.requests("/api/1/envelope/") |> Enum.map(&envelope_event/1)
  end

  defp flag(key, extra \\ %{}) do
    everyone = %{"who" => %{"kind" => "everyone"}, "percent" => 100, "split" => %{"on" => 100}}

    Map.merge(
      %{
        "key" => key,
        "on" => true,
        "fallback" => "off",
        "variants" => [%{"key" => "on", "value" => "</script><b>&"}, %{"key" => "off"}],
        "rules" => [everyone]
      },
      extra
    )
  end

  defp rules(fake, body) do
    FakeFita.respond(fake, "/v1/flags/rules", {200, [{"etag", "\"v2\""}], JSON.encode!(body)})
  end

  describe "a wrong value of an option" do
    test "warns, and the default is used" do
      for {opts, text, name, value} <- [
            {[flags_interval: 0], "flags_interval 0 is outside 1000 to 3600000; using 1000",
             :flags_interval, 1000},
            {[flags_interval: 9_999_999], "using 3600000", :flags_interval, 3_600_000},
            {[flags_interval: :infinity], "flags_interval :infinity isn't a number",
             :flags_interval, 30_000},
            {[buffer_bytes: -1], "buffer_bytes -1", :buffer_bytes, 10 * 1024 * 1024},
            {[burst: 7], "burst must be false or", :burst, %{max: 10_000, period: 5000}},
            {[burst: [max: 1.5]], "burst must be false or", :burst, %{max: 10_000, period: 5000}},
            {[burst: [maximum: 1]], "burst must be false or", :burst, %{max: 10_000, period: 5000}},
            {[ignore_errors: "x"], "ignore_errors must be a list", :ignore_errors, []},
            {[ignore_errors: ["x", 7]], "the other items are left out", :ignore_errors, ["x"]},
            {[keep_properties: "plan"], "keep_properties must be a list of texts", :keep_properties,
             []},
            {[keep_properties: [:plan, 7]], "keep_properties takes texts", :keep_properties,
             ["plan"]},
            {[breadcrumbs: "yes"], "breadcrumbs must be true, false", :breadcrumbs,
             %{on: true, full_paths: false}},
            {[breadcrumbs: [paths: 1]], "breadcrumbs must be true, false", :breadcrumbs,
             %{on: true, full_paths: false}},
            {[trace_propagation_targets: %{}], "trace_propagation_targets must be a list",
             :trace_propagation_targets, []},
            {[ignore_static_assets: "no"], "ignore_static_assets \"no\" isn't true or false",
             :ignore_static_assets, true},
            {[capture_user: 1], "capture_user 1 isn't true or false", :capture_user, true},
            {[before_send: "x"], "before_send must be a function", :before_send, nil}
          ] do
        assert {:ok, config, [warning]} = resolve(opts)
        assert warning =~ text
        assert Map.fetch!(config, name) == value, inspect(opts)
      end

      assert {:ok, _config, [warning]} = resolve(ignore_paths: :health)
      assert warning =~ "ignore_paths must be a list of texts"
      assert {:ok, _config, [warning]} = resolve(redact: "cpf")
      assert warning =~ "redact must be a list"
    end

    test "the right ones don't" do
      assert {:ok, config, []} =
               resolve(
                 flags_interval: 1000,
                 burst: false,
                 ignore_errors: ["x", ~r/y/],
                 keep_properties: ["plan"],
                 breadcrumbs: true,
                 ignore_paths: ["/ping"],
                 redact: %{fields: ["x"]},
                 trace_propagation_targets: ["*.internal"],
                 before_send: & &1
               )

      assert %{burst: %{max: 0}, flags_interval: 1000, keep_properties: ["plan"]} = config
    end
  end

  test "burst: over the cap the logs stop, the SDK says how many, and the warnings count apart", %{
    fake: fake
  } do
    start(fake, burst: [max: 5, period: 60_000])
    for n <- 1..20, do: FitaSh.info("info #{n}")
    for n <- 1..3, do: FitaSh.warn("warn #{n}")
    assert FitaSh.flush(2000)
    logs = logs(fake)
    assert Enum.count(logs, &(&1["level"] == "info")) == 5
    assert Enum.count(logs, &(&1["message"] =~ "warn ")) == 3
    assert [said] = Enum.filter(logs, &is_map_key(&1, "fita.dropped"))
    assert said["message"] == "fita: 15 logs dropped by the burst cap"
    assert %{"fita.dropped" => 15, "level" => "warn", "service" => "test"} = said
    assert Enum.any?(warnings(), &(&1 =~ "15 logs dropped by the burst cap (the burst option)"))
  end

  test "burst: many processes at once don't go over the cap", %{fake: fake} do
    start(fake, burst: [max: 100, period: 60_000])
    1..50 |> Task.async_stream(fn _ -> for n <- 1..20, do: FitaSh.info("#{n}") end) |> Stream.run()
    logs = logs(fake)
    assert length(logs) == 101
    assert Enum.find_value(logs, & &1["fita.dropped"]) == 900
  end

  test "ignore_errors: what matches doesn't go, and capture_error gives nothing back", %{fake: fake} do
    start(fake, ignore_errors: ["RuntimeError: the user left", ~r/^timeout after \d+/])
    assert FitaSh.capture_error(%RuntimeError{message: "the user left"}) == nil
    assert FitaSh.capture_error(%ArgumentError{message: "timeout after 30 ms"}) == nil
    assert is_binary(FitaSh.capture_error(%ArgumentError{message: "the user left"}))
    assert [event] = errors(fake)
    assert [%{"type" => "ArgumentError"}] = event["exception"]["values"]
  end

  test "keep_properties: identify sends the named ones, and the flags see them all", %{fake: fake} do
    pro = %{
      "who" => %{"kind" => "property", "property" => "seats", "value" => "3"},
      "percent" => 100
    }

    rules(fake, %{"flags" => [flag("a", %{"rules" => [Map.put(pro, "split", %{"on" => 100})]})]})
    start(fake, keep_properties: ["plan"])
    assert FitaSh.ready(2000)

    FitaSh.with_user("u1", %{company: "Shop X"}, fn ->
      FitaSh.identify("u1", email: "ana@example.com", properties: %{plan: "pro", seats: "3"})
      assert %{company: "Shop X", properties: %{"seats" => "3"}} = FitaSh.Scope.get().user
    end)

    FitaSh.identify(nil)
    assert FitaSh.flush(2000)
    assert [identified] = items(FakeFita.requests(fake, "/v1/events"))

    assert identified["traits"] == %{
             "email" => "ana@example.com",
             "properties" => %{"plan" => "pro"}
           }

    assert Enum.any?(warnings(), &(&1 =~ "identify needs the user's id"))
  end

  describe "the flags for the page" do
    test "all of them, or only the browser's, without exposure and safe in the HTML", %{fake: fake} do
      rules(fake, %{
        "schema" => 1,
        "flags" => [
          flag("page", %{"client_side" => true}),
          flag("server", %{"client_side" => false})
        ]
      })

      start(fake)
      assert FitaSh.ready(2000)

      FitaSh.with_user("u1", fn ->
        value = "</script><b>&"
        on = %{variant: "on", value: value}
        assert FitaSh.get_all_flags() == %{"page" => on, "server" => on}
        assert FitaSh.get_browser_flags() == %{"page" => on}
        html = FitaSh.to_html_json(FitaSh.get_browser_flags())
        refute html =~ "<" or html =~ ">" or html =~ "&"
        assert JSON.decode!(html) == %{"page" => %{"variant" => "on", "value" => value}}
        FitaSh.info("no variant of a flag nobody checked")
      end)

      assert FitaSh.flush(2000)
      assert FakeFita.requests(fake, "/v1/events") == []
      assert [log] = logs(fake)
      refute is_map_key(log, "flag.page")
    end

    test "a Fita that doesn't say which ones gives none, with a warning", %{fake: fake} do
      rules(fake, %{"flags" => [flag("a")]})
      start(fake)
      assert FitaSh.ready(2000)
      assert FitaSh.get_browser_flags() == %{}
      assert map_size(FitaSh.get_all_flags()) == 1
      assert Enum.any?(warnings(), &(&1 =~ "which flags the browser may see"))
    end

    test "without the rules, none; and what JSON can't write is null" do
      assert FitaSh.get_all_flags() == %{}
      assert FitaSh.to_html_json({:a, self()}) == "null"
      assert FitaSh.to_html_json("a\u2028b\u2029<") == ~S("a\u2028b\u2029\u003c")
    end
  end

  test "rules in a newer shape aren't used: the last ones stay, with a warning", %{fake: fake} do
    rules(fake, %{"schema" => 1, "flags" => [flag("a")]})
    start(fake)
    assert FitaSh.ready(2000)
    rules(fake, %{"schema" => 2, "flags" => []})
    refetch_rules()
    assert Enum.any?(warnings(1000), &(&1 =~ "in a format this version of the SDK doesn't know"))
    assert FitaSh.flag("a", false)
    # the ETag of the refused ones isn't kept: a 304 would hide the next ones
    refetch_rules()
    requests = FakeFita.wait(fake, "/v1/flags/rules", 3)
    assert List.last(requests).headers["if-none-match"] == "\"v2\""
    assert :sys.get_state(FitaSh.Rules).backoff == 0
  end

  test "an event's name is a text or an atom, as a flag's and a metric's", %{fake: fake} do
    start(fake)
    for name <- ["seen", :bought, "", nil, true, 7], do: FitaSh.track(name)
    assert FitaSh.flush(2000)
    events = items(FakeFita.requests(fake, "/v1/events"))
    assert Enum.map(events, & &1["name"]) == ["seen", "bought"]
  end

  test "the exposure is one per variant: a user that changes side counts again", %{fake: fake} do
    rules(fake, %{"flags" => [flag("a")]})
    start(fake)
    assert FitaSh.ready(2000)
    check = fn -> FitaSh.with_user("u1", fn -> FitaSh.flag("a", false) end) end
    assert for(_ <- 1..2, do: check.()) == [true, true]
    rules(fake, %{"flags" => [flag("a", %{"on" => false})]})
    refetch_rules()
    Process.sleep(200)
    refute check.()
    assert FitaSh.flush(2000)
    assert ["on", "off"] = Enum.map(items(FakeFita.requests(fake, "/v1/events")), & &1["variant"])
  end

  test "with_user of nobody only runs, and leaves the user of outside", %{fake: fake} do
    start(fake)

    FitaSh.with_user("u1", fn ->
      for nobody <- [nil, "", "  ", "undefined", "null", %{id: 1}, [], 1.5, true] do
        assert FitaSh.with_user(nobody, fn -> FitaSh.Scope.get().user.id end) == "u1"
      end
    end)

    assert FitaSh.with_user(nil, fn -> FitaSh.Scope.get() end) == nil

    assert FitaSh.with_user(7, [email: "a@shop.example"], fn -> FitaSh.Scope.get().user end) == %{
             id: "7",
             email: "a@shop.example"
           }
  end

  describe "with_heartbeat" do
    defp check_ins(fake) do
      assert FitaSh.flush(2000)

      for %{body: body} <- FakeFita.requests(fake, "/api/1/envelope/") do
        [_header, _item, check_in, ""] = String.split(body, "\n")
        JSON.decode!(check_in)
      end
    end

    test "says how it went, and gives back what the function gives, or its error", %{fake: fake} do
      start(fake)
      task = Task.async(fn -> :later end)

      for {n, fun, status} <- [
            {1, fn -> :done end, "ok"},
            {2, fn -> {:ok, 1} end, "ok"},
            {3, fn -> {:error, :refused} end, "error"},
            {4, fn -> :error end, "error"},
            {5, fn -> {:cancel, "x"} end, "ok"},
            {6, fn -> {:snooze, 60} end, "ok"},
            # what it returns is never run or waited for
            {7, fn -> Stream.map([1], fn _ -> flunk("ran") end) end, "ok"},
            {8, fn -> task end, "ok"}
          ] do
        assert FitaSh.with_heartbeat("job-#{n}", fun) |> then(&(is_struct(&1) or &1 == fun.()))
        assert Enum.find(check_ins(fake), &(&1["monitor_slug"] == "job-#{n}"))["status"] == status
      end

      assert Task.await(task) == :later
      assert_raise RuntimeError, "x", fn -> FitaSh.with_heartbeat("raised", fn -> raise "x" end) end
      assert catch_throw(FitaSh.with_heartbeat("thrown", fn -> throw(:x) end)) == :x
      assert catch_exit(FitaSh.with_heartbeat("exited", fn -> exit(:x) end)) == :x
      assert catch_exit(FitaSh.with_heartbeat("normal", fn -> exit(:normal) end)) == :normal
      by_slug = Map.new(check_ins(fake), &{&1["monitor_slug"], &1["status"]})

      assert %{"raised" => "error", "thrown" => "error", "exited" => "error", "normal" => "ok"} =
               by_slug
    end

    test "measures how long it took", %{fake: fake} do
      start(fake)
      FitaSh.with_heartbeat(:backup, fn -> Process.sleep(60) end)
      assert [%{"monitor_slug" => "backup", "duration" => took}] = check_ins(fake)
      assert took >= 0.05 and took < 2
    end
  end

  test "the static files and the probes are out of the metrics of the requests", %{fake: fake} do
    start(fake)

    for path <- ["/assets/app.js", "/health", "/orders/7"] do
      conn = %{method: "GET", request_path: path, status: 200}
      FitaSh.Requests.handle([:bandit, :request, :start], %{}, %{conn: conn}, nil)
      FitaSh.Requests.handle([:bandit, :request, :stop], %{duration: 1000}, %{conn: conn}, nil)
    end

    assert [%{data: %{"count" => count}}] =
             for(
               p <- FitaSh.flush(2000) && points(FakeFita.requests(fake, "/v1/metrics")),
               p.name == "http.server.request.duration",
               do: p
             )

    assert count in [1, "1"]
    assert Metrics.running() != nil
  end

  describe "a call before the SDK starts" do
    setup do
      asked = {Client, :asked}
      before = :persistent_term.get(asked, false)
      :persistent_term.erase(asked)
      on_exit(fn -> :persistent_term.put(asked, before) end)
    end

    test "warns once, and says which call it was" do
      FitaSh.info("lost")
      FitaSh.track("lost")
      assert FitaSh.flag("a", true)
      assert [warning] = warnings()
      assert warning =~ "FitaSh.info was used before FitaSh.init"
    end

    test "after init, even when it stays off, silence", %{fake: fake} do
      start(fake, enabled: false)
      warnings()
      FitaSh.info("x")
      assert warnings() == []
    end
  end

  test "a warning without the application, whose table doesn't exist, goes once" do
    topic = "no-table-#{System.unique_integer()}"
    Application.stop(:fita_sh)
    Guard.warn(topic, "one")
    Guard.warn(topic, "one")
    assert ["[fita] one"] = warnings()
  after
    {:ok, _} = Application.ensure_all_started(:fita_sh)
  end

  test "what the app says of the user twice: the new properties join the others", %{fake: fake} do
    start(fake, keep_properties: ["plan", "seats"])

    user =
      FitaSh.with_user("u1", %{company: :acme, properties: %{plan: :free, seats: 1}}, fn ->
        FitaSh.identify("u1", %{company: "other", properties: %{plan: "pro"}})
        FitaSh.Scope.get().user
      end)

    assert %{company: "other", properties: %{"plan" => "pro", "seats" => 1}} = user
  end

  test "an address that isn't one has no step, and one that can't be decoded is still read" do
    assert Enum.map(["/orders/7", "http:///orders", "nope"], &FitaSh.Outgoing.clean_url/1) ==
             ["", "", ""]

    refute FitaSh.Routine.left_out?(nil, "GET", "/%zz")
    assert FitaSh.Routine.left_out?(nil, "GET", "/healthz")
    refute FitaSh.Patterns.target?(["stock.internal"], nil)
  end

  test "a count of tokens in a text goes out with a sign or a fraction, and nothing else does" do
    clean = &FitaSh.Redact.text(&1, FitaSh.Redact.policy())

    for number <- ["-3", "1.5", "812"],
        do: assert(clean.("tokens=" <> number) == "tokens=" <> number)

    for other <- ["1.5.2", "-", ".5"], do: assert(clean.("tokens=" <> other) == "tokens=[redacted]")
  end

  test "capturing nothing says so", %{fake: fake} do
    start(fake)
    assert is_binary(FitaSh.capture_error(nil))
    assert [%{"exception" => %{"values" => [value]}}] = errors(fake)
    assert %{"type" => "Error", "value" => "No error was given (nil)"} = value
  end
end
