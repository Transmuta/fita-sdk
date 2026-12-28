defmodule FitaSh.Tracing.InstrumentationsTest do
  @moduledoc """
  The span that comes out of each event of the libraries, with the events emitted by hand: what is rare with the
  real library or doesn't fit in a test (Cowboy, the database that refuses, the network that goes down). The
  common path, with the real Phoenix, Ecto, Oban, Finch and Tesla, is in the integrations.
  """
  use FitaSh.Case, async: false

  require OpenTelemetry.Tracer, as: Tracer

  alias FitaSh.Tracing.Ecto, as: EctoSpans

  defmodule Repo do
    @moduledoc false
    def __adapter__, do: Ecto.Adapters.MyXQL
  end

  defmodule Lite do
    @moduledoc false
    def __adapter__, do: Ecto.Adapters.SQLite3
  end

  defmodule Tds do
    @moduledoc false
    def __adapter__, do: Ecto.Adapters.Tds
  end

  setup do
    # the answer to "does the app already instrument this event?" is kept: each test asks again
    for {{FitaSh.Tracing.Spans, :elsewhere, _} = key, _} <- :persistent_term.get(),
        do: :persistent_term.erase(key)

    :ets.delete_all_objects(:fita_sh_tracing_waiting)
    :ok
  end

  defp spans(fake) do
    assert FitaSh.flush(2000)

    for request <- FakeFita.requests(fake, "/v1/traces"),
        resource <- JSON.decode!(request.body)["resourceSpans"],
        scope <- resource["scopeSpans"],
        span <- scope["spans"],
        do: span
  end

  defp attrs(span),
    do: Map.new(span["attributes"], fn %{"key" => k, "value" => v} -> {k, hd(Map.values(v))} end)

  defp emit(event, meta, measurements \\ %{}), do: :telemetry.execute(event, measurements, meta)

  # what happens inside a trace; returns the spans, without the outer one
  defp inside(fake, fun) do
    start(fake)
    Tracer.with_span("outer", %{}, do: fun.())
    Enum.reject(spans(fake), &(&1["name"] == "outer"))
  end

  describe "Phoenix without Bandit (Cowboy)" do
    @conn %{
      method: "GET",
      request_path: "/orders/7",
      query_string: "",
      scheme: :https,
      host: "shop.example",
      port: 443,
      # on a Unix socket, there is no address
      remote_ip: {:local, ""},
      req_headers: [{"traceparent", "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01"}],
      status: nil,
      private: %{}
    }

    test "the endpoint opens and closes the span, in the caller's trace and with the route", %{
      fake: fake
    } do
      start(fake)
      emit([:phoenix, :endpoint, :start], %{conn: @conn})

      emit([:phoenix, :router_dispatch, :start], %{
        conn: @conn,
        route: "/orders/:id",
        plug: MyApp.OrderController,
        plug_opts: :show
      })

      emit([:phoenix, :endpoint, :stop], %{
        conn: %{@conn | status: 503, private: %{phoenix_route: "/orders/:id"}}
      })

      assert FitaSh.Tracing.current() == nil
      assert [span] = spans(fake)
      assert span["name"] == "GET /orders/:id"
      assert span["traceId"] == "4bf92f3577b34da6a3ce929d0e0e4736"
      assert span["parentSpanId"] == "00f067aa0ba902b7"
      assert span["status"]["code"] == 2

      assert %{
               "http.route" => "/orders/:id",
               "http.response.status_code" => "503",
               "phoenix.plug" => "MyApp.OrderController",
               "phoenix.action" => "show",
               "url.scheme" => "https"
             } = attrs = attrs(span)

      refute Map.has_key?(attrs, "network.peer.address")
      refute Map.has_key?(attrs, "url.query")
    end

    test "an error that escapes the router closes the span with the inner error", %{fake: fake} do
      start(fake)

      for reason <- [
            %{__struct__: Plug.Conn.WrapperError, reason: %ArgumentError{message: "bad"}},
            %ArgumentError{message: "bad"}
          ] do
        emit([:phoenix, :endpoint, :start], %{conn: @conn})
        emit([:phoenix, :router_dispatch, :exception], %{kind: :error, reason: reason})
        assert FitaSh.Tracing.current() == nil
      end

      assert [_, _] = spans = spans(fake)

      for span <- spans do
        assert span["status"] == %{"code" => 2, "message" => "bad"}
        assert attrs(span)["http.response.status_code"] == "500"
        assert [%{"name" => "exception"}] = span["events"]
      end
    end

    test "inside a span that already exists, the endpoint doesn't open another", %{fake: fake} do
      assert inside(fake, fn ->
               emit([:phoenix, :endpoint, :start], %{conn: @conn})
               emit([:phoenix, :router_dispatch, :start], %{conn: @conn, route: "/x"})
               emit([:phoenix, :endpoint, :stop], %{conn: @conn})
               emit([:phoenix, :router_dispatch, :exception], %{reason: :x})
             end) == []
    end
  end

  test "a LiveView that crashes closes its span with the error, and the password doesn't go out", %{
    fake: fake
  } do
    start(fake)
    ref = make_ref()
    meta = %{telemetry_span_context: ref, component: MyApp.Cart, event: "add", params: %{}}
    emit([:phoenix, :live_component, :handle_event, :start], meta)

    emit(
      [:phoenix, :live_component, :handle_event, :exception],
      Map.merge(meta, %{kind: :exit, reason: {:noproc, %{senha: "s3cret-1"}}})
    )

    # the end of a span nobody opened
    emit([:phoenix, :live_view, :mount, :stop], %{telemetry_span_context: make_ref()})
    assert FitaSh.Tracing.current() == nil

    assert [span] = spans(fake)
    assert span["name"] == "MyApp.Cart.handle_event"
    assert span["status"]["code"] == 2
    assert span["status"]["message"] =~ "noproc"
    refute JSON.encode!(span) =~ "s3cret-1"
    assert %{"live_view.event" => "add", "live_view.callback" => "handle_event"} = attrs(span)
  end

  describe "Ecto" do
    test "a repo that starts later is attached, by its prefix or by its name", %{fake: fake} do
      emit([:ecto, :repo, :init], %{repo: MyApp.OtherRepo, opts: []})

      emit([:ecto, :repo, :init], %{
        repo: MyApp.Repo,
        opts: [telemetry_prefix: [:its, :own, :way]]
      })

      # a notice with a strange shape doesn't detach the handler
      emit([:ecto, :repo, :init], %{repo: "malformed", opts: nil})

      spans =
        inside(fake, fn ->
          emit([:my_app, :other_repo, :query], %{query: "select 1"})
          emit([:its, :own, :way, :query], %{query: "VACUUM"})
        end)

      assert ["SELECT", "query"] = spans |> Enum.map(& &1["name"]) |> Enum.sort()
    end

    test "a text the app wrote inside the SQL doesn't go", %{fake: fake} do
      emit([:ecto, :repo, :init], %{repo: Repo, opts: [telemetry_prefix: [:test, :repo]]})

      spans =
        inside(fake, fn ->
          for query <- [
                "SELECT 1 WHERE a = 'must''not' AND b = $1 AND c = 'must-not",
                ~S"SELECT 2 WHERE a = E'it\'s must-not' AND b = 1"
              ],
              do: emit([:test, :repo, :query], %{repo: Repo, query: query})
        end)

      assert spans |> Enum.map(&attrs(&1)["db.query.text"]) |> Enum.sort() == [
               "SELECT ? WHERE a = ? AND b = $1 AND c = ?",
               "SELECT ? WHERE a = ? AND b = ?"
             ]
    end

    test "a long query is cut after its values are gone", %{fake: fake} do
      emit([:ecto, :repo, :init], %{repo: Repo, opts: [telemetry_prefix: [:test, :repo]]})
      long = "SELECT #{String.duplicate("a, ", 1360)}'must-not"

      spans =
        inside(fake, fn ->
          # the cut falls in the value, and after one
          emit([:test, :repo, :query], %{repo: Repo, query: long <> "-leak', b"})
          emit([:test, :repo, :query], %{repo: Repo, query: "SELECT 'a\\'must-not', #{long}"})
          # and what comes after a long value stays
          value = String.duplicate("must-not", 1000)
          emit([:test, :repo, :query], %{repo: Repo, query: "SELECT '#{value}', b"})
        end)

      texts = Enum.map(spans, &attrs(&1)["db.query.text"])
      assert length(texts) == 3 and "SELECT ?, b" in texts
      refute Enum.join(texts) =~ "must"
      assert Enum.all?(texts, &(String.length(&1) <= 4096))
    end

    test "the query carries the times and the database; one that fails, the error; and the parameters, never",
         %{
           fake: fake
         } do
      emit([:ecto, :repo, :init], %{repo: Repo, opts: [telemetry_prefix: [:test, :repo]]})
      ms = &System.convert_time_unit(&1, :millisecond, :native)

      spans =
        inside(fake, fn ->
          emit(
            [:test, :repo, :query],
            %{
              repo: Repo,
              query: "INSERT INTO orders VALUES ($1)",
              source: "orders",
              params: ["must-not-leak"],
              result: {:error, %RuntimeError{message: "duplicate"}}
            },
            %{total_time: ms.(30), queue_time: ms.(10), query_time: ms.(20), decode_time: nil}
          )

          emit([:test, :repo, :query], %{repo: "malformed", result: {:ok, %{num_rows: 3}}})
        end)

      insert = Enum.find(spans, &(&1["name"] == "INSERT orders"))
      assert insert["status"] == %{"code" => 2, "message" => "duplicate"}

      assert %{
               "db.system.name" => "mysql",
               "ecto.queue_time_ms" => 10.0,
               "ecto.query_time_ms" => 20.0,
               "ecto.repo" => "FitaSh.Tracing.InstrumentationsTest.Repo"
             } = attrs = attrs(insert)

      refute Map.has_key?(attrs, "ecto.decode_time_ms")

      duration =
        String.to_integer(insert["endTimeUnixNano"]) -
          String.to_integer(insert["startTimeUnixNano"])

      assert duration >= 30_000_000

      malformed = Enum.find(spans, &(&1["name"] == "query"))

      assert %{"db.system.name" => "other_sql", "db.response.returned_rows" => "3"} =
               attrs(malformed)

      refute JSON.encode!(spans) =~ "must-not-leak"
    end
  end

  describe "the HTTP clients" do
    @finch %{
      request: %{
        method: "POST",
        scheme: :https,
        host: "gateway.example",
        port: 443,
        path: "/charge",
        query: "token=must-not-leak"
      }
    }
    @tesla %{env: %{method: :get, url: "https://gateway.example/x?id=7", query: [], status: nil}}

    test "a call that fails on the network, one that returns 500 and one that raises are errors", %{
      fake: fake
    } do
      error = %RuntimeError{message: "connection refused"}

      spans =
        inside(fake, fn ->
          emit([:finch, :request, :start], @finch)
          emit([:finch, :request, :stop], Map.put(@finch, :result, {:error, error}))

          emit([:finch, :request, :start], @finch)
          emit([:finch, :request, :stop], Map.put(@finch, :result, {:ok, %{status: 500}}))

          emit([:finch, :request, :start], @finch)
          emit([:finch, :request, :exception], Map.merge(@finch, %{kind: :error, reason: error}))

          emit([:tesla, :request, :start], @tesla)
          emit([:tesla, :request, :stop], Map.put(@tesla, :error, :timeout))
        end)

      assert length(spans) == 4
      assert Enum.all?(spans, &(&1["kind"] == 3 and &1["status"]["code"] == 2))
      assert Enum.count(spans, &(&1["status"]["message"] == "connection refused")) == 2
      assert [failed] = Enum.filter(spans, &attrs(&1)["http.response.status_code"])
      assert attrs(failed)["url.full"] == "https://gateway.example/charge?token=[redacted]"

      tesla = Enum.find(spans, &(&1["name"] == "GET"))
      assert tesla["status"]["message"] =~ "timeout"
      assert attrs(tesla)["url.full"] == "https://gateway.example/x?id=7"
    end

    test "a call inside another: each one closes its own span", %{fake: fake} do
      spans =
        inside(fake, fn ->
          emit([:finch, :request, :start], @finch)
          emit([:finch, :request, :start], put_in(@finch.request.method, "GET"))
          emit([:finch, :request, :stop], Map.put(@finch, :result, {:ok, %{status: 200}}))
          emit([:finch, :recv, :stop], %{status: 502})
          emit([:finch, :request, :stop], Map.put(@finch, :result, {:ok, :in_parts}))
          # the end of one nobody opened, and a malformed start
          emit([:finch, :request, :stop], @finch)
          emit([:finch, :recv, :stop], %{status: 200})
          emit([:finch, :request, :start], %{request: nil})
        end)

      assert [%{"name" => "GET"} = inner, %{"name" => "POST"} = outer] =
               Enum.sort_by(spans, & &1["name"])

      assert inner["parentSpanId"] == outer["spanId"]
      assert attrs(inner)["http.response.status_code"] == "200"
      assert attrs(outer)["http.response.status_code"] == "502"
    end
  end

  describe "Oban" do
    test "with the SDK off, the span still carries the error; without the start, only the error goes out",
         %{
           fake: fake
         } do
      meta = %{
        job: %{id: 7, worker: "MyApp.Charge", queue: "q"},
        kind: :error,
        reason: %RuntimeError{message: "crashed"},
        state: :failure
      }

      emit([:oban, :job, :start], meta)
      emit([:oban, :job, :exception], meta)
      assert FitaSh.Tracing.current() == nil

      start(fake)
      emit([:oban, :job, :exception], meta)
      emit([:oban, :job, :stop], meta)
      assert [span] = spans(fake)
      assert span["name"] == "MyApp.Charge process"
      assert span["status"] == %{"code" => 2, "message" => "crashed"}
      assert %{"messaging.message.id" => "7", "oban.job.state" => "failure"} = attrs(span)
    end
  end

  test "a task inherits the span only once, including having none at all", %{fake: fake} do
    start(fake)
    read = fn -> {FitaSh.Tracing.current(), FitaSh.Tracing.current()} end
    assert Task.await(Task.async(read)) == {nil, nil}

    Tracer.with_span "outer", %{} do
      {trace_id, span_id} = FitaSh.Tracing.current()
      assert Task.await(Task.async(read)) == {{trace_id, span_id}, {trace_id, span_id}}
    end
  end

  test "each database goes with OpenTelemetry's name for it, and a prefix that isn't one is left out",
       %{fake: fake} do
    emit([:ecto, :repo, :init], %{repo: Repo, opts: [telemetry_prefix: "not a list"]})

    spans =
      inside(fake, fn ->
        for repo <- [Lite, Tds],
            do: EctoSpans.handle([:x, :query], %{}, %{repo: repo, query: "select 1"}, nil)
      end)

    names = Enum.map(spans, &(attrs(&1)["db.system.name"] || attrs(&1)["db.system"]))
    assert Enum.sort(names) == ["microsoft.sql_server", "sqlite"]
  end
end
