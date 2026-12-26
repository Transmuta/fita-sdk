defmodule FitaSh.ContextTest do
  @moduledoc "What goes with everything inside a request: the fields, the breadcrumbs, and the error that leaves a block."
  use FitaSh.Case, async: false

  require Logger

  alias FitaSh.{Capture, Context, Integrations, Outgoing}

  setup %{fake: fake} do
    on_exit(fn -> Context.close() end)
    start(fake)
    :ok
  end

  defp logs(fake) do
    assert FitaSh.flush(2000)
    items(FakeFita.requests(fake, "/v1/logs"))
  end

  defp errors(fake) do
    assert FitaSh.flush(2000)
    fake |> FakeFita.requests("/api/1/envelope/") |> Enum.map(&envelope_event/1)
  end

  defp steps(event),
    do: for(c <- get_in(event, ["breadcrumbs", "values"]) || [], do: c["message"] || c["data"])

  defp event(name, meta), do: Integrations.handle(name, %{}, meta, nil)

  defp conn(method, agent \\ "Mozilla/5.0 (iPhone) Mobile"),
    do: %{method: method, req_headers: [{"user-agent", agent}], request_path: "/orders/88231"}

  describe "with_fields" do
    test "the fields go on the logs and the errors inside, the inner ones and the call's win", %{
      fake: fake
    } do
      result =
        FitaSh.with_fields(%{order: 1, step: "a"}, fn ->
          FitaSh.with_fields([step: "b"], fn -> FitaSh.info("in", %{other: 2}) end)
          FitaSh.info("out", %{order: 3})
          Logger.info("by the logger")
          FitaSh.capture_error(%RuntimeError{message: "x"}, %{step: "c"})
          :done
        end)

      FitaSh.info("after")
      assert result == :done
      logs = Map.new(logs(fake), &{&1["message"], &1})
      assert %{"order" => 1, "step" => "b", "other" => 2} = logs["in"]
      assert %{"order" => 3, "step" => "a"} = logs["out"]
      assert %{"order" => 1} = logs["by the logger"]
      refute is_map_key(logs["after"], "order")
      assert [%{"extra" => %{"order" => 1, "step" => "c"}}] = errors(fake)
    end

    test "no field passes for one of the SDK's own, and the policy hides what it has to", %{
      fake: fake
    } do
      FitaSh.with_fields(%{service: "other", password: "x"}, fn -> FitaSh.info("x") end)
      assert [%{"service" => "test", "password" => "[redacted]"}] = logs(fake)
    end
  end

  describe "the error itself in the place of the fields" do
    test "goes with its type, message, details and what caused it", %{fake: fake} do
      error = %FitaSh.DriverError{
        message: "refused",
        code: "E1",
        cause: %RuntimeError{message: "deep"}
      }

      FitaSh.error("charge failed", error)
      Logger.error("by the logger", error: error)
      FitaSh.info("in a field", %{reason: error})
      logs = Map.new(logs(fake), &{&1["message"], &1})

      assert %{"code" => "E1", "message" => "refused", "cause" => cause} =
               logs["charge failed"]["error"]

      assert cause == %{"type" => "RuntimeError", "message" => "deep"}
      assert logs["by the logger"]["error"]["type"] =~ "DriverError"
      assert logs["in a field"]["reason"]["cause"] == cause
    end
  end

  describe "the breadcrumbs" do
    test "the logs before the error go with it, without their fields, and nothing outside a request",
         %{
           fake: fake
         } do
      FitaSh.info("before everything")
      FitaSh.capture_error(%RuntimeError{message: "outside"})

      FitaSh.with_user("u1", fn ->
        FitaSh.debug("too low to send")
        FitaSh.info("priced\n  the cart", %{total: 10})
        FitaSh.warn(String.duplicate("x", 400))
        FitaSh.capture_error(%RuntimeError{message: "inside"})
      end)

      events = Map.new(errors(fake), &{hd(&1["exception"]["values"])["value"], &1})
      refute is_map_key(events["outside"], "breadcrumbs")
      assert [first, second] = events["inside"]["breadcrumbs"]["values"]
      assert %{"category" => "log", "level" => "info", "message" => "priced the cart"} = first
      assert is_float(first["timestamp"])
      refute is_map_key(first, "data")
      assert %{"level" => "warning", "message" => long} = second
      assert String.length(long) == 300
    end

    test "each request starts its own, in a process that serves several", %{fake: fake} do
      for {n, order} <- [{1, "a"}, {2, "b"}] do
        event([:bandit, :request, :start], %{conn: conn("POST")})
        event([:phoenix, :endpoint, :start], %{conn: conn("POST")})
        event([:phoenix, :router_dispatch, :start], %{route: "/orders/:id"})
        FitaSh.info("step #{order}")
        FitaSh.track("paid #{order}")
        FitaSh.capture_error(%RuntimeError{message: "e#{n}"})
        event([:bandit, :request, :stop], %{conn: conn("POST")})
      end

      FitaSh.capture_error(%RuntimeError{message: "e3"})
      FitaSh.track("outside")
      [first, second, outside] = Enum.sort_by(errors(fake), &hd(&1["exception"]["values"])["value"])
      assert steps(first) == ["step a"]
      assert steps(second) == ["step b"]
      assert second["request"] == %{"method" => "POST", "url" => "/orders/:id"}
      refute is_map_key(outside, "request") or is_map_key(outside, "breadcrumbs")

      tracked = Map.new(items(FakeFita.requests(fake, "/v1/events")), &{&1["name"], &1["path"]})
      assert tracked == %{"paid a" => "/orders/:id", "paid b" => "/orders/:id", "outside" => nil}
    end

    test "the crash the server logs after the request still has them", %{fake: fake} do
      event([:bandit, :request, :start], %{conn: conn("GET")})
      FitaSh.info("the last step")
      event([:bandit, :request, :exception], %{conn: conn("GET")})
      Capture.automatic(%RuntimeError{message: "crash"}, %{}, [])
      assert [%{"request" => %{"method" => "GET"}} = event] = errors(fake)
      assert steps(event) == ["the last step"]
    end

    test "the calls of Finch and Tesla are steps, once each, with the clean address", %{fake: fake} do
      handle = &Outgoing.handle(&1, %{}, &2, nil)

      finch = %{
        scheme: :https,
        host: "pay.example.com",
        port: 443,
        path: "/v1/charges/7",
        method: "POST"
      }

      env = %{
        method: :get,
        url: "https://ana:pw@api.shop.example/users/ana@example.com?token=abc",
        status: 503
      }

      FitaSh.with_fields(%{}, fn ->
        handle.([:finch, :request, :start], %{request: finch})
        handle.([:finch, :recv, :stop], %{request: finch, status: 402})
        handle.([:finch, :request, :stop], %{request: finch, result: {:ok, :acc}})
        handle.([:finch, :request, :start], %{request: finch})
        handle.([:finch, :request, :stop], %{request: finch, result: {:error, :timeout}})
        handle.([:tesla, :request, :start], %{env: env})
        handle.([:tesla, :request, :stop], %{env: env})
        # Tesla over Finch
        handle.([:tesla, :request, :start], %{env: env})
        handle.([:finch, :request, :start], %{request: finch})
        handle.([:finch, :request, :stop], %{request: finch, result: {:ok, %{status: 200}}})
        handle.([:tesla, :request, :stop], %{env: env})
        handle.([:finch, :request, :stop], :not_even_a_map)
        FitaSh.capture_error(%RuntimeError{message: "x"})
      end)

      charge = %{"method" => "POST", "url" => "https://pay.example.com/v1/charges/7"}
      assert [event] = errors(fake)

      assert steps(event) == [
               Map.put(charge, "status_code", 402),
               charge,
               %{
                 "method" => "GET",
                 "url" => "https://api.shop.example/users/[redacted]",
                 "status_code" => 503
               },
               Map.put(charge, "status_code", 200)
             ]

      assert Enum.all?(event["breadcrumbs"]["values"], &(&1["category"] == "http"))
    end

    test "an event of a LiveView starts its own, and the trail of hours of socket stays capped", %{
      fake: fake
    } do
      socket = %{
        assigns: %{current_user: %{id: 7}},
        private: %{connect_info: %{user_agent: "iPad"}}
      }

      event([:phoenix, :live_view, :mount, :start], %{socket: %{socket | assigns: %{}}})
      event([:phoenix, :live_view, :mount, :stop], %{socket: socket})
      for n <- 1..500, do: FitaSh.info("message #{n}")
      assert length(Context.get().trail) <= 100
      FitaSh.capture_error(%RuntimeError{message: "1"})
      event([:phoenix, :live_view, :handle_event, :start], %{socket: socket})
      assert Context.device() == "tablet"
      FitaSh.info("clicked")
      FitaSh.capture_error(%RuntimeError{message: "2"})
      # somebody else in the same process
      event([:phoenix, :live_view, :handle_event, :start], %{
        socket: %{assigns: %{current_user: %{id: 8}}}
      })

      FitaSh.capture_error(%RuntimeError{message: "3"})

      [one, two, three] = Enum.sort_by(errors(fake), &hd(&1["exception"]["values"])["value"])
      assert length(steps(one)) == 50
      assert List.last(steps(one)) == "message 500"
      assert steps(two) == ["clicked"]
      assert steps(three) == []
      assert {two["user"]["id"], three["user"]["id"]} == {"7", "8"}
    end

    test "the first mount, inside the request of the page, keeps the request's", %{fake: fake} do
      event([:bandit, :request, :start], %{conn: conn("GET")})
      FitaSh.info("in the plug")
      event([:phoenix, :live_view, :mount, :start], %{socket: %{assigns: %{}}})
      FitaSh.capture_error(%RuntimeError{message: "x"})
      assert [event] = errors(fake)
      assert steps(event) == ["in the plug"]
    end

    test "each job has its own, and one inside a request gives the request's back", %{fake: fake} do
      event([:bandit, :request, :start], %{conn: conn("GET")})
      FitaSh.info("in the request")
      event([:oban, :job, :start], %{job: %{}})
      FitaSh.info("in the job")

      event([:oban, :job, :exception], %{
        job: %{},
        reason: %RuntimeError{message: "0 of the job"},
        kind: :error
      })

      FitaSh.capture_error(%RuntimeError{message: "2"})
      [job, request] = Enum.sort_by(errors(fake), &hd(&1["exception"]["values"])["value"])
      assert steps(job) == ["in the job"]
      assert steps(request) == ["in the request"]
    end

    test "off, or with the whole path", %{fake: fake} do
      FitaSh.close()
      reset()
      start(fake, breadcrumbs: false)

      FitaSh.with_user("u1", fn ->
        FitaSh.info("x") && FitaSh.capture_error(%RuntimeError{message: "x"})
      end)

      assert [event] = errors(fake)
      refute is_map_key(event, "breadcrumbs")

      assert {:ok, %{breadcrumbs: %{on: true, full_paths: true}}, []} =
               FitaSh.Config.resolve(
                 key: "fita_br_sec_test1234567890",
                 release: "r",
                 breadcrumbs: [full_paths: true]
               )
    end
  end

  describe "an awaited task" do
    test "inherits the fields and the steps, and keeps its own", %{fake: fake} do
      FitaSh.with_fields(%{order: 7}, fn ->
        FitaSh.info("before")

        Task.await(
          Task.async(fn ->
            FitaSh.info("in the task")
            FitaSh.capture_error(%RuntimeError{message: "1"})
          end)
        )

        [:ok] =
          [1] |> Task.async_stream(fn _ -> FitaSh.info("streamed") end) |> Enum.map(&elem(&1, 1))

        FitaSh.capture_error(%RuntimeError{message: "2"})
      end)

      [task, outside] = Enum.sort_by(errors(fake), &hd(&1["exception"]["values"])["value"])
      assert steps(task) == ["before", "in the task"]
      assert steps(outside) == ["before"]
      assert Enum.all?(logs(fake), &(&1["order"] == 7))
    end
  end

  describe "an error that leaves the block" do
    test "still goes with the user, the fields and the steps of where it happened", %{fake: fake} do
      for {n, crash} <- [
            {"raise", fn -> raise "boom raise" end},
            {"throw", fn -> throw({:boom, "throw"}) end},
            {"exit", fn -> exit({:boom, "exit"}) end}
          ] do
        {kind, reason, stack} =
          try do
            FitaSh.with_user("ana", fn ->
              FitaSh.with_fields(%{order: n}, fn -> FitaSh.info("step") && crash.() end)
            end)
          catch
            kind, reason -> {kind, reason, __STACKTRACE__}
          end

        # the stacktrace is the app's: the SDK's frames only go around it
        assert Enum.any?(stack, fn {module, _, _, _} -> module == __MODULE__ end)
        FitaSh.capture_error(Exception.normalize(kind, reason, stack), %{}, stacktrace: stack)
        FitaSh.capture_error(%RuntimeError{message: "other #{n}"})
      end

      {left, others} = Enum.split_with(errors(fake), &(&1["user"] != nil))
      assert length(left) == 3 and length(others) == 3
      assert Enum.sort(Enum.map(left, & &1["extra"]["order"])) == ["exit", "raise", "throw"]
      assert Enum.all?(left, &(&1["user"]["id"] == "ana" and steps(&1) == ["step"]))
      refute Enum.any?(others, &is_map_key(&1["extra"], "order"))
    end

    test "and only that one: an equal error of the next request isn't the same user's", %{
      fake: fake
    } do
      crash = fn -> FitaSh.with_user("ana", fn -> raise "same" end) end
      event([:bandit, :request, :start], %{conn: conn("GET")})
      assert_raise RuntimeError, crash
      event([:bandit, :request, :start], %{conn: conn("GET")})
      FitaSh.capture_error(%RuntimeError{message: "same"})
      assert [event] = errors(fake)
      refute is_map_key(event, "user")
    end
  end

  describe "the device" do
    test "of the request decides a flag, and the one the app says wins", %{fake: fake} do
      flag = %{
        "key" => "a",
        "on" => true,
        "fallback" => "off",
        "variants" => [%{"key" => "on"}, %{"key" => "off"}],
        "rules" => [
          %{
            "who" => %{"kind" => "device", "value" => "mobile"},
            "percent" => 100,
            "split" => %{"on" => 100}
          }
        ]
      }

      FakeFita.respond(fake, "/v1/flags/rules", {200, [], JSON.encode!(%{"flags" => [flag]})})
      # the fetch of the start has to be over: one asked for during it is ignored
      assert FitaSh.ready(2000)
      refetch_rules()
      assert Enum.any?(1..100, fn _ -> Process.sleep(20) && FitaSh.get_all_flags() != %{} end)
      event([:bandit, :request, :start], %{conn: conn("GET")})
      assert Context.device() == "mobile"
      in_request = FitaSh.with_user("u1", fn -> FitaSh.get_all_flags()["a"].variant end)

      said =
        FitaSh.with_user("u1", %{device: "desktop"}, fn -> FitaSh.get_all_flags()["a"].variant end)

      event([:bandit, :request, :stop], %{conn: conn("GET")})
      assert Context.device() == nil
      assert {in_request, said} == {"on", "off"}
    end
  end
end
