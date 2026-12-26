defmodule FitaSh.Tracing.PropagationTest do
  @moduledoc """
  Where a trace goes on: in the app's own span (`FitaSh.span/3`), in the service it calls (only the addresses of
  `trace_propagation_targets`) and in the job a request queued, each with its own part of the trace.
  """
  use FitaSh.Case, async: false

  alias FitaSh.Tracing.Oban, as: Jobs

  require OpenTelemetry.Tracer, as: Tracer

  setup do
    for {{FitaSh.Tracing.Spans, :elsewhere, _} = key, _} <- :persistent_term.get(),
        do: :persistent_term.erase(key)

    for table <- [:fita_sh_tracing_waiting, :fita_sh_tracing_jobs, :fita_sh_tracing_decided],
        do: :ets.delete_all_objects(table)

    :ok
  end

  defp spans(fake) do
    assert FitaSh.flush(2000)

    for request <- FakeFita.requests(fake, "/v1/traces"),
        resource <- JSON.decode!(request.body)["resourceSpans"],
        scope <- resource["scopeSpans"],
        span <- scope["spans"],
        into: %{},
        do: {span["name"], span}
  end

  defp attrs(span),
    do: Map.new(span["attributes"], fn %{"key" => k, "value" => v} -> {k, hd(Map.values(v))} end)

  defp emit(event, meta), do: :telemetry.execute(event, %{}, meta)

  defp job(id, extra \\ %{}),
    do: Map.merge(%{id: id, worker: "Charge#{id}", queue: "q", meta: %{}}, extra)

  defp run(job, outcome \\ :ok) do
    emit([:oban, :job, :start], %{job: job, conf: %{name: Oban}})

    Tracer.with_span "query of #{job.id}", %{} do
      :ok
    end

    case outcome do
      :ok ->
        emit([:oban, :job, :stop], %{job: job, conf: %{name: Oban}, state: :success})

      :crash ->
        error = %RuntimeError{message: "crashed #{job.id}"}

        emit([:oban, :job, :exception], %{
          job: job,
          conf: %{name: Oban},
          kind: :error,
          reason: error,
          stacktrace: []
        })
    end
  end

  defp queue(jobs) do
    meta = %{conf: %{name: Oban}}

    case jobs do
      [job] -> emit([:oban, :engine, :insert_job, :stop], Map.put(meta, :job, job))
      jobs -> emit([:oban, :engine, :insert_all_jobs, :stop], Map.put(meta, :jobs, jobs))
    end
  end

  describe "FitaSh.span" do
    test "is a span of the trace, with the attributes, and an error that leaves it", %{fake: fake} do
      start(fake)

      Tracer.with_span "request", %{kind: :server} do
        assert FitaSh.span("price", %{items: 2, password: "x"}, fn ->
                 FitaSh.info("inside")
                 :priced
               end) == :priced

        assert_raise RuntimeError, fn -> FitaSh.span("charge", fn -> raise "refused" end) end
        assert catch_exit(FitaSh.span("leave", fn -> exit(:normal) end)) == :normal
        FitaSh.info("outside")
      end

      spans = spans(fake)
      assert spans["price"]["parentSpanId"] == spans["request"]["spanId"]
      assert %{"items" => "2", "password" => "[redacted]"} = attrs(spans["price"])
      assert %{"code" => 2, "message" => "refused"} = spans["charge"]["status"]
      assert [%{"name" => "exception"}] = spans["charge"]["events"]
      assert spans["leave"]["status"]["code"] == 0

      logs = Map.new(items(FakeFita.requests(fake, "/v1/logs")), &{&1["message"], &1["span_id"]})

      assert logs == %{
               "inside" => spans["price"]["spanId"],
               "outside" => spans["request"]["spanId"]
             }
    end

    test "an error caught outside carries the span it happened in", %{fake: fake} do
      start(fake)

      Tracer.with_span "request", %{kind: :server} do
        try do
          FitaSh.span("charge", fn -> raise "refused" end)
        rescue
          e -> FitaSh.capture_error(e, %{}, stacktrace: __STACKTRACE__)
        end
      end

      charge = spans(fake)["charge"]
      [envelope] = FakeFita.requests(fake, "/api/1/envelope/")
      assert envelope_event(envelope)["contexts"]["trace"]["span_id"] == charge["spanId"]
    end
  end

  describe "the traceparent" do
    test "only goes to the targets, and nowhere by default", %{fake: fake} do
      start(fake, trace_propagation_targets: ["stock.internal", "*.shop.example"])

      Tracer.with_span "request", %{} do
        {trace_id, span_id} = FitaSh.Tracing.current()
        header = [{"traceparent", "00-#{trace_id}-#{span_id}-01"}]
        assert FitaSh.Tracing.headers("https://stock.internal/items") == header
        assert FitaSh.Tracing.headers("https://api.shop.example/") == header
        assert FitaSh.Tracing.headers("https://other.example/") == []
        assert FitaSh.Tracing.headers(nil) == []
      end

      assert FitaSh.Tracing.headers("https://stock.internal/items") == []
      FitaSh.close()
      reset()
      start(fake)

      Tracer.with_span "request", %{} do
        assert FitaSh.Tracing.headers("https://stock.internal/items") == []
      end
    end
  end

  test "a request that comes with a traceparent keeps its spans together: one error takes them all",
       %{
         fake: fake
       } do
    start(fake, sample_rate: 0.0)
    remote = :otel_tracer.from_remote_span(0xABC, 0xDEF, 0)
    token = :otel_ctx.attach(:otel_tracer.set_current_span(:otel_ctx.new(), remote))

    Tracer.with_span "request", %{kind: :server} do
      Tracer.with_span "fine", %{} do
        FitaSh.with_user("ana", fn -> :ok end)
      end

      Tracer.with_span "query", %{} do
        Tracer.set_status(:error, "timeout")
      end
    end

    :otel_ctx.detach(token)
    spans = spans(fake)
    assert spans |> Map.keys() |> Enum.sort() == ["fine", "query", "request"]
    assert attrs(spans["request"])["enduser.id"] == "ana"
  end

  describe "the job" do
    test "goes on in the trace of the request that queued it, one or many", %{fake: fake} do
      start(fake)

      Tracer.with_span "request", %{kind: :server} do
        queue([job(1)])
        queue([job(2), job(3, %{conflict?: true})])
      end

      for id <- 1..3, do: Task.await(Task.async(fn -> run(job(id)) end))
      # nobody queued it from a trace
      run(job(9))
      spans = spans(fake)
      request = spans["request"]

      for id <- 1..2 do
        span = spans["Charge#{id} process"]
        assert span["traceId"] == request["traceId"]
        assert span["parentSpanId"] == request["spanId"]
        assert spans["query of #{id}"]["parentSpanId"] == span["spanId"]
      end

      # the one that already existed came from another request
      for id <- [3, 9] do
        refute spans["Charge#{id} process"]["traceId"] == request["traceId"]
        refute spans["Charge#{id} process"]["parentSpanId"]
      end

      # once done, it is forgotten; one that failed stays, for the next attempt
      assert :ets.info(:fita_sh_tracing_jobs, :size) == 0
    end

    test "trace/1 writes it in the meta, for another node", %{fake: fake} do
      start(fake)
      changeset = %{changes: %{args: %{}, meta: %{"source" => "x"}}}

      written =
        Tracer.with_span "request", %{kind: :server} do
          assert [%{changes: %{meta: %{"traceparent" => _}}}] =
                   Jobs.trace([%{changes: %{}}])

          Jobs.trace(changeset)
        end

      assert %{"source" => "x", "traceparent" => text} = written.changes.meta
      run(job(4, %{meta: written.changes.meta}))
      spans = spans(fake)
      assert text =~ spans["request"]["traceId"]
      assert spans["Charge4 process"]["parentSpanId"] == spans["request"]["spanId"]

      # outside a trace, and what isn't a changeset, come back as they were
      assert Jobs.trace(changeset) == changeset
      assert Jobs.trace(:other) == :other

      for wrong <- [
            "",
            "00-zz-1-01",
            "00-#{String.duplicate("0", 32)}-#{String.duplicate("0", 16)}-01",
            7
          ] do
        run(job(5, %{meta: %{"traceparent" => wrong}}))
      end

      refute spans(fake)["Charge5 process"]["parentSpanId"]
    end

    test "a job queued by what is left out of the traces is a trace of its own", %{fake: fake} do
      start(fake)

      Tracer.with_span "GET", %{kind: :server, attributes: %{"url.path": "/health"}} do
        queue([job(6)])
        assert Jobs.trace(%{changes: %{}}) == %{changes: %{}}
      end

      run(job(6))
      assert %{"Charge6 process" => span} = spans = spans(fake)
      refute is_map_key(spans, "GET")
      refute span["parentSpanId"]
    end

    test "unsampled: the error of the job goes with its own part, whatever the request did", %{
      fake: fake
    } do
      start(fake, sample_rate: 0.0)

      Tracer.with_span "request", %{kind: :server} do
        queue([job(7), job(8)])
      end

      run(job(7), :crash)
      run(job(8))
      assert fake |> spans() |> Map.keys() |> Enum.sort() == ["Charge7 process", "query of 7"]
    end

    test "unsampled: a job that ends well before the request doesn't take its error away", %{
      fake: fake
    } do
      start(fake, sample_rate: 0.0)

      Tracer.with_span "request", %{kind: :server} do
        queue([job(10)])
        Task.start(fn -> run(job(10)) end)
        Process.sleep(100)

        Tracer.with_span "query", %{} do
          Tracer.set_status(:error, "timeout")
        end
      end

      assert fake |> spans() |> Map.keys() |> Enum.sort() == ["query", "request"]
    end

    test "the user of the job goes on the job's span, and not on the request's", %{fake: fake} do
      start(fake)

      Tracer.with_span "request", %{kind: :server} do
        queue([job(11)])

        Task.start(fn ->
          emit([:oban, :job, :start], %{job: job(11), conf: %{name: Oban}})
          FitaSh.with_user("bia", fn -> :ok end)
          emit([:oban, :job, :stop], %{job: job(11), conf: %{name: Oban}})
        end)

        Process.sleep(100)
        FitaSh.with_user("ana", fn -> :ok end)
      end

      spans = spans(fake)
      assert attrs(spans["request"])["enduser.id"] == "ana"
      assert attrs(spans["Charge11 process"])["enduser.id"] == "bia"
    end
  end

  test "the address of an outgoing call loses what can be a secret, whoever made the span", %{
    fake: fake
  } do
    start(fake)
    token = String.duplicate("a1", 12)

    for {name, attributes} <- [
          {"new",
           %{
             "url.full" => "https://u:p@api.shop.example/f/#{token}?token=1&page=2#x",
             "server.address" => "api.shop.example"
           }},
          {"old",
           %{
             "http.url": "https://hooks.slack.com/services/T0/B0/x",
             "http.target": "/services/T0/B0/x"
           }}
        ] do
      Tracer.with_span name, %{kind: :client, attributes: attributes} do
        :ok
      end
    end

    Tracer.with_span "server", %{kind: :server, attributes: %{"url.path" => "/f/#{token}"}} do
      :ok
    end

    spans = spans(fake)

    assert attrs(spans["new"])["url.full"] ==
             "https://api.shop.example/f/[redacted]?token=[redacted]&page=2"

    assert %{"http.url" => "https://hooks.slack.com/[redacted]", "http.target" => "/[redacted]"} =
             attrs(spans["old"])

    assert attrs(spans["server"])["url.path"] == "/f/#{token}"
  end

  test "a static file doesn't become a trace, unless the option keeps it", %{fake: fake} do
    file = fn name ->
      attributes = %{"url.path" => "/assets/app.js", "http.request.method" => "GET"}

      Tracer.with_span name, %{kind: :server, attributes: attributes} do
        :ok
      end
    end

    start(fake)
    file.("left out")
    assert FitaSh.close(2000)
    reset()
    start(fake, ignore_static_assets: false)
    file.("kept")
    assert Map.keys(spans(fake)) == ["kept"]
  end
end
