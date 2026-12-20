defmodule FitaSh.MetricsTest do
  @moduledoc """
  The metrics through the whole SDK: what goes out to `/v1/metrics`, when it goes and what doesn't.
  """
  use FitaSh.Case, async: false

  alias FitaSh.{Metrics, Redact}

  @duration "http.server.request.duration"

  defp sent(fake), do: fake |> FakeFita.requests("/v1/metrics") |> points()
  defp names(points), do: points |> Enum.map(& &1.name) |> Enum.uniq() |> Enum.sort()
  defp named(points, name), do: Enum.filter(points, &(&1.name == name))

  describe "FitaSh.metric" do
    test "a thousand calls from ten processes become one point, as a delta, with the service and the key in the header",
         %{fake: fake, key: key} do
      start(fake, service: "shop", release: "2.14.1")
      before = System.os_time(:nanosecond)

      1..10
      |> Enum.map(fn _ ->
        Task.async(fn ->
          for _ <- 1..100, do: FitaSh.metric("orders", 1, %{gateway: "pix"}, type: :counter)
        end)
      end)
      |> Task.await_many()

      assert FitaSh.flush()
      assert [request] = FakeFita.requests(fake, "/v1/metrics")
      assert request.headers["authorization"] == "Bearer #{key}"
      assert [point] = sent(fake)
      assert %{name: "orders", kind: "sum", unit: "", labels: %{"gateway" => "pix"}} = point
      assert point.data["asDouble"] == 1000
      assert point.series["aggregationTemporality"] == 1
      assert point.series["isMonotonic"] == true
      {:ok, host} = :inet.gethostname()

      assert point.resource == %{
               "service.name" => "shop",
               "deployment.environment.name" => "production",
               "service.version" => "2.14.1",
               "host.name" => to_string(host)
             }

      assert point.scope["name"] == "fita-sh.elixir"
      started = String.to_integer(point.data["startTimeUnixNano"])
      ended = String.to_integer(point.data["timeUnixNano"])
      assert started <= ended and started > before - 1_000_000_000
      assert abs(System.os_time(:nanosecond) - ended) < 5_000_000_000
    end

    test "goes out on its own at the interval, and the next period starts over", %{fake: fake} do
      start(fake, metrics: :app, metrics_interval: 60, batch: [interval: 100])
      FitaSh.metric("queue", 3)
      FakeFita.wait(fake, "/v1/metrics")
      FitaSh.metric("orders", 2, %{}, type: :counter)
      FakeFita.wait(fake, "/v1/metrics", 2)
      assert [{"queue", 3}, {"orders", 2}] = for(p <- sent(fake), do: {p.name, p.data["asDouble"]})
    end

    test "the user and the flag don't become labels, the password doesn't go out, and before_send doesn't see it",
         %{
           fake: fake
         } do
      me = self()
      start(fake, before_send: fn item -> send(me, {:saw, item}) && item end)

      FitaSh.with_user("u_4932", fn ->
        FitaSh.metric("logins", 1, senha: "must-not-leak", customer: "529.982.247-25")
      end)

      FitaSh.flush()
      assert [%{labels: labels}] = sent(fake)
      assert labels == %{"senha" => "[redacted]", "customer" => "[redacted]"}
      refute inspect(FakeFita.requests(fake)) =~ "must-not-leak"
      refute_received {:saw, _}
    end

    test "with Fita down, the point waits in its queue, with the time the period closed",
         %{fake: fake} do
      start(fake, metrics: :app)
      FakeFita.respond(fake, "/v1/metrics", {503, [], ""})
      FitaSh.metric("queue", 3)
      closed = System.os_time(:nanosecond)
      refute FitaSh.flush(200)
      FakeFita.respond(fake, "/v1/metrics", {202, [], ""})
      Process.sleep(300)
      assert FitaSh.flush(3000)
      point = fake |> sent() |> List.last()
      assert point.data["asDouble"] == 3
      assert String.to_integer(point.data["timeUnixNano"]) - closed < 150_000_000
    end

    test "never raises, not even when off, and warns about what wasn't sent", %{fake: fake} do
      assert :ok = FitaSh.metric("queue", 1)
      start(fake)
      FitaSh.metric("a", 1, %{pid: self(), text: <<255, 0>>, gateway: :pix, data: ~D[2026-12-17]})
      for value <- ["7", nil, :infinity, Integer.pow(10, 400)], do: FitaSh.metric("b", value)
      for name <- [nil, "", "  ", 7, {:a}, <<255>>], do: FitaSh.metric(name, 1)
      for labels <- [nil, 7, [1, 2], "x"], do: FitaSh.metric("c", 1, labels)
      for opts <- [nil, 7, %{type: "counter"}, [1]], do: FitaSh.metric("d", 1, %{}, opts)
      FitaSh.metric("queue", 1)
      FitaSh.metric("queue", 2, %{}, type: :counter)
      FitaSh.metric("orders", -1, %{}, type: :counter)
      FitaSh.metric("huge", 1.7e308, %{}, type: :counter)
      FitaSh.metric("huge", 1.7e308, %{}, type: :counter)
      FitaSh.flush()

      warnings = warnings()

      for text <- [
            ~s("b" came without a number),
            ~s("queue" is a gauge, and a call asked for counter),
            ~s("orders" \(counter\) doesn't accept a negative value)
          ],
          do: assert(Enum.count(warnings, &(&1 =~ text)) == 1, "#{text}: #{inspect(warnings)}")

      refute Enum.any?(warnings, &(&1 =~ "internal error"))
      points = sent(fake)
      assert ["a", "c", "d", "huge", "queue", "\uFFFD"] = names(points)
      assert [%{labels: labels}] = named(points, "a")
      assert labels == %{"gateway" => "pix", "text" => "\uFFFD\0"}
      assert [%{data: %{"asDouble" => total}}] = named(points, "huge")
      assert total > 1.7e308
    end

    test "a label that changes on every call is capped, with a single warning, and nothing is lost",
         %{fake: fake} do
      start(fake, metrics: :app)

      1..7000
      |> Enum.chunk_every(700)
      |> Enum.map(fn ids ->
        Task.async(fn ->
          for id <- ids, do: FitaSh.metric("orders", 1, %{order: id}, type: :counter)
        end)
      end)
      |> Task.await_many(30_000)

      assert FitaSh.flush(5000)
      assert [_one_request] = FakeFita.requests(fake, "/v1/metrics")
      points = sent(fake)
      assert length(points) == 501
      assert points |> Enum.map(& &1.data["asDouble"]) |> Enum.sum() == 7000
      assert Enum.count(warnings(), &(&1 =~ "went over the limit")) == 1
    end
  end

  describe "the aggregator" do
    test "a type given as text works like the atom, and an unknown one is the default" do
      m = Metrics.new(Redact.policy())

      for type <- ["gauge", "counter", "histogram", "other"],
          do: Metrics.record(m, type, 2, %{}, type: type)

      kinds = Map.new(Metrics.drain(m), &{&1.name, &1.kind})

      assert kinds ==
               %{
                 "gauge" => :gauge,
                 "counter" => :counter,
                 "histogram" => :histogram,
                 "other" => :gauge
               }
    end

    test "a gauge beyond the limit is left out, on the first call and on the following ones" do
      m = Metrics.new(Redact.policy(), %{series_per_metric: 1})
      for value <- [1, 2, 2, 2], do: Metrics.record(m, "queue", value, %{name: value}, [])
      assert [%{labels: [{"name", "1"}], value: 1}] = Metrics.drain(m)
    end

    test "a metrics option of another shape warns, and an empty one says nothing" do
      assert {:all, [warning]} = Metrics.mode({:a}, nil, false)
      assert warning =~ "metrics {:a} doesn't exist"
      assert Metrics.mode(" ", nil, false) == {:all, []}
    end

    test "the count of the known series starts over after a day" do
      m = Metrics.new(Redact.policy(), %{series: 1, forget: 100})

      label = fn value ->
        Metrics.record(m, "p", 1, %{u: value}, type: :counter)
        [%{labels: [{_name, got}]}] = Metrics.drain(m)
        got
      end

      assert label.("1") == "1"
      assert label.("2") == "true"
      Process.sleep(120)
      # this send closes the day
      label.("1")
      assert label.("3") == "3"
    end

    test "calls and sends at the same time neither lose nor count twice" do
      m = Metrics.new(Redact.policy())
      me = self()

      writers =
        for g <- 1..8 do
          Task.async(fn ->
            for i <- 1..2000 do
              Metrics.record(m, "orders", 1, %{g: rem(i, 7)}, type: :counter)
              Metrics.record(m, "time", g / 10, %{}, type: :histogram, unit: "s")
              Metrics.record_request(m, "GET", "/orders/:id", 200, 0.1)
            end
          end)
        end

      reader = spawn_link(fn -> read(m, me, 0) end)
      Task.await_many(writers, 60_000)
      send(reader, :stop)
      assert_receive {:total, total}, 5000
      assert total == 8 * 2000 * 3
    end

    test "the calling process can die: the sum isn't its own" do
      m = Metrics.new(Redact.policy())

      {pid, ref} =
        spawn_monitor(fn ->
          Metrics.record(m, "orders", 1, %{}, type: :counter)
          exit(:kill)
        end)

      assert_receive {:DOWN, ^ref, :process, ^pid, _}
      assert [%{value: 1}] = Metrics.drain(m)
    end

    test "the sum of floating-point numbers doesn't pile up the error of each one" do
      m = Metrics.new(Redact.policy())
      for _ <- 1..10, do: Metrics.record(m, "reais", 0.1, %{}, type: :counter)
      for v <- [1.0e300, 1.0e-3, 9.1e15], do: Metrics.record(m, "range", v, %{}, type: :counter)
      points = Map.new(Metrics.drain(m), &{&1.name, &1.value})
      assert points["reais"] == 1
      assert_in_delta points["range"] / 1.0e300, 1.0, 1.0e-9
    end
  end

  defp read(m, parent, total) do
    total =
      Enum.reduce(Metrics.drain(m), total, fn
        %{kind: :histogram, count: n}, acc -> acc + n
        %{value: v}, acc -> acc + v
      end)

    receive do
      :stop -> send(parent, {:total, Enum.reduce(Metrics.drain(m), total, &(&2 + amount(&1)))})
    after
      # without the pause, this process alone would take the lock of the tables
      1 -> read(m, parent, total)
    end
  end

  defp amount(%{kind: :histogram, count: n}), do: n
  defp amount(%{value: v}), do: v

  describe "what turns on" do
    test "off sends nothing, not even the app's", %{fake: fake} do
      start(fake, metrics: :off)
      FitaSh.metric("queue", 1)
      FitaSh.close()
      assert sent(fake) == []
    end

    test "app sends only those from metric, and the variable wins over the code", %{fake: fake} do
      System.put_env("FITA_METRICS", "app")
      on_exit(fn -> System.delete_env("FITA_METRICS") end)
      start(fake, metrics: :all)
      FitaSh.metric("queue", 1)
      FitaSh.close()
      assert names(sent(fake)) == ["queue"]
    end

    test "the public key doesn't send metrics", %{fake: fake} do
      start(fake, key: "fita_br_pub_test1234567890")
      FitaSh.metric("queue", 1)
      FitaSh.close()
      assert sent(fake) == []
    end

    test "in development, nothing goes out, and the console says how many would", %{fake: fake} do
      text =
        ExUnit.CaptureIO.capture_io(fn ->
          start(fake, env: :dev)
          FitaSh.metric("queue", 1)
          # the metrics process writes where it was born, and not to whoever called flush
          Process.group_leader(Process.whereis(FitaSh.Reporter), Process.group_leader())
          FitaSh.flush()
        end)

      assert text =~ "(development, not sent) 1 metric"
      assert sent(fake) == []
    end
  end

  describe "the process ones" do
    @gauges %{
      "process.cpu.utilization" => "1",
      "process.memory.usage" => "By",
      "beam.process.count" => "",
      "beam.run_queue.length" => "",
      "beam.memory.used" => "By"
    }

    test "go on close, only once, with the names and the units", %{fake: fake} do
      start(fake)
      Process.sleep(50)
      assert FitaSh.close()
      points = sent(fake)
      assert names(points) == @gauges |> Map.keys() |> Enum.sort()

      for {name, unit} <- @gauges, point <- named(points, name) do
        assert %{kind: "gauge", unit: ^unit} = point
        if name != "beam.memory.used", do: assert(point.labels == %{})
      end

      value = fn name -> hd(named(points, name)).data["asDouble"] end
      assert length(named(points, "process.memory.usage")) == 1
      assert value.("process.memory.usage") > 10_000_000
      assert value.("process.cpu.utilization") >= 0 and value.("process.cpu.utilization") <= 1
      assert value.("beam.process.count") > 10

      memory = Map.new(named(points, "beam.memory.used"), &{&1.labels, &1.data["asDouble"]})
      types = for {%{"beam.memory.type" => type}, _} <- memory, do: type
      assert Enum.sort(types) == ~w(atom binary code ets other processes)
      total = memory |> Map.values() |> Enum.sum()
      assert_in_delta total / :erlang.memory(:total), 1.0, 0.3
    end

    test "the app's flush doesn't send them: in a function, they would go out on every call", %{
      fake: fake
    } do
      start(fake)
      FitaSh.metric("queue", 1)
      assert FitaSh.flush()
      assert names(sent(fake)) == ["queue"]
    end

    test "go at the interval too", %{fake: fake} do
      start(fake, metrics_interval: 60, batch: [interval: 100])
      FakeFita.wait(fake, "/v1/metrics")
      assert "beam.process.count" in names(sent(fake))
    end

    test "in a function (Lambda), neither the process ones nor the machine's name", %{fake: fake} do
      System.put_env("AWS_LAMBDA_FUNCTION_NAME", "charge")
      on_exit(fn -> System.delete_env("AWS_LAMBDA_FUNCTION_NAME") end)
      start(fake)
      FitaSh.metric("queue", 1)
      FitaSh.close()
      assert [%{name: "queue", resource: resource}] = sent(fake)
      refute Map.has_key?(resource, "host.name")
    end

    test "a metrics process that goes down comes back, and the sum goes on", %{fake: fake} do
      start(fake, metrics: :app)
      FitaSh.metric("orders", 1, %{}, type: :counter)
      pid = Process.whereis(FitaSh.Reporter)
      # a message nobody expects doesn't take it down
      send(pid, :whatever)
      assert Process.alive?(pid)
      Process.exit(pid, :kill)
      Process.sleep(50)
      FitaSh.metric("orders", 1, %{}, type: :counter)
      assert FitaSh.flush()
      assert [%{data: %{"asDouble" => 2}}] = sent(fake)
    end
  end

  describe "the requests, through the telemetry events" do
    defp conn(method, status, extra \\ %{}),
      do: Map.merge(%{method: method, status: status, state: :sent, private: %{}}, extra)

    defp bandit(stage, measurements, meta),
      do: FitaSh.Requests.handle([:bandit, :request, stage], measurements, meta, nil)

    defp route(library, route),
      do: FitaSh.Requests.handle([library, :router_dispatch, :start], %{}, %{route: route}, nil)

    defp native(ms), do: System.convert_time_unit(ms, :millisecond, :native)

    defp durations(fake) do
      FitaSh.flush()

      for p <- sent(fake), p.name == @duration do
        assert %{kind: "histogram", unit: "s"} = p

        {p.labels["http.request.method"], p.labels["http.route"],
         p.labels["http.response.status_code"], p.data["count"]}
      end
      |> Enum.sort()
    end

    test "Bandit's duration, by Phoenix's route, and the route doesn't carry over to the next one",
         %{
           fake: fake
         } do
      start(fake)

      for ms <- [30, 50] do
        bandit(:start, %{}, %{conn: conn("GET", nil)})
        route(:phoenix, "/orders/:id")
        bandit(:stop, %{duration: native(ms)}, %{conn: conn("GET", 200)})
      end

      bandit(:start, %{}, %{conn: conn("GET", nil)})
      bandit(:stop, %{duration: native(1)}, %{conn: conn("GET", 404)})
      assert durations(fake) == [{"GET", nil, "404", 1}, {"GET", "/orders/:id", "200", 2}]
      [point] = Enum.filter(sent(fake), &(&1.labels["http.route"] != nil))
      assert_in_delta point.data["sum"], 0.08, 0.0001
    end

    test "an exception carries its status, and a caller that gave up carries none", %{fake: fake} do
      start(fake)
      bandit(:start, %{}, %{conn: conn("POST", nil)})
      route(:plug, "/v1/:step")

      # Bandit doesn't give the duration on an exception
      bandit(:exception, %{}, %{
        conn: conn("POST", nil),
        exception: %RuntimeError{}
      })

      bandit(:start, %{}, %{conn: conn("GET", nil)})

      bandit(:stop, %{duration: native(1)}, %{
        conn: conn("GET", 200),
        error: "Unrecoverable error: closed"
      })

      assert durations(fake) == [{"GET", nil, nil, 1}, {"POST", "/v1/:step", "500", 1}]
    end

    test "a malformed event doesn't raise, and warns", %{fake: fake} do
      start(fake)
      bandit(:start, %{}, %{})
      bandit(:stop, %{duration: :not_a_number}, %{conn: conn(nil, 200)})
      FitaSh.Requests.handle([:another, :thing], %{}, %{}, nil)
      # a route without a request open in this process
      route(:phoenix, "/loose")
      assert Enum.any?(warnings(), &(&1 =~ "when measuring the request"))

      bandit(:start, %{}, %{})
      bandit(:stop, %{duration: native(1)}, %{conn: conn(nil, 200)})
      assert durations(fake) == [{"_OTHER", nil, "200", 1}]
    end

    test "the websocket and a request Bandit couldn't parse aren't measured", %{fake: fake} do
      start(fake)
      bandit(:start, %{}, %{conn: conn("GET", nil)})
      bandit(:stop, %{duration: native(1)}, %{conn: conn("GET", 101)})
      bandit(:start, %{}, %{})
      bandit(:stop, %{duration: native(1)}, %{error: "bad request"})
      assert durations(fake) == []
    end

    test "without Bandit (Cowboy), Phoenix's endpoint does the measuring; with it, it counts only once",
         %{fake: fake} do
      start(fake)
      endpoint = &FitaSh.Requests.handle([:phoenix, :endpoint, &1], &2, &3, nil)
      rendered = &FitaSh.Requests.handle([:phoenix, :error_rendered], %{}, &1, nil)

      endpoint.(:start, %{}, %{conn: conn("GET", nil)})
      route(:phoenix, "/orders/:id")
      endpoint.(:stop, %{duration: native(5)}, %{conn: conn("GET", 200)})

      # an error that escapes the router doesn't get the endpoint's stop
      endpoint.(:start, %{}, %{conn: conn("GET", nil)})
      route(:phoenix, "/crash")
      rendered.(%{conn: conn("GET", nil), status: 500})

      bandit(:start, %{}, %{conn: conn("GET", nil)})
      endpoint.(:start, %{}, %{conn: conn("GET", nil)})
      route(:phoenix, "/with-bandit")
      rendered.(%{conn: conn("GET", nil), status: 500})
      endpoint.(:stop, %{duration: native(5)}, %{conn: conn("GET", 500)})
      bandit(:stop, %{duration: native(6)}, %{conn: conn("GET", 500)})

      assert durations(fake) == [
               {"GET", "/crash", "500", 1},
               {"GET", "/orders/:id", "200", 1},
               {"GET", "/with-bandit", "500", 1}
             ]
    end
  end
end
