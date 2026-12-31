defmodule FitaShIntegrations.Test do
  @moduledoc """
  The Elixir SDK against the real libraries: Phoenix with Bandit, LiveView, Ecto with Postgres, Oban
  (through its testing mode, without a database), Req (Finch) and Tesla.
  """
  use FitaSh.Case, async: false

  require Logger

  alias FitaShIntegrations.{ChargeWorker, Endpoint, Repo}

  setup %{fake: fake} do
    for key <- :persistent_term.get() |> Enum.map(&elem(&1, 0)),
        match?({FitaSh.Tracing.Spans, :elsewhere, _}, key),
        do: :persistent_term.erase(key)

    :ets.delete_all_objects(:fita_sh_tracing_waiting)
    :ets.delete_all_objects(:fita_sh_tracing_decided)
    {:ok, {_ip, port}} = Endpoint.server_info(:http)
    %{base: "http://127.0.0.1:#{port}", fake: fake}
  end

  defp on(fake, opts \\ []) do
    start(fake, Keyword.merge([capture_crashes: true, release: "r1"], opts))
  end

  defp get(url, headers \\ []) do
    headers = Enum.map(headers, fn {k, v} -> {to_charlist(k), to_charlist(v)} end)

    {:ok, {{_, status, _}, _headers, body}} =
      :httpc.request(:get, {to_charlist(url), headers}, [timeout: 10_000], body_format: :binary)

    {status, body}
  end

  defp logs(fake) do
    assert FitaSh.flush(3000)
    items(FakeFita.requests(fake, "/v1/logs"))
  end

  defp errors(fake), do: Enum.map(FakeFita.requests(fake, "/api/1/envelope/"), &envelope_event/1)

  defp spans(fake) do
    # Bandit only counts the end of the request after the response reaches the caller
    Process.sleep(50)
    assert FitaSh.flush(3000)

    fake
    |> FakeFita.requests("/v1/traces")
    |> Enum.flat_map(&JSON.decode!(&1.body)["resourceSpans"])
    |> Enum.flat_map(fn rs -> Enum.flat_map(rs["scopeSpans"], & &1["spans"]) end)
  end

  defp attrs(span),
    do: Map.new(span["attributes"], fn %{"key" => k, "value" => v} -> {k, hd(Map.values(v))} end)

  # what is around the value, to know which text let it out
  defp leaked(body), do: ~r/.{0,300}xana.{0,100}/s |> Regex.scan(body) |> Enum.join("\n\n")

  defp named(spans, name), do: Enum.find(spans, &(&1["name"] == name))

  describe "Phoenix" do
    test "the logged-in user becomes the user of the request, by id only, and the route names the span",
         %{
           fake: fake,
           base: base
         } do
      on(fake)
      assert {200, "order 7"} = get(base <> "/orders/7", [{"x-user", "42"}])

      logs = logs(fake)
      opened = Enum.find(logs, &(&1["message"] == "order opened"))
      task = Enum.find(logs, &(&1["message"] == "order checked in the task"))
      assert %{"user_id" => "42", "order" => "7"} = opened
      assert task["user_id"] == "42"
      assert task["trace_id"] == opened["trace_id"]

      server = named(spans(fake), "GET /orders/:id")
      assert server["traceId"] == opened["trace_id"]

      assert %{
               "http.route" => "/orders/:id",
               "phoenix.plug" => "FitaShIntegrations.OrderController",
               "phoenix.action" => "show",
               "enduser.id" => "42"
             } = attrs(server)

      text = JSON.encode!(FakeFita.requests(fake) |> Enum.map(& &1.body))
      refute text =~ "ana@example.com"
      refute text =~ "Ana"
    end

    test "the user doesn't carry over to the next request of the same connection", %{
      fake: fake,
      base: base
    } do
      on(fake)
      %URI{port: port} = URI.parse(base)
      {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])

      ask = fn path, extra ->
        :ok =
          :gen_tcp.send(
            socket,
            "GET #{path} HTTP/1.1\r\nhost: localhost\r\n#{extra}connection: keep-alive\r\n\r\n"
          )

        {:ok, response} = :gen_tcp.recv(socket, 0, 5000)
        assert response =~ "200 OK"
      end

      ask.("/orders/1", "x-user: 42\r\n")
      ask.("/orders/2", "")
      :gen_tcp.close(socket)

      logs = logs(fake) |> Enum.filter(&(&1["message"] == "order opened"))
      assert [%{"order" => "1", "user_id" => "42"}, second] = Enum.sort_by(logs, & &1["order"])
      assert second["order"] == "2"
      refute Map.has_key?(second, "user_id")
    end

    test "the code's with_user wins over the automatic user", %{fake: fake, base: base} do
      on(fake)
      assert {200, _} = get(base <> "/code", [{"x-user", "42"}])
      logs = logs(fake)

      assert %{"user_id" => "from-code"} =
               Enum.find(logs, &(&1["message"] == "with the user from the code"))

      assert %{"user_id" => "42"} =
               Enum.find(logs, &(&1["message"] == "back to the user of the request"))
    end

    test "capture_user: false turns the automatic user off", %{fake: fake, base: base} do
      on(fake, capture_user: false)
      assert {200, _} = get(base <> "/orders/7", [{"x-user", "42"}])
      opened = Enum.find(logs(fake), &(&1["message"] == "order opened"))
      refute Map.has_key?(opened, "user_id")
    end

    test "the controller's exception becomes a single error, with the user and the trace", %{
      fake: fake,
      base: base
    } do
      on(fake)
      assert {500, _} = get(base <> "/crash", [{"x-user", "42"}])
      FakeFita.wait(fake, "/api/1/envelope/")
      server = named(spans(fake), "GET /crash")
      Process.sleep(200)

      assert [error] = errors(fake)

      assert [%{"type" => "ArgumentError", "value" => "the controller broke"} = value] =
               error["exception"]["values"]

      assert value["mechanism"]["handled"] == false
      assert error["user"] == %{"id" => "42"}
      assert error["contexts"]["trace"]["trace_id"] == server["traceId"]
      assert server["status"]["code"] == 2
      assert attrs(server)["http.response.status_code"] == "500"
    end

    test "the crash Bandit logs doesn't carry the function's arguments (the connection, the header)",
         %{fake: fake, base: base} do
      on(fake)

      assert {500, _} =
               get(base <> "/clause?other=thing", [
                 {"authorization", "Bearer secret-from-the-header"},
                 {"x-user", "42"}
               ])

      FakeFita.wait(fake, "/api/1/envelope/")
      assert [error] = errors(fake)
      [value] = error["exception"]["values"]
      assert value["type"] == "FunctionClauseError"
      assert value["value"] =~ "no function clause matching"

      crash = Enum.find(logs(fake), &(&1["level"] == "error"))
      assert crash["message"] =~ "** (FunctionClauseError)"
      assert crash["message"] =~ "OrderController.check/2"

      text = JSON.encode!(FakeFita.requests(fake) |> Enum.map(& &1.body))
      refute text =~ "secret-from-the-header"
    end

    test "LiveView: mount and handle_params become spans of the request", %{
      fake: fake,
      base: base
    } do
      on(fake)
      assert {200, body} = get(base <> "/dashboard", [{"x-user", "42"}])
      assert body =~ "total"

      spans = spans(fake)
      server = named(spans, "GET /dashboard")
      mount = named(spans, "FitaShIntegrations.DashboardLive.mount")
      params = named(spans, "FitaShIntegrations.DashboardLive.handle_params")
      assert mount["parentSpanId"] == server["spanId"]
      assert params["parentSpanId"] == server["spanId"]
      assert attrs(mount)["live_view.view"] == "FitaShIntegrations.DashboardLive"

      mounted = Enum.find(logs(fake), &(&1["message"] == "dashboard mounted"))
      assert mounted["user_id"] == "42"
      assert mounted["trace_id"] == server["traceId"]
    end

    test "in the LiveView process, the user comes from the socket after mount", %{fake: fake} do
      on(fake)
      me = self()

      spawn(fn ->
        socket = %Phoenix.LiveView.Socket{
          view: FitaShIntegrations.DashboardLive,
          assigns: %{__changed__: %{}, current_scope: FitaShIntegrations.Accounts.scope_for("43")}
        }

        :telemetry.execute([:phoenix, :live_view, :mount, :stop], %{duration: 1}, %{
          socket: socket,
          params: %{},
          session: %{},
          uri: nil
        })

        send(me, {:user, FitaSh.Scope.get()})
      end)

      assert_receive {:user, %{user: %{id: "43"}}}
    end
  end

  # a server with only Plug.Router, with a router inside the other
  defmodule Inner do
    @moduledoc false
    use Plug.Router
    plug(:match)
    plug(:dispatch)
    get("/items/:item", do: send_resp(conn, 200, item))
  end

  defmodule Routes do
    @moduledoc false
    use Plug.Router
    plug(:match)
    plug(:dispatch)
    get("/shops/:shop", do: send_resp(conn, 200, shop))
    get("/slow", do: Process.sleep(300) && send_resp(conn, 200, "ok"))
    get("/invalid", do: raise(Plug.BadRequestError, message: "#{conn.method} won't do"))
    forward("/stock", to: Inner)
  end

  describe "the metrics of the requests" do
    @duration "http.server.request.duration"

    defp durations(fake) do
      # Bandit only counts the end of the request after the response reaches the caller
      Process.sleep(50)
      assert FitaSh.flush(3000)

      for p <- fake |> FakeFita.requests("/v1/metrics") |> points(), p.name == @duration do
        assert %{kind: "histogram", unit: "s"} = p

        {p.labels["http.route"], p.labels["http.response.status_code"], p.data["count"],
         p.data["sum"]}
      end
      |> Enum.sort()
    end

    defp counts(fake), do: for({route, status, n, _sum} <- durations(fake), do: {route, status, n})

    test "Phoenix with Bandit: by route and by status, and never by URL", %{
      fake: fake,
      base: base
    } do
      # a request whose trace isn't sampled is measured too
      on(fake, sample_rate: 0.0)

      for path <- ["/orders/88231", "/orders/2?token=x", "/crash", "/nothing/88231", "/dashboard"],
          do: get(base <> path, [{"x-user", "42"}])

      assert counts(fake) == [
               {nil, "404", 1},
               {"/crash", "500", 1},
               {"/dashboard", "200", 1},
               {"/orders/:id", "200", 2}
             ]

      for text <- Enum.map(FakeFita.requests(fake, "/v1/metrics"), & &1.body),
          do: refute(text =~ "88231" or text =~ "token" or text =~ "enduser")
    end

    test "Plug.Router on Bandit, the inner router and the exception's status", %{fake: fake} do
      on(fake)

      {:ok, server} =
        Bandit.start_link(plug: Routes, ip: :loopback, port: 0, startup_log: false)

      {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
      url = "http://127.0.0.1:#{port}"
      assert {200, "a"} = get(url <> "/shops/a")
      assert {200, "7"} = get(url <> "/stock/items/7")
      assert {400, _} = get(url <> "/invalid")
      assert {200, _} = get(url <> "/slow")

      durations = durations(fake)

      assert [
               {"/invalid", "400", 1, _},
               {"/shops/:shop", "200", 1, _},
               {"/slow", "200", 1, slow},
               {"/stock/*glob/items/:item", "200", 1, _}
             ] = durations

      assert slow > 0.29 and slow < 3
      Supervisor.stop(server)
    end

    test "a caller that gave up waiting counts, and nothing breaks", %{fake: fake} do
      on(fake)

      {:ok, server} =
        Bandit.start_link(plug: Routes, ip: :loopback, port: 0, startup_log: false)

      {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
      {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])
      :ok = :gen_tcp.send(socket, "GET /slow HTTP/1.1\r\nhost: localhost\r\n\r\n")
      Process.sleep(50)
      :gen_tcp.close(socket)
      Process.sleep(400)

      # Bandit only notices the dropped connection when writing, and the small response fits in its buffer:
      # sometimes the request counts with the status nobody received
      assert [{"/slow", status, 1, _}] = durations(fake)
      assert status in [nil, "200"]
      Supervisor.stop(server)
    end

    test "with app, nobody listens to the events, and not after close either", %{
      fake: fake,
      base: base
    } do
      on(fake, metrics: :app)
      get(base <> "/orders/1")
      assert durations(fake) == []
      listening = fn -> for(h <- :telemetry.list_handlers([]), do: h.id) end
      refute FitaSh.Requests.handler() in listening.()
      FitaSh.close()
      refute FitaSh.Integrations in listening.()
    end
  end

  describe "HTTP clients and Ecto" do
    @tag :postgres
    test "the query, including a task's, joins the trace, without the parameters", %{
      fake: fake,
      base: base
    } do
      on(fake)
      assert {200, _} = get(base <> "/query?external=" <> URI.encode_www_form(fake.url))
      spans = spans(fake)
      server = named(spans, "GET /query")
      select = named(spans, "SELECT orders")
      count = Enum.find(spans, &(attrs(&1)["db.query.text"] == "SELECT count(*) FROM orders"))

      assert select["parentSpanId"] == server["spanId"]
      assert count["traceId"] == server["traceId"]
      assert select["kind"] == 3

      assert %{
               "db.system.name" => "postgresql",
               "db.collection.name" => "orders",
               "db.operation.name" => "SELECT",
               "db.query.text" =>
                 ~s(SELECT o0."customer" FROM "orders" AS o0 WHERE \(o0."id" = $1\)),
               "db.response.returned_rows" => "1"
             } = attrs(select)

      refute JSON.encode!(select) =~ "ana"
    end

    @tag :postgres
    test "a value written by hand in the SQL doesn't go out: in the span, in the error or in a text",
         %{
           fake: fake
         } do
      require OpenTelemetry.Tracer, as: Tracer
      on(fake)

      failed = [
        # the value of the wrong type, the row a constraint refuses, the wrong statement and the quote that never closes
        "SELECT 'xana@xana'::int, 987654",
        "INSERT INTO orders (id, customer) VALUES (null, 'xana@xana') RETURNING 987654",
        "SELECT 987654 FORM orders WHERE customer = 'xana@xana'",
        "SELECT id FROM orders WHERE \"xana@xana\" = 987654",
        "SELECT 987654, 'xana@xana",
        "SELECT to_date('xana@xana', 'YYYY-MM-DD'), 987654"
      ]

      Tracer.with_span "outer" do
        for sql <- failed do
          assert {:error, error} = Repo.query(sql)
          assert inspect(error) <> Exception.message(error) =~ "xana"
          FitaSh.capture_error(error, %{note: Exception.message(error)})
          Logger.error("failed: " <> Exception.message(error))
          Logger.error("failed: #{inspect(error)}")
          Logger.error("failed", reason: error)
        end

        Repo.query!("SELECT 987654 FROM orders WHERE customer = 'xana@xana'")
      end

      sent = spans(fake)
      assert Enum.count(sent, &attrs(&1)["db.query.text"]) == length(failed) + 1

      assert "SELECT ? FROM orders WHERE customer = ?" in Enum.map(
               sent,
               &attrs(&1)["db.query.text"]
             )

      assert length(errors(fake)) >= length(failed)
      assert length(logs(fake)) >= 3 * length(failed)

      for request <- FakeFita.requests(fake) do
        refute request.body =~ "xana"
      end

      refute JSON.encode!(sent) =~ "987654"
    end

    @tag :postgres
    test "a parameter of a query that failed doesn't go out: in the message, the stack, a log or a span",
         %{
           fake: fake
         } do
      require OpenTelemetry.Tracer, as: Tracer
      import Ecto.Query
      on(fake)
      value = "xana@xana"

      failed = [
        # refused by the database, with the value in what it says
        fn -> Repo.query!("SELECT $1::text::int", [value]) end,
        fn -> Repo.query!("SELECT $1::text::json", [value]) end,
        fn -> Repo.query!("SELECT $1::text::regclass", [value]) end,
        fn -> Repo.query!("SELECT to_date($1, 'YYYY-MM-DD')", [value]) end,
        fn -> Repo.query!("INSERT INTO orders (id, customer) VALUES (null, $1)", [value]) end,
        fn -> Repo.query!("INSERT INTO orders (id, customer) VALUES (1, $1)", [value]) end,
        fn -> Repo.insert_all("orders", [%{id: 1, customer: value}]) end,
        # refused by Postgrex and by Ecto, before the database
        fn -> Repo.query!("SELECT $1::int", [value]) end,
        fn -> Repo.all(from(o in "orders", where: o.id == ^value, select: o.id)) end,
        fn ->
          Repo.all(from(o in "orders", where: o.id == type(^value, :integer), select: o.id))
        end,
        # the query as Ecto writes it, with its values
        fn ->
          Repo.one!(from(o in "orders", where: o.customer == ^value, select: o.id))
        end
      ]

      Tracer.with_span "outer" do
        for query <- failed do
          try do
            query.()
            flunk("the query went through")
          rescue
            error in ExUnit.AssertionError ->
              reraise error, __STACKTRACE__

            error ->
              FitaSh.capture_error(error, stacktrace: __STACKTRACE__)
              Logger.error("failed: " <> Exception.message(error))
              Logger.error("failed: #{inspect(error)}")
              Logger.error(Exception.format(:error, error, __STACKTRACE__))
              Logger.error("failed", reason: error)
          end
        end
      end

      assert Enum.count(spans(fake), &attrs(&1)["db.query.text"]) >= 7
      assert length(errors(fake)) >= length(failed)
      assert length(logs(fake)) >= 4 * length(failed)

      for request <- FakeFita.requests(fake) do
        refute request.body =~ "xana", leaked(request.body)
      end
    end

    @tag :postgres
    test "a query outside a trace doesn't become a span", %{fake: fake} do
      on(fake)
      Repo.query!("SELECT 1")
      assert spans(fake) == []
    end

    test "Req (Finch) and Tesla become client spans, with the query redacted", %{
      fake: fake,
      base: base
    } do
      on(fake)
      assert {200, _} = get(base <> "/query?external=" <> URI.encode_www_form(fake.url))
      spans = spans(fake)
      server = named(spans, "GET /query")

      clients =
        Enum.filter(spans, &(&1["kind"] == 3 and attrs(&1)["http.request.method"] == "GET"))

      assert length(clients) == 2

      for client <- clients do
        assert client["parentSpanId"] == server["spanId"]
        assert attrs(client)["http.response.status_code"] == "200"
        assert attrs(client)["url.full"] =~ "token=[redacted]"
      end

      refute JSON.encode!(spans) =~ "must-not-leak"
    end

    test "a library the app already instruments with OpenTelemetry keeps its own", %{
      fake: fake
    } do
      on(fake)

      :ok =
        :telemetry.attach(
          {OpentelemetryFinch, :request},
          [:finch, :request, :start],
          fn _, _, _, _ -> :ok end,
          nil
        )

      try do
        require OpenTelemetry.Tracer, as: Tracer

        Tracer.with_span "from the app", %{} do
          Req.get!(fake.url <> "/external", retry: false)
        end

        assert [%{"name" => "from the app"}] = spans(fake)
      after
        :telemetry.detach({OpentelemetryFinch, :request})
      end
    end
  end

  describe "Oban" do
    test "a job that crashes becomes an error, with the worker, the queue and the job's trace", %{
      fake: fake
    } do
      on(fake)

      assert_raise RuntimeError, "the charge failed", fn ->
        Oban.Testing.perform_job(ChargeWorker, %{mode: "crash"}, repo: Repo, attempt: 1)
      end

      [request] = FakeFita.wait(fake, "/api/1/envelope/")
      error = envelope_event(request)
      [value] = error["exception"]["values"]
      assert value["type"] == "RuntimeError"
      assert value["mechanism"] == %{"type" => "oban", "handled" => false}

      assert %{
               "oban.worker" => "FitaShIntegrations.ChargeWorker",
               "oban.queue" => "charges",
               "oban.state" => "failure"
             } = error["tags"]

      assert %{"oban.attempt" => 1, "oban.max_attempts" => 3} = error["extra"]
      refute Map.has_key?(error["extra"], "args")

      [job] = spans(fake)
      assert job["name"] == "FitaShIntegrations.ChargeWorker process"
      assert job["kind"] == 5
      assert job["status"]["code"] == 2
      assert error["contexts"]["trace"]["trace_id"] == job["traceId"]

      assert %{"messaging.system" => "oban", "messaging.destination.name" => "charges"} =
               attrs(job)
    end

    test "every failed attempt goes out; the last one with the state discard", %{fake: fake} do
      on(fake)

      for attempt <- [1, 3] do
        assert {:error, "the gateway refused"} =
                 Oban.Testing.perform_job(ChargeWorker, %{mode: "error"},
                   repo: Repo,
                   attempt: attempt
                 )
      end

      FakeFita.wait(fake, "/api/1/envelope/", 2)
      Process.sleep(100)
      states = fake |> errors() |> Enum.map(& &1["tags"]["oban.state"])
      # each error goes out in a request of its own, and the second may arrive first
      assert Enum.sort(states) == ["discard", "failure"]
    end

    test "capture_error and reraise inside the job: a single error", %{fake: fake} do
      on(fake)

      assert_raise RuntimeError, fn ->
        Oban.Testing.perform_job(ChargeWorker, %{mode: "capture"}, repo: Repo)
      end

      FakeFita.wait(fake, "/api/1/envelope/")
      assert FitaSh.flush(2000)
      Process.sleep(200)
      assert [%{"extra" => %{"origin" => "worker"}}] = errors(fake)
    end

    test "a discard isn't an error, and a job that passes sends no error", %{fake: fake} do
      on(fake)

      assert {:discard, _} =
               Oban.Testing.perform_job(ChargeWorker, %{mode: "discard"}, repo: Repo)

      assert :ok =
               Oban.Testing.perform_job(ChargeWorker, %{cartao: "4111 1111 1111 1111"}, repo: Repo)

      assert FitaSh.flush(2000)
      assert errors(fake) == []
      charged = Enum.find(logs(fake), &(&1["message"] == "charged"))
      assert charged["cartao"] == "[redacted]"
      assert is_binary(charged["trace_id"])
    end

    test "with sample_rate 0, only the trace of the job with an error arrives", %{fake: fake} do
      on(fake, sample_rate: 0.0)
      assert :ok = Oban.Testing.perform_job(ChargeWorker, %{}, repo: Repo)

      assert_raise RuntimeError, fn ->
        Oban.Testing.perform_job(ChargeWorker, %{mode: "crash"}, repo: Repo)
      end

      assert [%{"status" => %{"code" => 2}}] = spans(fake)
    end
  end
end
