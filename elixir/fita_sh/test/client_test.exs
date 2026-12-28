defmodule FitaSh.ClientTest do
  use FitaSh.Case, async: false

  require Logger

  describe "logs" do
    test "go out in a batch, with the key in the header and never in the URL", %{
      fake: fake,
      key: key
    } do
      start(fake)
      FitaSh.info("first", %{order: 1})
      FitaSh.warn("second", order: 2)
      assert FitaSh.flush(2000)

      [request] = FakeFita.requests(fake, "/v1/logs")
      assert request.method == "POST"
      assert request.headers["authorization"] == "Bearer #{key}"
      assert request.headers["user-agent"] == "fita-sh-elixir/#{FitaSh.Client.version()}"
      assert request.headers["content-type"] == "application/json"
      refute String.contains?(request.target, key)

      assert [first, second] = items([request])

      assert %{"message" => "first", "level" => "info", "order" => 1, "service" => "test"} =
               first

      assert %{"message" => "second", "level" => "warn", "order" => 2, "env" => "production"} =
               second

      assert {:ok, _, _} = DateTime.from_iso8601(first["dt"])
    end

    test "the password and the CPF don't go out, even if before_send tries to put them back", %{
      fake: fake
    } do
      start(fake,
        before_send: fn item -> put_in(item, [:data, "token"], "returned-by-the-app") end
      )

      FitaSh.info("charging cpf 529.982.247-25", %{senha: "x", cpf: "529.982.247-25", order: 7})
      assert FitaSh.flush(2000)

      [log] = items(FakeFita.requests(fake, "/v1/logs"))
      assert log["message"] == "charging cpf [redacted]"
      assert log["senha"] == "[redacted]"
      assert log["cpf"] == "[redacted]"
      assert log["token"] == "[redacted]"
      assert log["order"] == 7
    end

    test "the app's own redact: lets an exact name through, a password's too, with a warning",
         %{
           fake: fake
         } do
      start(fake, redact: [fields: ["badge"], allow: ["cpf", "password"]])
      assert Enum.any?(warnings(), &String.contains?(&1, "redact allow lets password through"))

      FitaSh.info("x", %{cpf: "1", badge: "2", password: "3"})
      assert FitaSh.flush(2000)
      [log] = items(FakeFita.requests(fake, "/v1/logs"))
      assert %{"cpf" => "1", "badge" => "[redacted]", "password" => "3"} = log
    end

    test "a list in redact means extra fields", %{fake: fake} do
      start(fake, redact: ["badge", ~r/^internal_/])
      FitaSh.info("x", %{badge: 1, internal_a: 2, other: 3})
      assert FitaSh.flush(2000)
      [log] = items(FakeFita.requests(fake, "/v1/logs"))
      assert %{"badge" => "[redacted]", "internal_a" => "[redacted]", "other" => 3} = log
    end

    test "below the minimum level, nothing goes out", %{fake: fake} do
      start(fake, log_level: "warn")
      FitaSh.debug("no")
      FitaSh.info("no")
      FitaSh.error("yes")
      assert FitaSh.flush(2000)
      assert [%{"message" => "yes"}] = items(FakeFita.requests(fake, "/v1/logs"))
    end

    test "the app's Logger goes too, and the SDK's own warning doesn't come back to Fita", %{
      fake: fake
    } do
      start(fake)
      Logger.metadata(request_id: "r1")
      Logger.info("order #{88_231} confirmed", order: 88_231, senha: "x")
      FitaSh.Guard.warn("test:warning", "a warning from the SDK")
      assert FitaSh.flush(2000)

      logs = items(FakeFita.requests(fake, "/v1/logs"))
      assert [log] = logs

      assert %{
               "message" => "order 88231 confirmed",
               "logger" => "logger",
               "level" => "info",
               "order" => 88_231,
               "senha" => "[redacted]",
               "request_id" => "r1"
             } = log

      refute Map.has_key?(log, "pid")
    after
      Logger.metadata(request_id: nil)
    end

    test "close removes the Logger handler", %{fake: fake} do
      start(fake)
      assert Enum.any?(:logger.get_handler_ids(), &(&1 == :fita_sh))
      assert FitaSh.close(1000)
      refute Enum.any?(:logger.get_handler_ids(), &(&1 == :fita_sh))
    end
  end

  describe "errors" do
    test "go out in the Sentry envelope, with the chain, the user and the variant", %{
      fake: fake,
      key: key
    } do
      rules = %{
        "flags" => [
          %{
            "key" => "new-checkout",
            "kind" => "toggle",
            "on" => true,
            "fallback" => "off",
            "rest" => "off",
            "variants" => [
              %{"key" => "on", "value" => "true"},
              %{"key" => "off", "value" => "false"}
            ],
            "rules" => [
              %{"who" => %{"kind" => "everyone"}, "percent" => 100, "split" => %{"on" => 100}}
            ]
          }
        ]
      }

      FakeFita.respond(fake, "/v1/flags/rules", {200, [], JSON.encode!(rules)})
      start(fake, release: "r1")
      assert FitaSh.ready(2000)

      id =
        FitaSh.with_user("u1", fn ->
          FitaSh.identify("u1", %{email: "ana@example.com"})
          assert FitaSh.flag("new-checkout", false)

          try do
            raise FitaSh.ClientTest.GatewayError,
              message: "gateway down",
              cause: %RuntimeError{message: "database timeout"}
          rescue
            e -> FitaSh.capture_error(e, %{order: 88_231, senha: "x"}, stacktrace: __STACKTRACE__)
          end
        end)

      assert id =~ ~r/^[0-9a-f]{32}$/
      assert FitaSh.flush(2000)

      [request] = FakeFita.requests(fake, "/api/1/envelope/")
      assert request.headers["content-type"] == "application/x-sentry-envelope"
      assert request.headers["x-sentry-auth"] =~ "sentry_key=#{key}"
      assert request.headers["x-sentry-auth"] =~ "sentry_client=fita-sh-elixir/"
      refute Map.has_key?(request.headers, "authorization")

      event = envelope_event(request)
      assert event["event_id"] == id
      assert event["platform"] == "elixir"
      assert event["release"] == "r1"
      assert event["environment"] == "production"
      assert event["user"] == %{"id" => "u1", "email" => "ana@example.com"}
      assert event["tags"] == %{"service" => "test", "flag.new-checkout" => "on"}
      assert event["extra"] == %{"order" => 88_231, "senha" => "[redacted]"}

      assert [cause, error] = event["exception"]["values"]
      assert cause == %{"type" => "RuntimeError", "value" => "database timeout"}
      assert error["type"] == "FitaSh.ClientTest.GatewayError"
      assert error["value"] == "gateway down"
      assert error["mechanism"] == %{"type" => "generic", "handled" => true}

      frames = error["stacktrace"]["frames"]
      last = List.last(frames)
      assert last["filename"] =~ "client_test.exs"
      assert is_integer(last["lineno"])
      assert last["in_app"]

      assert Enum.all?(
               frames,
               &(Map.keys(&1) -- ["filename", "function", "module", "lineno", "in_app"] == [])
             )
    end

    test "without the rescue's stacktrace, the one of the caller goes", %{fake: fake} do
      start(fake)
      FitaSh.capture_error("something went wrong")
      assert FitaSh.flush(2000)
      [request] = FakeFita.requests(fake, "/api/1/envelope/")
      [value] = envelope_event(request)["exception"]["values"]
      assert value["type"] == "RuntimeError"
      assert value["value"] == "something went wrong"
      assert List.last(value["stacktrace"]["frames"])["filename"] =~ "client_test.exs"
    end

    test "a process that crashes becomes an unhandled error, through the crash report", %{
      fake: fake
    } do
      start(fake, capture_crashes: true)

      {:ok, pid} = Task.start(fn -> raise ArgumentError, "crashed on its own" end)
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, _}, 1000

      [request | _] = FakeFita.wait(fake, "/api/1/envelope/")
      [value] = envelope_event(request)["exception"]["values"]
      assert value["type"] == "ArgumentError"
      assert value["value"] == "crashed on its own"
      assert value["mechanism"] == %{"type" => "onuncaughtexception", "handled" => false}
    end

    test "with capture_crashes: false, a process that crashes is only a log", %{fake: fake} do
      start(fake, capture_crashes: false)

      {:ok, pid} = Task.start(fn -> raise ArgumentError, "crashed on its own" end)
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, _}, 1000

      [request | _] = FakeFita.wait(fake, "/v1/logs")
      assert request.body =~ "crashed on its own"
      assert FitaSh.flush(2000)
      assert FakeFita.requests(fake, "/api/1/envelope/") == []
    end
  end

  describe "flags" do
    @toggle %{
      "key" => "a",
      "kind" => "toggle",
      "on" => true,
      "fallback" => "off",
      "rest" => "off",
      "variants" => [%{"key" => "on", "value" => "true"}, %{"key" => "off", "value" => "false"}],
      "rules" => [%{"who" => %{"kind" => "everyone"}, "percent" => 100, "split" => %{"on" => 100}}]
    }

    test "answer right away: the fallback until the rules arrive, and then the rule", %{fake: fake} do
      FakeFita.respond(fake, "/v1/flags/rules", fn _req ->
        Process.sleep(200)
        {200, [], JSON.encode!(%{"flags" => [@toggle]})}
      end)

      start(fake)
      refute FitaSh.flag("a", false)
      assert FitaSh.variant("a", "x") == "x"
      assert FitaSh.ready(3000)
      assert FitaSh.flag("a", false)
      refute FitaSh.flag("does-not-exist", false)
      assert FitaSh.flag("does-not-exist", true)

      [rules] = FakeFita.requests(fake, "/v1/flags/rules")
      assert rules.query == "env=production"
      assert rules.headers["authorization"] =~ "Bearer "
    end

    test "a disabled flag returns the flag's fallback; the variant and the configuration come out right",
         %{
           fake: fake
         } do
      off = %{@toggle | "key" => "disabled", "on" => false}

      variants = %{
        @toggle
        | "key" => "color",
          "kind" => "variants",
          "variants" => [%{"key" => "blue"}, %{"key" => "green"}],
          "fallback" => "blue",
          "rules" => [
            %{"who" => %{"kind" => "everyone"}, "percent" => 100, "split" => %{"green" => 100}}
          ]
      }

      config = %{
        @toggle
        | "key" => "limit",
          "kind" => "config",
          "variants" => [%{"key" => "low", "value" => "10"}, %{"key" => "high", "value" => "99"}],
          "fallback" => "low",
          "rules" => [
            %{"who" => %{"kind" => "everyone"}, "percent" => 100, "split" => %{"high" => 100}}
          ]
      }

      FakeFita.respond(
        fake,
        "/v1/flags/rules",
        {200, [], JSON.encode!(%{"flags" => [off, variants, config]})}
      )

      start(fake)
      assert FitaSh.ready(2000)
      refute FitaSh.flag("disabled", true)
      assert FitaSh.variant("color", "x") == "green"
      assert FitaSh.variant("limit", "0") == "99"
    end

    test "inside with_user, the variant goes in the logs and the exposure goes out once per user",
         %{
           fake: fake
         } do
      FakeFita.respond(fake, "/v1/flags/rules", {200, [], JSON.encode!(%{"flags" => [@toggle]})})
      start(fake)
      assert FitaSh.ready(2000)

      for _ <- 1..3 do
        FitaSh.with_user("u1", fn ->
          assert FitaSh.flag("a", false)
          FitaSh.info("inside")
        end)
      end

      FitaSh.with_user(42, fn -> FitaSh.flag("a", false) end)
      FitaSh.info("outside")
      assert FitaSh.flush(2000)

      logs = items(FakeFita.requests(fake, "/v1/logs"))
      assert Enum.count(logs, &(&1["user_id"] == "u1" and &1["flag.a"] == "on")) == 3
      assert %{"message" => "outside"} = outside = List.last(logs)
      refute Map.has_key?(outside, "user_id")
      refute Map.has_key?(outside, "flag.a")

      exposures =
        items(FakeFita.requests(fake, "/v1/events")) |> Enum.filter(&(&1["type"] == "exposure"))

      assert [
               %{
                 "flag" => "a",
                 "variant" => "on",
                 "visitor_id" => "u1",
                 "person_id" => "u1",
                 "session_id" => "server"
               },
               %{"visitor_id" => "42"}
             ] = exposures
    end

    test "a rule that didn't change comes back as 304 through the ETag", %{fake: fake} do
      FakeFita.respond(fake, "/v1/flags/rules", fn req ->
        if req.headers["if-none-match"] == "\"v1\"",
          do: {304, [], ""},
          else: {200, [{"etag", "\"v1\""}], JSON.encode!(%{"flags" => [@toggle]})}
      end)

      start(fake)
      assert FitaSh.ready(2000)
      refetch_rules()
      [_first, second | _] = FakeFita.wait(fake, "/v1/flags/rules", 2)
      assert second.headers["if-none-match"] == "\"v1\""
      assert FitaSh.flag("a", false)
    end

    test "ready gives up at the timeout when Fita doesn't answer", %{fake: fake} do
      FakeFita.respond(fake, "/v1/flags/rules", {503, [], ""})
      start(fake)
      {time, result} = :timer.tc(fn -> FitaSh.ready(300) end)
      refute result
      assert time < 1_000_000
    end
  end

  describe "Analytics" do
    test "track and identify go out with the user of the request", %{fake: fake} do
      start(fake)

      FitaSh.with_user("u_4932", fn ->
        FitaSh.identify("u_4932", %{email: "ana@example.com", company: "Shop X"})
        FitaSh.track("purchased", %{revenue: 129.9, order: 88_231})
      end)

      FitaSh.track("anonymous")
      assert FitaSh.flush(2000)

      assert [identify, purchased, anonymous] = items(FakeFita.requests(fake, "/v1/events"))

      assert %{
               "type" => "identify",
               "traits" => %{"email" => "ana@example.com", "company" => "Shop X"},
               "visitor_id" => "u_4932",
               "session_id" => "server",
               "env" => "production"
             } = identify

      assert %{"type" => "event", "name" => "purchased", "properties" => %{"revenue" => 129.9}} =
               purchased

      assert %{"person_id" => "u_4932"} = purchased
      assert %{"visitor_id" => "server", "session_id" => "server"} = anonymous
      refute Map.has_key?(anonymous, "person_id")
    end
  end

  describe "the SDK doesn't get in the app's way" do
    test "without a key, it doesn't start and warns once; the calls do nothing", %{fake: fake} do
      FitaSh.init(host: fake.url)
      FitaSh.init(host: fake.url)
      assert Enum.count(warnings(), &String.contains?(&1, "no key")) == 1
      assert FitaSh.info("nothing") == :ok
      assert FitaSh.capture_error(%RuntimeError{message: "x"}) == nil
      refute FitaSh.flag("a", false)
      refute FitaSh.ready(10)
      assert FitaSh.flush(10)
      assert FitaSh.Client.config() == nil
    end

    test "the public API key doesn't start the SDK", %{fake: fake} do
      FitaSh.init(key: "fita_br_api_abc12345678", host: fake.url)
      assert Enum.any?(warnings(), &String.contains?(&1, "public API"))
      assert FitaSh.Client.config() == nil
    end

    test "refuses an HTTP host outside the machine itself", %{key: key} do
      FitaSh.init(key: key, host: "http://collector.example")
      assert Enum.any?(warnings(), &String.contains?(&1, "HTTPS"))
      assert FitaSh.Client.config() == nil
    end

    test "warns when the public key is used on the server", %{fake: fake} do
      start(fake, key: "fita_br_pub_abc12345678")
      assert Enum.any?(warnings(), &String.contains?(&1, "secret key"))
      assert FitaSh.Client.config() != nil
    end

    test "strange input and a before_send that raises don't take anything down", %{fake: fake} do
      start(fake, before_send: fn _item -> raise "I broke" end)
      assert FitaSh.info(%{no: "text"}, :not_a_field) == :ok

      assert FitaSh.info("tuple", %{t: {1, self(), make_ref()}, f: fn -> 1 end, b: <<255, 0>>}) ==
               :ok

      assert FitaSh.track(nil, nil) == :ok
      assert FitaSh.identify(%{}, nil) == :ok
      assert FitaSh.flag(nil, true) == true
      assert FitaSh.variant(123, "x") == "x"
      assert FitaSh.capture_error(nil) =~ ~r/^[0-9a-f]{32}$/
      assert FitaSh.with_user(nil, fn -> :ran end) == :ran
      assert FitaSh.with_user("u", :not_a_function) == nil
      assert FitaSh.flush(2000)
      assert Enum.any?(warnings(), &String.contains?(&1, "before_send"))
      logs = items(FakeFita.requests(fake, "/v1/logs"))
      assert Enum.any?(logs, &(&1["message"] == "tuple" and is_list(&1["t"])))
    end

    test "a before_send that doesn't return the item drops it", %{fake: fake} do
      start(fake, before_send: fn item -> if item.data["message"] != "secret", do: item end)
      FitaSh.info("secret")
      FitaSh.info("stays")
      assert FitaSh.flush(2000)
      assert [%{"message" => "stays"}] = items(FakeFita.requests(fake, "/v1/logs"))
    end

    test "the SDK called from inside before_send doesn't loop", %{fake: fake} do
      start(fake,
        before_send: fn item ->
          FitaSh.info("from inside")
          assert FitaSh.flag("a", true)
          item
        end
      )

      FitaSh.info("from outside")
      assert FitaSh.flush(2000)
      assert [%{"message" => "from outside"}] = items(FakeFita.requests(fake, "/v1/logs"))
    end

    test "the app's error inside with_user reaches the app", %{fake: fake} do
      start(fake)

      assert_raise RuntimeError, "from the app", fn ->
        FitaSh.with_user("u", fn -> raise "from the app" end)
      end

      assert FitaSh.Scope.get() == nil
    end

    test "the user doesn't leak to another process or stay afterwards", %{fake: fake} do
      start(fake)
      me = self()

      FitaSh.with_user("u1", fn ->
        spawn(fn -> send(me, {:other, FitaSh.Scope.get()}) end)
        assert FitaSh.Scope.get().user.id == "u1"
      end)

      assert_receive {:other, nil}
      assert FitaSh.Scope.get() == nil
    end

    test "a rejection from Fita warns once, with the reason, and doesn't retry the request", %{
      fake: fake
    } do
      FakeFita.respond(fake, "/v1/logs", {403, [], ~s({"error":{"code":"plan_without_logs"}})})
      start(fake)
      FitaSh.info("one")
      assert FitaSh.flush(2000)
      FitaSh.info("two")
      assert FitaSh.flush(2000)
      assert length(FakeFita.requests(fake, "/v1/logs")) == 2
      refusals = Enum.filter(warnings(), &String.contains?(&1, "plan_without_logs"))
      assert length(refusals) == 1
    end

    test "a redirect is a rejection: warns once and doesn't retry the request", %{fake: fake} do
      FakeFita.respond(fake, "/v1/logs", {302, [{"location", "https://other.example/v1/logs"}], ""})
      start(fake)
      FitaSh.info("one")
      assert FitaSh.flush(2000)
      Process.sleep(1200)
      assert length(FakeFita.requests(fake, "/v1/logs")) == 1
      assert [warning] = Enum.filter(warnings(), &String.contains?(&1, "redirected (302)"))
      assert warning =~ "isn't sent again"
    end

    test "without an answer, tries again honoring the Retry-After", %{fake: fake} do
      counter = :counters.new(1, [])

      FakeFita.respond(fake, "/v1/logs", fn _req ->
        :counters.add(counter, 1, 1)

        if :counters.get(counter, 1) == 1,
          do: {503, [{"retry-after", "1"}], ""},
          else: {202, [], ""}
      end)

      start(fake)
      FitaSh.info("insists")
      [first | _] = FakeFita.wait(fake, "/v1/logs", 1)
      [_, second] = FakeFita.wait(fake, "/v1/logs", 2)
      assert first.body == second.body
      assert FitaSh.flush(2000)
    end

    test "in development it writes to the console and sends nothing", %{fake: fake} do
      output =
        ExUnit.CaptureIO.capture_io(fn ->
          start(fake, env: :dev)
          FitaSh.info("console only")
          refute FitaSh.ready(10)
        end)

      assert output =~ "not sent"
      assert FitaSh.Client.config().env == "development"
      assert FitaSh.flush(500)
      assert FakeFita.requests(fake) == []
    end

    test "the environment variable wins over the code", %{fake: fake} do
      System.put_env("FITA_SERVICE", "from-env")
      System.put_env("FITA_RELEASE", "v9")

      try do
        start(fake, service: "from-code", release: "v1")
        FitaSh.info("x")
        assert FitaSh.flush(2000)

        assert [%{"service" => "from-env", "release" => "v9"}] =
                 items(FakeFita.requests(fake, "/v1/logs"))
      after
        System.delete_env("FITA_SERVICE")
        System.delete_env("FITA_RELEASE")
      end
    end

    test "the same warning goes out once a minute, even from several processes at once" do
      all = fn ->
        1..50
        |> Enum.map(fn _ -> Task.async(fn -> FitaSh.Guard.warn("test:once", "again") end) end)
        |> Task.await_many()

        Enum.count(warnings(), &String.contains?(&1, "again"))
      end

      assert all.() == 1
      assert all.() == 0
      [{key, at}] = :ets.lookup(:fita_sh_state, {:warned, "test:once"})
      :ets.insert(:fita_sh_state, {key, at - 61_000})
      assert all.() == 1
    end

    test "FITA_ENABLED=false turns it off without a warning", %{fake: fake} do
      System.put_env("FITA_ENABLED", "false")

      try do
        start(fake)
        assert FitaSh.Client.config() == nil
        assert warnings() == []
      after
        System.delete_env("FITA_ENABLED")
      end
    end

    test "after close, nothing goes out, and init doesn't turn it back on", %{fake: fake} do
      start(fake)
      FitaSh.info("before")
      assert FitaSh.close(2000)
      FitaSh.info("after")
      start(fake)
      assert Enum.any?(warnings(), &String.contains?(&1, "again"))
      Process.sleep(100)
      assert [%{"message" => "before"}] = items(FakeFita.requests(fake, "/v1/logs"))
    end
  end

  describe "the queue" do
    test "when full, drops debug first, and errors last" do
      {:ok, lane} =
        FitaSh.Lane.start_link(
          max_buffer: 1000,
          max_items: 1000,
          max_bytes: 1_000_000,
          interval: 60_000,
          send: fn _ -> {:retry, nil} end,
          on_dropped: fn _ -> :ok end
        )

      for p <- [3, 0, 1, 0, 2, 0], do: FitaSh.Lane.push(lane, String.duplicate("#{p}", 200), p)
      state = :sys.get_state(lane)
      priorities = state.items |> :queue.to_list() |> Enum.map(&elem(&1, 1))
      # the two oldest debug items leave; with the queue at 90% of the limit, the newest stays
      assert priorities == [3, 1, 2, 0]
      assert state.bytes <= 900
    end

    test "gathers and sends every 1 s, or right away at 500 items" do
      me = self()

      {:ok, lane} =
        FitaSh.Lane.start_link(
          interval: 1000,
          send: fn items -> send(me, {:sent, length(items)}) && :ok end
        )

      for i <- 1..500, do: FitaSh.Lane.push(lane, "#{i}", 1)
      assert_receive {:sent, 500}, 300
      FitaSh.Lane.push(lane, "x", 1)
      refute_receive {:sent, _}, 700
      assert_receive {:sent, 1}, 600
    end
  end

  defmodule GatewayError do
    defexception [:message, :cause]
  end
end
