defmodule FitaSh.Tracing.RoutineTest do
  @moduledoc """
  What the tracing leaves out by default, and what it doesn't count as a failure:

    * the routine nobody is behind (`contract/routine.json`): the request to the health probe or to the metrics
      scrape, and the routine of the libraries in the background, with no request or job behind it (the passes of
      Oban's plugins, which `opentelemetry_oban` turns into one trace each, and the query with no parent, as
      `opentelemetry_ecto` makes it). Everything inside goes with it. `trace_routine` keeps them all;
    * the refusal of a validation (the invalid input of the framework): the request was answered, and nothing
      broke. The span keeps the refusal as an attribute, without the failure.
  """
  use ExUnit.Case, async: false

  require OpenTelemetry.Tracer, as: Tracer

  alias FitaSh.FakeFita

  # an exception of the app with a 4xx status, as Plug.Exception reads it
  defmodule RefusedError do
    defexception message: "the order has no items", plug_status: 422
  end

  # a 4xx whose message carries a field with a secret name
  defmodule TokenError do
    defexception [:token, plug_status: 401]
    @impl true
    def message(e), do: "bad token #{e.token}"
  end

  setup do
    :ets.delete(:fita_sh_state, :closed)
    fake = FakeFita.start()
    FakeFita.respond(fake, "/v1/flags/rules", {200, [], ~s({"flags":[]})})

    on_exit(fn ->
      FitaSh.close(1000)
      FakeFita.stop(fake)
      :ets.delete(:fita_sh_state, :closed)
    end)

    %{fake: fake}
  end

  defp start(fake, opts \\ []) do
    FitaSh.init(
      Keyword.merge(
        [
          key: "fita_br_sec_test1234567890",
          host: fake.url,
          service: "jobs",
          release: "r1",
          sample_rate: 1.0
        ],
        opts
      )
    )
  end

  defp spans(fake) do
    assert FitaSh.flush(3000)

    fake
    |> FakeFita.requests("/v1/traces")
    |> Enum.flat_map(&JSON.decode!(&1.body)["resourceSpans"])
    |> Enum.flat_map(fn rs -> Enum.flat_map(rs["scopeSpans"], & &1["spans"]) end)
  end

  defp names(fake), do: fake |> spans() |> Enum.map(& &1["name"]) |> Enum.sort()

  defp attrs(span),
    do: Map.new(span["attributes"], fn %{"key" => k, "value" => v} -> {k, hd(Map.values(v))} end)

  # a request the way the app's own instrumentation opens it (opentelemetry_bandit, opentelemetry_phoenix)
  defp request(path, fun \\ fn -> :ok end) do
    Tracer.with_span "GET", %{kind: :server, attributes: %{"url.path": path}} do
      fun.()
    end
  end

  defp child(name, opts) do
    Tracer.with_span name, opts do
      :ok
    end
  end

  defp failing_query do
    Tracer.with_span "shop.repo.query", %{kind: :client, attributes: %{"db.system": "postgresql"}} do
      Tracer.set_status(:error, "timeout")
    end
  end

  describe "the health probe and the metrics scrape" do
    test "don't become traces, not even with an error inside; the request does", %{fake: fake} do
      start(fake, ignore_paths: ["/saude"])
      request("/healthz", &failing_query/0)
      request("/saude")
      request("/metrics")
      request("/orders", fn -> child("charge", %{}) end)
      assert names(fake) == ["GET", "charge"]
    end

    test "the SDK's own server span too (Bandit)", %{fake: fake} do
      start(fake)

      conn = %{
        method: "GET",
        request_path: "/readyz",
        query_string: "",
        scheme: :http,
        host: "h",
        port: 80,
        remote_ip: {127, 0, 0, 1},
        req_headers: [],
        status: 200,
        private: %{}
      }

      ref = make_ref()

      :telemetry.execute([:bandit, :request, :start], %{}, %{
        telemetry_span_context: ref,
        conn: conn
      })

      :telemetry.execute([:bandit, :request, :stop], %{}, %{telemetry_span_context: ref, conn: conn})

      assert spans(fake) == []
    end

    test "a probe with a traceparent from outside doesn't hide the later requests of the same trace",
         %{fake: fake} do
      start(fake)
      trace_id = 0x4BF92F3577B34DA6A3CE929D0E0E4736

      from = fn span_id ->
        :otel_tracer.set_current_span(
          :otel_ctx.new(),
          :otel_tracer.from_remote_span(trace_id, span_id, 1)
        )
      end

      serve = fn path, span_id, inside ->
        ctx = from.(span_id)
        token = :otel_ctx.attach(ctx)

        try do
          Tracer.with_span "GET", %{kind: :server, attributes: %{"url.path": path}} do
            inside.()
          end
        after
          :otel_ctx.detach(token)
        end
      end

      serve.("/healthz", 0xAAAAAAAAAAAAAAAA, &failing_query/0)
      serve.("/api/transfer", 0xBBBBBBBBBBBBBBBB, &failing_query/0)
      assert names(fake) == ["GET", "shop.repo.query"]
      assert Enum.all?(spans(fake), &(&1["traceId"] == "4bf92f3577b34da6a3ce929d0e0e4736"))
    end

    test "trace_routine keeps them", %{fake: fake} do
      start(fake, trace_routine: true)
      request("/healthz")
      assert names(fake) == ["GET"]
    end
  end

  describe "the routine of the libraries in the background" do
    test "a pass of an Oban plugin, and the queries inside it, don't become a trace; the job does",
         %{fake: fake} do
      start(fake)

      Tracer.with_span :"Elixir.Oban.Stager process", %{attributes: %{"oban.plugin": Oban.Stager}} do
        failing_query()
      end

      Tracer.with_span "Elixir.Oban.Plugins.Cron process", %{
        attributes: %{"oban.plugin": Oban.Plugins.Cron}
      } do
        :ok
      end

      Tracer.with_span "Shop.ChargeWorker process", %{
        kind: :consumer,
        attributes: %{"oban.job.worker": "Shop.ChargeWorker"}
      } do
        child("shop.repo.query", %{kind: :client, attributes: %{"db.system": "postgresql"}})
      end

      assert names(fake) == ["Shop.ChargeWorker process", "shop.repo.query"]
    end

    test "a query with no request or job behind it doesn't become a trace", %{fake: fake} do
      start(fake)
      failing_query()

      child("shop.repo.query:jobs", %{kind: :client, attributes: %{"db.statement": "begin"}})

      request("/orders", fn ->
        child("shop.repo.query", %{kind: :client, attributes: %{"db.system": "postgresql"}})
      end)

      assert names(fake) == ["GET", "shop.repo.query"]
    end

    test "trace_routine keeps them", %{fake: fake} do
      start(fake, trace_routine: true)

      child("Elixir.Oban.Stager process", %{attributes: %{"oban.plugin": Oban.Stager}})

      failing_query()
      assert names(fake) == ["Elixir.Oban.Stager process", "shop.repo.query"]
    end
  end

  describe "the refusal of a validation" do
    @invalid """

    Bread Crumbs:
      > Error returned from: Shop.Fees.rates

    Invalid Error

    * Invalid value provided for school_id: Open the receiving account to see the fees.
    """

    test "isn't a failure: the span goes without the error, with the refusal as an attribute", %{
      fake: fake
    } do
      start(fake, sample_rate: 0.0)

      request("/rpc/run", fn ->
        Tracer.with_span "fees:account.rates", %{attributes: %{"ash.action": "rates"}} do
          Tracer.set_status(:error, @invalid)
        end
      end)

      # with rate 0, a trace with a failure would go whole; a refusal isn't one
      assert spans(fake) == []
      FitaSh.close(1000)
      :ets.delete(:fita_sh_state, :closed)
      start(fake)

      request("/rpc/run", fn ->
        Tracer.with_span "fees:account.rates", %{attributes: %{"ash.action": "rates"}} do
          Tracer.set_status(:error, @invalid)
        end
      end)

      span = Enum.find(spans(fake), &(&1["name"] == "fees:account.rates"))
      assert span["status"]["code"] in [nil, 0]
      assert attrs(span)["refusal.type"] == "invalid"
      assert attrs(span)["refusal.message"] =~ "Open the receiving account to see the fees."
    end

    test "a refusal with something raised in the same span stays a failure", %{fake: fake} do
      start(fake)

      Tracer.with_span "fees:account.rates" do
        Tracer.add_event("exception", %{"exception.message" => "boom"})
        Tracer.set_status(:error, @invalid)
      end

      assert [%{"status" => %{"code" => 2}}] = spans(fake)
    end

    test "the Invalid Error of a span that isn't Ash's stays a failure", %{fake: fake} do
      start(fake)

      Tracer.with_span "render" do
        Tracer.set_status(:error, @invalid)
      end

      assert [%{"status" => %{"code" => 2}}] = spans(fake)
    end

    test "the framework's other errors still are", %{fake: fake} do
      start(fake)

      for class <- ["Unknown", "Forbidden", "Framework"] do
        Tracer.with_span "fees:account.rates" do
          Tracer.set_status(:error, "\n#{class} Error\n\n* something")
        end
      end

      assert fake |> spans() |> Enum.map(& &1["status"]["code"]) == [2, 2, 2]
    end

    test "an exception with a 4xx status that escapes the request isn't a 500 nor a failure", %{
      fake: fake
    } do
      start(fake)

      conn = %{
        method: "POST",
        request_path: "/orders",
        query_string: "",
        scheme: :http,
        host: "h",
        port: 80,
        remote_ip: {127, 0, 0, 1},
        req_headers: [],
        status: nil,
        private: %{}
      }

      ref = make_ref()

      :telemetry.execute([:bandit, :request, :start], %{}, %{
        telemetry_span_context: ref,
        conn: conn
      })

      :telemetry.execute([:bandit, :request, :exception], %{}, %{
        telemetry_span_context: ref,
        conn: conn,
        kind: :error,
        exception: %RefusedError{},
        stacktrace: []
      })

      [span] = spans(fake)
      assert attrs(span)["http.response.status_code"] == "422"
      assert span["status"]["code"] in [nil, 0]
    end

    test "the refusal's message goes through the redaction by field name", %{fake: fake} do
      start(fake)

      conn = %{
        method: "POST",
        request_path: "/login",
        query_string: "",
        scheme: :http,
        host: "h",
        port: 80,
        remote_ip: {127, 0, 0, 1},
        req_headers: [],
        status: nil,
        private: %{}
      }

      ref = make_ref()

      :telemetry.execute([:bandit, :request, :start], %{}, %{
        telemetry_span_context: ref,
        conn: conn
      })

      :telemetry.execute([:bandit, :request, :exception], %{}, %{
        telemetry_span_context: ref,
        conn: conn,
        kind: :error,
        exception: %TokenError{token: "must-not-leak"},
        stacktrace: []
      })

      [span] = spans(fake)
      assert attrs(span)["http.response.status_code"] == "401"
      refute JSON.encode!(span) =~ "must-not-leak"
    end
  end
end
