defmodule FitaSh.Tracing.NeverBreaksTest do
  @moduledoc """
  A defect in this package, or a term from the app that can't be read, never takes down whoever opens, closes or
  annotates a span; and what goes out in the trace carries no secret.
  """
  use FitaSh.Case, async: false

  require OpenTelemetry.Tracer, as: Tracer
  require Record

  Record.defrecordp(
    :span_ctx,
    Record.extract(:span_ctx, from_lib: "opentelemetry_api/include/opentelemetry.hrl")
  )

  alias FitaSh.BadTerms
  alias FitaSh.Tracing.{Otlp, Processor, Sampler, SpanRecord, Tail}

  require SpanRecord

  # whatever an earlier test left waiting for the SDK to start
  setup do
    :ets.delete_all_objects(:fita_sh_tracing_waiting)
    :ok
  end

  defp bodies(fake) do
    assert FitaSh.flush(2000)
    fake |> FakeFita.requests("/v1/traces") |> Enum.map_join(& &1.body)
  end

  test "the error on the span goes out without the value of the sensitive field in the message", %{
    fake: fake
  } do
    start(fake)
    secret = Enum.random([%{senha: "s3cret-1", id: 7}])

    Tracer.with_span "charge", %{} do
      try do
        {:ok, _} = secret
      rescue
        e -> FitaSh.capture_error(e, %{}, stacktrace: __STACKTRACE__)
      end
    end

    body = bodies(fake)
    assert body =~ "MatchError"
    assert body =~ ~S(id: \"…\")
    refute body =~ "s3cret-1"
  end

  test "an exception with an unreadable message still marks the span as an error", %{fake: fake} do
    start(fake)

    Tracer.with_span "charge", %{} do
      FitaSh.capture_error(%BadTerms.BadError{code: 7})
    end

    assert bodies(fake) =~ "FitaSh.BadTerms.BadError"
  end

  test "sampling that breaks doesn't keep the app from opening the span" do
    # a parent span in this VM with its mark spoiled by another library
    parent = :otel_tracer.from_remote_span(1, 2, 1) |> span_ctx(is_remote: false, trace_flags: :x)
    ctx = :otel_tracer.set_current_span(:otel_ctx.new(), parent)
    config = Sampler.setup(%{})
    assert {:drop, [], _state} = Sampler.should_sample(ctx, 1, [], "x", :server, %{}, config)
    assert :otel_tracer.start_span(ctx, :opentelemetry.get_tracer(), "x", %{}) |> is_tuple()
  end

  test "a processor that breaks returns the span as it came" do
    assert Processor.on_start(%{}, :not_a_span, %{}) == :not_a_span
    assert Processor.on_end(:not_a_span, %{}) == true
  end

  # the connection's (or the job's) process stays alive and serves the next one: a span that didn't close would
  # put the following work in the previous one's trace
  for {name, start, stop, meta, bad} <- [
        {"a Bandit request", [:bandit, :request, :start], [:bandit, :request, :stop], %{},
         %{error: {:not, :a, :text}}},
        {"an Oban job", [:oban, :job, :start], [:oban, :job, :stop], %{job: %{worker: "Charge"}},
         %{state: {:not, :a, :text}}}
      ] do
    @tag start: start, stop: stop, meta: meta, bad: bad
    test "#{name} that can't be annotated at the end still closes the span", c do
      meta = Map.put(c.meta, :telemetry_span_context, make_ref())
      :telemetry.execute(c.start, %{}, meta)
      assert FitaSh.Tracing.current() != nil
      :telemetry.execute(c.stop, %{}, Map.merge(meta, c.bad))
      assert FitaSh.Tracing.current() == nil
    end
  end

  test "a malformed attribute, event and time: the span goes out with what can be read" do
    clean = & &1

    attributes = %{
      :pix => :card,
      "list" => [1, {:a, 1}, nil],
      "nothing" => nil,
      "tuple" => {1, 2},
      7 => "seven"
    }

    assert [
             %{"key" => "7", "value" => %{"stringValue" => "seven"}},
             %{"key" => "list", "value" => %{"arrayValue" => %{"values" => [_, tuple]}}},
             %{"key" => "pix", "value" => %{"stringValue" => "card"}},
             %{"key" => "tuple", "value" => %{"stringValue" => "{1, 2}"}}
           ] = Otlp.attributes(attributes, clean)

    assert tuple == %{"stringValue" => "{:a, 1}"}

    malformed = SpanRecord.span(trace_id: 1, span_id: 2, name: ~c"list", attributes: 7, events: 7)
    assert SpanRecord.attributes(%{"a" => 1}) == %{"a" => 1}

    assert %{"scopeSpans" => [%{"scope" => %{"name" => ""}, "spans" => [json]}]} =
             Otlp.resource_spans([{malformed, %{}}], %{}, clean)

    assert %{
             "name" => "list",
             "attributes" => [],
             "events" => [],
             "startTimeUnixNano" => "0",
             "status" => %{"code" => 0}
           } = json
  end

  test "the SDK's application stops and starts again, with the app's :telemetry", %{fake: fake} do
    start(fake)
    # inside the stop, a call to the application controller would wait for itself, forever
    task = Task.async(fn -> Application.stop(:fita_sh) end)
    assert {:ok, :ok} = Task.yield(task, 10_000) || Task.shutdown(task, :brutal_kill)
    assert {:ok, _} = Application.ensure_all_started(:fita_sh)
    assert Enum.count(:telemetry.list_handlers([]), &(&1.id == FitaSh.Integrations)) <= 1
  end

  test "a processor written twice in the list delivers each span once", %{fake: fake} do
    start(fake)
    now = :opentelemetry.timestamp()

    for id <- [71, 72] do
      span =
        SpanRecord.span(
          trace_id: 7,
          span_id: id,
          name: "span #{id}",
          kind: :internal,
          trace_flags: 1,
          is_recording: true,
          start_time: now,
          end_time: now,
          attributes: :otel_attributes.new([], 128, :infinity)
        )

      for _ <- 1..2, do: assert(Processor.on_start(%{}, span, %{}) == span)
      for _ <- 1..2, do: assert(Processor.on_end(span, %{}) == true)
    end

    assert ["span 71", "span 72"] = ~r/span 7\d/ |> Regex.scan(bodies(fake)) |> List.flatten()
  end

  test "the remembered root spans are capped", %{fake: fake} do
    start(fake)

    Tracer.with_span "the first one", %{} do
      for i <- 1..50_000, do: :ets.insert(:fita_sh_tracing_roots, {{:fake, i}, i})

      Tracer.with_span "other", %{kind: :server} do
        assert :ets.info(:fita_sh_tracing_roots, :size) <= 2
      end
    end

    assert bodies(fake) =~ "the first one"
  end

  test "before the SDK is on, the wait is capped, and the oldest one leaves" do
    :ets.delete_all_objects(:fita_sh_tracing_waiting)
    for i <- 1..2005, do: Tracer.with_span("t#{i}", %{}, do: :ok)
    assert :ets.info(:fita_sh_tracing_waiting, :size) == 2000
    {_key, {span, _extra}} = hd(:ets.tab2list(:fita_sh_tracing_waiting))
    assert SpanRecord.span(span, :name) == "t6"
    :ets.delete_all_objects(:fita_sh_tracing_waiting)
  end

  test "a trace that goes over the span limit is left out, with a warning", %{fake: fake} do
    Application.put_env(:fita_sh_tracing, :limits, %{spans: 2})
    :persistent_term.erase({Tail, :warned, :spans})
    on_exit(fn -> Application.delete_env(:fita_sh_tracing, :limits) end)
    start(fake, sample_rate: 0.0)

    Tracer.with_span "root", %{} do
      for _ <- 1..4, do: Tracer.with_span("child", %{}, do: :ok)
      assert :ets.info(:fita_sh_tracing_held, :size) == 0
    end

    assert bodies(fake) == ""
    assert [_one] = Enum.filter(warnings(), &(&1 =~ "a trace went over 2 spans"))
  end

  test "the waiting clock decides the old traces and stays up", %{fake: fake} do
    start(fake, sample_rate: 0.0)
    sweeper = Process.whereis(FitaSh.Tracing.Sweeper)
    # the warning goes out once in the life of the VM: the next test expects it again
    on_exit(fn -> :persistent_term.erase({Tail, :warned, :wait}) end)

    Tracer.with_span "slow root", %{} do
      Tracer.with_span("child", %{}, do: :ok)
      [{trace_id, n, at}] = :ets.tab2list(:fita_sh_tracing_traces)
      :ets.insert(:fita_sh_tracing_traces, {trace_id, n, at - 61_000})
      send(sweeper, :whatever)
      send(sweeper, :sweep)
      :sys.get_state(sweeper)
      assert :ets.info(:fita_sh_tracing_held, :size) == 0
      assert Tail.decided(trace_id) == :drop
    end

    assert Process.whereis(FitaSh.Tracing.Sweeper) == sweeper
  end

  test "repeated crashes of the clock don't take the application down" do
    top = Process.whereis(FitaSh.Tracing.Supervisor)

    for _ <- 1..10 do
      pid = Process.whereis(FitaSh.Tracing.Sweeper)
      ref = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, _, _, _}
      # answers once the clock is back
      assert [{_, new, _, _}] = Supervisor.which_children(top)
      assert new != pid and Process.alive?(new)
    end

    assert Process.whereis(FitaSh.Tracing.Supervisor) == top
  end

  test "a malformed rate counts as 1, and a malformed trace_id isn't sampled" do
    assert Sampler.rate("half") == 1.0
    assert Sampler.rate("0.5") == 0.5
    refute Sampler.chosen?(nil, 0.5)
  end
end
