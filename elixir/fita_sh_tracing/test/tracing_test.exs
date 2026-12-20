defmodule FitaSh.TracingTest do
  use ExUnit.Case, async: false

  require OpenTelemetry.Tracer, as: Tracer
  require Record

  Record.defrecordp(
    :span_ctx,
    Record.extract(:span_ctx, from_lib: "opentelemetry_api/include/opentelemetry.hrl")
  )

  alias FitaSh.FakeFita
  alias FitaSh.Tracing.{Otlp, Sampler, Tail}

  @toggle %{
    "key" => "new-checkout",
    "kind" => "toggle",
    "on" => true,
    "fallback" => "off",
    "rest" => "off",
    "variants" => [%{"key" => "on", "value" => "true"}, %{"key" => "off", "value" => "false"}],
    "rules" => [%{"who" => %{"kind" => "everyone"}, "percent" => 100, "split" => %{"on" => 100}}]
  }

  setup do
    :ets.delete(:fita_sh_state, :closed)
    :ets.delete_all_objects(:fita_sh_tracing_waiting)
    fake = FakeFita.start()
    FakeFita.respond(fake, "/v1/flags/rules", {200, [], JSON.encode!(%{"flags" => [@toggle]})})

    on_exit(fn ->
      FitaSh.close(1000)
      FakeFita.stop(fake)
      :ets.delete(:fita_sh_state, :closed)
    end)

    %{fake: fake}
  end

  defp start(fake) do
    FitaSh.init(
      key: "fita_br_sec_test1234567890",
      host: fake.url,
      service: "traces",
      release: "r1"
    )

    assert FitaSh.ready(2000)
  end

  # a Bandit request, through the :telemetry events, with a fake conn
  defp request(path, query, fun, status \\ 200) do
    ref = make_ref()

    conn = %{
      method: "GET",
      request_path: path,
      query_string: query,
      scheme: :http,
      host: "localhost",
      port: 4000,
      remote_ip: {127, 0, 0, 1},
      req_headers: [{"user-agent", "test"}],
      status: nil,
      private: %{}
    }

    :telemetry.execute([:bandit, :request, :start], %{}, %{telemetry_span_context: ref, conn: conn})
    result = fun.()
    conn = %{conn | status: status, private: %{plug_route: {"/v1/checkout", nil}}}
    :telemetry.execute([:bandit, :request, :stop], %{}, %{telemetry_span_context: ref, conn: conn})
    result
  end

  defp spans(fake) do
    fake
    |> FakeFita.wait("/v1/traces")
    |> Enum.flat_map(&JSON.decode!(&1.body)["resourceSpans"])
    |> Enum.flat_map(fn rs ->
      Enum.flat_map(rs["scopeSpans"], fn ss ->
        Enum.map(ss["spans"], &Map.put(&1, "resource", rs["resource"]))
      end)
    end)
  end

  defp attrs(span), do: Map.new(span["attributes"], fn %{"key" => k, "value" => v} -> {k, v} end)

  test "the request becomes a span, with the user, the flag, the error and the log inside it", %{
    fake: fake
  } do
    start(fake)

    {trace_id, error_id} =
      request(
        "/v1/checkout",
        "token=must-not-leak&id=7",
        fn ->
          FitaSh.with_user("u_4932", fn ->
            assert FitaSh.flag("new-checkout", false)
            FitaSh.info("charging order")
            id = FitaSh.capture_error(%RuntimeError{message: "gateway down"})
            {elem(FitaSh.Tracing.current(), 0), id}
          end)
        end,
        502
      )

    assert FitaSh.flush(2000)
    [span] = spans(fake)
    a = attrs(span)
    assert span["traceId"] == trace_id
    assert span["kind"] == 2
    assert span["name"] == "GET /v1/checkout"
    assert span["status"]["code"] == 2
    assert a["enduser.id"] == %{"stringValue" => "u_4932"}
    assert a["flag.new-checkout"] == %{"stringValue" => "on"}
    assert a["url.query"] == %{"stringValue" => "token=[redacted]&id=7"}
    assert a["http.response.status_code"] == %{"intValue" => "502"}
    assert a["http.route"] == %{"stringValue" => "/v1/checkout"}
    assert [%{"name" => "exception"} = event] = span["events"]
    assert %{"exception.message" => %{"stringValue" => "gateway down"}} = attrs(event)

    resource = attrs(span["resource"])
    assert resource["service.name"] == %{"stringValue" => "traces"}
    assert resource["service.version"] == %{"stringValue" => "r1"}
    assert resource["telemetry.sdk.language"] == %{"stringValue" => "elixir"}

    [log] = fake |> FakeFita.requests("/v1/logs") |> Enum.flat_map(&JSON.decode!(&1.body))
    assert log["trace_id"] == trace_id
    assert log["span_id"] == span["spanId"]

    [envelope] = FakeFita.requests(fake, "/api/1/envelope/")
    [_, _, event, ""] = String.split(envelope.body, "\n")
    event = JSON.decode!(event)
    assert event["event_id"] == error_id
    assert event["contexts"]["trace"] == %{"trace_id" => trace_id, "span_id" => span["spanId"]}

    [traces] = FakeFita.requests(fake, "/v1/traces")
    assert traces.headers["authorization"] == "Bearer fita_br_sec_test1234567890"
    refute traces.body =~ "must-not-leak"
  end

  test "the user and the variant also go on the root span of the request", %{fake: fake} do
    start(fake)

    Tracer.with_span "root", %{kind: :client} do
      request("/x", "", fn ->
        FitaSh.with_user("u1", fn -> FitaSh.flag("new-checkout", false) end)
      end)
    end

    assert FitaSh.flush(2000)
    spans = spans(fake)
    assert length(spans) == 2
    root = Enum.find(spans, &(&1["name"] == "root"))
    server = Enum.find(spans, &(&1["kind"] == 2))
    assert server["parentSpanId"] == root["spanId"]

    for span <- [root, server] do
      assert attrs(span)["flag.new-checkout"] == %{"stringValue" => "on"}
      assert attrs(span)["enduser.id"] == %{"stringValue" => "u1"}
    end
  end

  test "the SDK's own request stays out of tracing" do
    task =
      Task.async(fn ->
        FitaSh.Guard.quiet()

        Tracer.with_span "send", %{} do
          :otel_span.is_recording(Tracer.current_span_ctx())
        end
      end)

    refute Task.await(task)

    Tracer.with_span "from the app", %{} do
      assert :otel_span.is_recording(Tracer.current_span_ctx())
    end
  end

  test "before the SDK is on, the spans wait, and go out afterwards", %{fake: fake} do
    Tracer.with_span "early", %{} do
      :ok
    end

    assert FakeFita.requests(fake, "/v1/traces") == []
    start(fake)
    assert FitaSh.flush(2000)
    assert [%{"name" => "early"}] = spans(fake)
  end

  test "the conversion to OTLP: ids, times, types and the redaction" do
    Tracer.with_span "conversion", %{
      kind: :producer,
      attributes: %{senha: "x", n: 1, f: 1.5, ok: true, l: ["a", "b"]}
    } do
      Tracer.set_status(:error, "cpf 529.982.247-25")
    end

    [{_, span}] = :ets.tab2list(:fita_sh_tracing_waiting)

    clean = &FitaSh.Redact.redact(&1, FitaSh.Redact.policy())

    %{"scopeSpans" => [%{"spans" => [json]}]} =
      Otlp.resource_spans([span], %{}, clean)

    assert json["traceId"] =~ ~r/^[0-9a-f]{32}$/
    assert json["spanId"] =~ ~r/^[0-9a-f]{16}$/
    assert json["kind"] == 4

    assert String.to_integer(json["endTimeUnixNano"]) >=
             String.to_integer(json["startTimeUnixNano"])

    assert String.to_integer(json["startTimeUnixNano"]) > 1_700_000_000_000_000_000
    assert json["status"] == %{"code" => 2, "message" => "cpf [redacted]"}

    assert attrs(json) == %{
             "senha" => %{"stringValue" => "[redacted]"},
             "n" => %{"intValue" => "1"},
             "f" => %{"doubleValue" => 1.5},
             "ok" => %{"boolValue" => true},
             "l" => %{
               "arrayValue" => %{"values" => [%{"stringValue" => "a"}, %{"stringValue" => "b"}]}
             }
           }
  end

  test "the span's name and the event's go through the redaction too", %{fake: fake} do
    start(fake)

    Tracer.with_span "GET /cb?token=must-not-leak", %{} do
      Tracer.add_event("called with Bearer must-not-leak-1", %{"cpf 529.982.247-25" => 1})
    end

    assert FitaSh.flush(3000)
    body = fake |> FakeFita.requests("/v1/traces") |> Enum.map_join(& &1.body)
    assert body =~ "GET /cb?token=[redacted]"
    assert body =~ "called with Bearer [redacted]"
    refute body =~ "must-not-leak"
    refute body =~ "529.982"
  end

  test "the span's name, the event's and the status message follow contract/traces.json",
       %{fake: fake} do
    cases =
      Path.expand("../../../contract/traces.json", __DIR__)
      |> File.read!()
      |> JSON.decode!()
      |> Map.fetch!("names")

    assert length(cases) > 3
    start(fake)

    for %{"input" => input} <- cases do
      Tracer.with_span input, %{} do
        Tracer.add_event(input, %{})
        Tracer.set_status(:error, input)
      end
    end

    assert FitaSh.flush(3000)

    got =
      for request <- FakeFita.requests(fake, "/v1/traces"),
          resource <- JSON.decode!(request.body)["resourceSpans"],
          scope <- resource["scopeSpans"],
          %{"name" => name, "events" => [event], "status" => status} <- scope["spans"],
          do: [name, event["name"], status["message"]]

    assert Enum.sort(got) == Enum.sort(for c <- cases, do: List.duplicate(c["expected"], 3))
  end

  test "the app configures OpenTelemetry; without Fita's processor, the package only warns" do
    assert FitaSh.Tracing.Application.configured?()
    previous = Application.get_env(:opentelemetry, :processors)

    try do
      Application.put_env(:opentelemetry, :processors, [{:otel_batch_processor, %{}}])
      refute FitaSh.Tracing.Application.configured?()

      Application.put_env(:opentelemetry, :processors, [
        {:otel_batch_processor, %{}},
        {FitaSh.Tracing.Processor, %{}}
      ])

      assert FitaSh.Tracing.Application.configured?()
    after
      Application.put_env(:opentelemetry, :processors, previous)
    end

    me = self()

    :logger.add_handler(:fita_sh_tracing_test, __MODULE__.Warnings, %{
      level: :all,
      config: %{pid: me}
    })

    try do
      FitaSh.Tracing.Application.warn_unconfigured()
      assert_receive {:warning, warning}
      assert warning =~ "FitaSh.Tracing.Processor"
    after
      :logger.remove_handler(:fita_sh_tracing_test)
    end
  end

  test "the trace rate: FITA_SAMPLE_RATE wins over the option" do
    assert Sampler.rate(0.25) == 0.25
    assert Sampler.rate(nil) == 1.0
    System.put_env("FITA_SAMPLE_RATE", "0.1")

    try do
      assert Sampler.rate(0.25) == 0.1
      System.put_env("FITA_SAMPLE_RATE", "7")
      assert Sampler.rate(0.25) == 1.0
    after
      System.delete_env("FITA_SAMPLE_RATE")
    end
  end

  describe "a trace with an error goes whole" do
    defp start_rate(fake, rate) do
      FitaSh.init(
        key: "fita_br_sec_test1234567890",
        host: fake.url,
        service: "traces",
        sample_rate: rate
      )

      assert FitaSh.ready(2000)
    end

    test "with sample_rate 0, the request with an error arrives whole and the one without doesn't arrive",
         %{
           fake: fake
         } do
      start_rate(fake, 0.0)

      request("/ok", "", fn ->
        Tracer.with_span "query", %{} do
          :ok
        end
      end)

      {trace_id, task_trace} =
        request("/error", "", fn ->
          Tracer.with_span "query", %{} do
            :ok
          end

          # the log of a task of the request carries its trace
          task_trace =
            Task.async(fn ->
              FitaSh.info("in the task")
              FitaSh.Tracing.current()
            end)
            |> Task.await()

          Tracer.with_span "charge", %{} do
            FitaSh.capture_error(%RuntimeError{message: "gateway down"})
          end

          {elem(FitaSh.Tracing.current(), 0), task_trace}
        end)

      assert elem(task_trace, 0) == trace_id
      assert FitaSh.flush(2000)
      spans = spans(fake)
      assert Enum.all?(spans, &(&1["traceId"] == trace_id))

      assert spans |> Enum.map(& &1["name"]) |> Enum.sort() == [
               "GET /v1/checkout",
               "charge",
               "query"
             ]

      [log] = fake |> FakeFita.requests("/v1/logs") |> Enum.flat_map(&JSON.decode!(&1.body))
      assert log["trace_id"] == trace_id
    end

    test "a 5xx response status is an error too", %{fake: fake} do
      start_rate(fake, 0.0)
      request("/failed", "", fn -> :ok end, 503)
      assert FitaSh.flush(2000)
      assert [%{"status" => %{"code" => 2}}] = spans(fake)
    end

    test "with sample_rate 1, nothing waits", %{fake: fake} do
      start_rate(fake, 1.0)

      Tracer.with_span "root", %{} do
        Tracer.with_span "child", %{} do
          :ok
        end

        # the child has already gone out before the root ends
        assert :ets.info(:fita_sh_tracing_held, :size) == 0
      end

      assert FitaSh.flush(2000)
      assert length(spans(fake)) == 2
    end

    test "a trace past the waiting time follows the sampling, with a warning", %{fake: fake} do
      start_rate(fake, 0.0)

      :logger.add_handler(:fita_sh_tracing_test, __MODULE__.Warnings, %{
        level: :all,
        config: %{pid: self()}
      })

      try do
        Tracer.with_span "slow root", %{} do
          Tracer.with_span "child", %{} do
            :ok
          end

          assert :ets.info(:fita_sh_tracing_held, :size) == 1
          Tail.sweep(0)
          assert :ets.info(:fita_sh_tracing_held, :size) == 0
          assert_receive {:warning, warning}
          assert warning =~ "it isn't sent"
        end
      after
        :logger.remove_handler(:fita_sh_tracing_test)
      end

      assert FitaSh.flush(2000)
      assert spans(fake) == []
    end
  end

  test "the trace rate: FITA_SAMPLE_RATE, init, the sampler's option", %{fake: fake} do
    config = Sampler.setup(%{rate: 0.25})
    ctx = :otel_ctx.new()
    # a trace_id that only a 100% rate catches
    id = 0x7FFFFFFFFFFFFFFF - 1

    decide = fn ->
      elem(Sampler.should_sample(ctx, id, [], "x", :server, %{}, config), 0)
    end

    assert decide.() == :record_only
    FitaSh.init(key: "fita_br_sec_test1234567890", host: fake.url, sample_rate: 1.0)
    assert decide.() == :record_and_sample
    FitaSh.close(500)
    :ets.delete(:fita_sh_state, :closed)

    System.put_env("FITA_SAMPLE_RATE", "0")

    try do
      FitaSh.init(key: "fita_br_sec_test1234567890", host: fake.url, sample_rate: 1.0)
      assert decide.() == :record_only
    after
      System.delete_env("FITA_SAMPLE_RATE")
    end
  end

  describe "the single rule of the traces" do
    setup do
      on_exit(fn -> Application.delete_env(:fita_sh_tracing, :limits) end)
    end

    defp init_rate(fake, rate) do
      FitaSh.init(
        key: "fita_br_sec_test1234567890",
        host: fake.url,
        service: "traces",
        sample_rate: rate
      )

      assert FitaSh.ready(2000)
    end

    # the names of the spans that went out, without waiting when nothing did
    defp sent(fake) do
      assert FitaSh.flush(2000)

      fake
      |> FakeFita.requests("/v1/traces")
      |> Enum.flat_map(&JSON.decode!(&1.body)["resourceSpans"])
      |> Enum.flat_map(& &1["scopeSpans"])
      |> Enum.flat_map(& &1["spans"])
      |> Enum.map(& &1["name"])
      |> Enum.sort()
    end

    test "the sampling cut is the one in contract/traces.json" do
      cases =
        Path.expand("../../../contract/traces.json", __DIR__)
        |> File.read!()
        |> JSON.decode!()
        |> Map.fetch!("cases")

      assert length(cases) > 10

      for %{"trace_id" => hex, "rate" => rate, "expected" => expected} <- cases do
        got = Sampler.chosen?(String.to_integer(hex, 16), rate)
        assert got == expected, "#{hex} at the rate #{rate}: got #{got}, expected #{expected}"
      end
    end

    test "a traceparent from outside doesn't decide; a parent in this VM does", %{fake: fake} do
      init_rate(fake, 0.0)
      config = Sampler.setup(%{})
      trace_id = 0x4BF92F3577B34DA6A3CE929D0E0E4736
      remote = :otel_tracer.from_remote_span(trace_id, 0x00F067AA0BA902B7, 1)
      assert span_ctx(remote, :is_remote)
      local = span_ctx(remote, is_remote: false)

      decide = fn parent ->
        ctx = :otel_tracer.set_current_span(:otel_ctx.new(), parent)
        elem(Sampler.should_sample(ctx, trace_id, [], "x", :server, %{}, config), 0)
      end

      assert decide.(remote) == :record_only
      assert decide.(local) == :record_and_sample
    end

    for {form, opts} <- [
          {"the ERROR status", %{status: true}},
          {"the error.type attribute", %{attributes: %{"error.type" => "timeout"}}},
          {"the exception event", %{event: true}},
          {"a server span with http.response.status_code 5xx",
           %{kind: :server, attributes: %{"http.response.status_code" => 503}}},
          {"a server span with the old http.status_code 5xx",
           %{kind: :server, attributes: %{"http.status_code" => 500}}},
          {"a server span with the 5xx status as text",
           %{kind: :server, attributes: %{"http.status_code" => "502"}}}
        ] do
      @opts opts
      test "an error is #{form}: the trace goes whole", %{fake: fake} do
        init_rate(fake, 0.0)
        opts = @opts

        Tracer.with_span "root", %{} do
          Tracer.with_span "before", %{} do
            :ok
          end

          Tracer.with_span "with error", %{
            kind: Map.get(opts, :kind, :internal),
            attributes: Map.get(opts, :attributes, %{})
          } do
            if opts[:status], do: Tracer.set_status(:error, "")
            if opts[:event], do: Tracer.add_event("exception", %{"exception.message" => "x"})
          end
        end

        assert sent(fake) == ["before", "root", "with error"]
      end
    end

    test "a client span with 5xx isn't an error by the attribute", %{fake: fake} do
      init_rate(fake, 0.0)

      Tracer.with_span "root", %{} do
        Tracer.with_span "call", %{
          kind: :client,
          attributes: %{"http.response.status_code" => 503}
        } do
          :ok
        end
      end

      assert sent(fake) == []
    end

    test "the limit of spans kept in all: the trace that goes over is left out", %{fake: fake} do
      init_rate(fake, 0.0)
      Application.put_env(:fita_sh_tracing, :limits, %{held: 3})
      :persistent_term.erase({FitaSh.Tracing.Tail, :warned, :held})
      :ets.delete(:fita_sh_state, {:warned, "tracing:held"})

      :logger.add_handler(:fita_sh_tracing_test, __MODULE__.Warnings, %{
        level: :all,
        config: %{pid: self()}
      })

      try do
        Tracer.with_span "root", %{} do
          for _ <- 1..5 do
            Tracer.with_span "child", %{} do
              :ok
            end
          end

          assert :ets.info(:fita_sh_tracing_held, :size) <= 3
          assert_receive {:warning, warning}
          assert warning =~ "3 spans"

          # the trace was already left out: an error past the limit stays with it, and doesn't go half-way
          Tracer.with_span "with error", %{} do
            Tracer.set_status(:error, "")
          end
        end
      after
        :logger.remove_handler(:fita_sh_tracing_test)
      end

      assert sent(fake) == []
    end

    test "the limit of traces waiting: a new trace that goes over is left out", %{fake: fake} do
      init_rate(fake, 0.0)
      Application.put_env(:fita_sh_tracing, :limits, %{traces: 1})

      Tracer.with_span "first", %{} do
        Tracer.with_span "child 1", %{} do
          :ok
        end

        Task.async(fn ->
          Tracer.with_span "second", %{} do
            Tracer.with_span "child 2", %{} do
              :ok
            end

            assert :ets.info(:fita_sh_tracing_traces, :size) == 1

            Tracer.with_span "child 2 with error", %{} do
              Tracer.set_status(:error, "")
            end
          end
        end)
        |> Task.await()

        Tracer.with_span "child 1 with error", %{} do
          Tracer.set_status(:error, "")
        end
      end

      # the first one was waiting and goes whole; the second went over the limit and was left out, error included
      assert sent(fake) == ["child 1", "child 1 with error", "first"]
    end

    test "going over a limit after an error has been seen: the trace goes", %{fake: fake} do
      init_rate(fake, 0.0)
      Application.put_env(:fita_sh_tracing, :limits, %{spans: 1, held: 1, traces: 1})

      Tracer.with_span "root", %{} do
        Tracer.with_span "with error", %{} do
          Tracer.set_status(:error, "")
        end

        # another trace fills the wait (1 trace, 1 span kept) and stays open
        me = self()

        task =
          Task.async(fn ->
            Tracer.with_span "other", %{} do
              Tracer.with_span "other child", %{} do
                :ok
              end

              send(me, :full)
              assert_receive :may_end, 2000
            end
          end)

        assert_receive :full, 2000
        assert :ets.info(:fita_sh_tracing_held, :size) == 1

        # this trace goes over 1 span and finds the wait full: it goes, because it already had an error
        for _ <- 1..3 do
          Tracer.with_span "after", %{} do
            :ok
          end
        end

        send(task.pid, :may_end)
        Task.await(task)
      end

      assert sent(fake) == ["after", "after", "after", "root", "with error"]
    end

    test "going over the limit of decisions forgets only the oldest ones", %{fake: fake} do
      init_rate(fake, 0.0)
      Application.put_env(:fita_sh_tracing, :limits, %{decided: 3})

      other = fn ->
        Task.async(fn ->
          Tracer.with_span "other", %{} do
            :ok
          end
        end)
        |> Task.await()
      end

      other.()
      other.()

      Tracer.with_span "root", %{} do
        Tracer.with_span "with error", %{} do
          Tracer.set_status(:error, "")
        end

        # the fourth decision goes over the limit: the oldest one leaves, and not this trace's
        other.()

        Tracer.with_span "after", %{} do
          :ok
        end
      end

      assert sent(fake) == ["after", "root", "with error"]
    end
  end

  defmodule Warnings do
    @moduledoc false
    def log(%{meta: %{domain: [:fita_sh | _]}, msg: {format, args}}, %{config: %{pid: pid}}) do
      send(pid, {:warning, format |> :io_lib.format(args) |> IO.chardata_to_string()})
    end

    def log(%{meta: %{domain: [:fita_sh | _]}, msg: {:string, text}}, %{config: %{pid: pid}}) do
      send(pid, {:warning, IO.chardata_to_string(text)})
    end

    def log(_event, _config), do: :ok
  end
end
