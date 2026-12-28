# frozen_string_literal: true

require_relative "test_helper"

# Fita's sampling: with `sample_rate: 0`, a request with an error arrives whole and one without an error does not arrive;
# jobs become traces; and the instrumentations the app has are turned on by themselves in `start`.
class SamplingTest < Minitest::Test
  def setup
    @saved = ENV.to_h.select { |k, _| k.start_with?("FITA_") }
    @saved.each_key { |k| ENV.delete(k) }
    @ingest = FakeIngest.new.start
    @stderr = StringIO.new
    @client = Fita::Client.new(stderr: @stderr)
    @client.init(key: KEY, host: @ingest.url, logger: false, flush_on_exit: false, capture_uncaught: false,
                 service: "shop", sample_rate: 0)
    @tracing = Fita::Tracing.start(sample_rate: 1)
  end

  def teardown
    Fita::Tracing.processor.limits = Fita::Tracing::Processor::LIMITS
    @tracing.shutdown
    @client.close(0.5)
    @ingest.close
    ENV.delete("FITA_SAMPLE_RATE")
    @saved.each { |k, v| ENV[k] = v }
  end

  def spans = @ingest.spans

  def env_for(path)
    { "REQUEST_METHOD" => "GET", "PATH_INFO" => path, "QUERY_STRING" => "", "SCRIPT_NAME" => "",
      "SERVER_NAME" => "127.0.0.1", "SERVER_PORT" => "8080", "rack.url_scheme" => "http" }
  end

  def serve(app, path)
    status, _headers, body = Fita::Rack.new(app, client: @client).call(env_for(path))
    body.each { |_| nil }
    status
  ensure
    body&.close
  end

  def tracer
    OpenTelemetry.tracer_provider.tracer("app")
  end

  # Smaller limits for the test, on top of the usual ones.
  def limit(**smaller)
    Fita::Tracing.processor.limits = Fita::Tracing::Processor::LIMITS.dup.tap do |l|
      smaller.each { |k, v| l[k] = v }
    end
  end

  def parent(trace_id, remote:)
    context = OpenTelemetry::Trace::SpanContext.new(
      trace_id: trace_id, span_id: ["00f067aa0ba902b7"].pack("H*"),
      trace_flags: OpenTelemetry::Trace::TraceFlags::SAMPLED, remote: remote
    )
    OpenTelemetry::Trace.context_with_span(OpenTelemetry::Trace.non_recording_span(context))
  end

  def decision(sampler, trace_id, parent_context)
    result = sampler.should_sample?(trace_id: trace_id, parent_context: parent_context, links: [], name: "x",
                                    kind: :server, attributes: {})
    { true => :record_and_sample, false => (result.recording? ? :record_only : :drop) }[result.sampled?]
  end

  def test_with_sample_rate_zero_the_error_request_arrives_whole_and_the_ok_one_does_not
    ok = lambda do |_env|
      tracer.in_span("query") { nil }
      [200, {}, ["ok"]]
    end
    broken = lambda do |_env|
      tracer.in_span("query") { nil }
      tracer.in_span("charge") { @client.info("charging") }
      [500, {}, ["down"]]
    end
    inner_error = lambda do |_env|
      begin
        tracer.in_span("gateway") { raise IOError, "down" }
      rescue IOError
        nil
      end
      [200, {}, ["handled"]]
    end
    assert_equal 200, serve(ok, "/ok")
    assert_equal 500, serve(broken, "/crashed")
    assert_equal 200, serve(inner_error, "/handled")
    assert @client.flush(3)

    by_trace = spans.group_by { |s| s["traceId"] }
    names = by_trace.values.map { |list| list.map { |s| s["name"] }.sort }
    assert_equal [%w[GET charge query], %w[GET gateway]], names.sort
    # nothing from the request that worked
    refute(spans.any? { |s| attrs(s)["url.path"] == "/ok" })
    # the log of the request with an error points to the trace that arrived
    log, = @ingest.items("/v1/logs")
    assert(by_trace.key?(log["trace_id"]))
  end

  def test_a_span_that_ends_after_its_root_follows_the_decision_of_the_trace
    late = nil
    tracer.in_span("root") do |root|
      late = tracer.start_span("after")
      root.status = OpenTelemetry::Trace::Status.error("crashed")
    end
    late.finish
    tracer.in_span("root without error") { tracer.start_span("after without error").tap { |s| @later = s } }
    @later.finish
    assert @client.flush(3)
    assert_equal %w[after root], spans.map { |s| s["name"] }.sort
  end

  def test_a_trace_over_the_span_ceiling_keeps_the_draw_and_warns_once
    limit(spans_per_trace: 3)
    2.times do
      tracer.in_span("big") do |root|
        5.times { tracer.in_span("piece") { nil } }
        root.status = OpenTelemetry::Trace::Status.error("crashed")
      end
    end
    assert @client.flush(3)
    assert_empty spans
    assert_equal 1, @stderr.string.scan("went over 3 spans").size
  end

  def test_the_ceilings_are_the_same_in_every_language
    limits = Fita::Tracing::Processor::LIMITS
    assert_equal [1000, 1000, 50_000, 60.0], [limits.spans_per_trace, limits.traces, limits.held_spans, limits.seconds]
    assert_equal 10_000, Fita::Tracing::Processor::DECIDED
  end

  def test_a_trace_that_already_had_an_error_goes_even_over_a_ceiling
    limit(spans_per_trace: 3)
    tracer.in_span("big") do
      tracer.in_span("crashed") { |s| s.status = OpenTelemetry::Trace::Status.error("down") }
      5.times { tracer.in_span("piece") { nil } }
    end
    assert @client.flush(3)
    assert_equal 7, spans.size
  end

  def test_the_ceiling_of_spans_held_in_all_traces_leaves_the_oldest_out_and_warns_once
    limit(held_spans: 4)
    roots = Array.new(3) { |i| tracer.start_span("root #{i}") }
    roots.each do |root|
      OpenTelemetry::Trace.with_span(root) { 2.times { tracer.in_span("piece") { nil } } }
    end
    # the first span of the third one went over the limit: the first root, the oldest, was left out
    roots.each { |root| root.status = OpenTelemetry::Trace::Status.error("crashed") }
    roots.each(&:finish)
    assert @client.flush(3)
    assert_equal [*["piece"] * 4, "root 1", "root 2"], spans.map { |s| s["name"] }.sort
    assert_equal 1, @stderr.string.scan("more than 4 spans held").size
  end

  def test_each_kind_of_error_brings_the_whole_trace
    errors = {
      "status" => ->(s) { s.status = OpenTelemetry::Trace::Status.error("down") },
      "error.type" => ->(s) { s.set_attribute("error.type", "Timeout") },
      "exception" => ->(s) { s.record_exception(IOError.new("down")) },
      "5xx from the server" => ->(s) { s.set_attribute("http.response.status_code", 503) },
      "old 5xx from the server" => ->(s) { s.set_attribute("http.status_code", 500) }
    }
    errors.each do |name, mark|
      tracer.in_span("root #{name}") do
        tracer.in_span("query") { nil }
        tracer.in_span(name, kind: name.include?("server") ? :server : :internal) { |s| mark.call(s) }
      end
    end
    # the 5xx the client received is not an error of this process
    tracer.in_span("client root") do
      tracer.in_span("call", kind: :client) { |s| s.set_attribute("http.response.status_code", 503) }
    end
    assert @client.flush(3)
    names = spans.map { |s| s["name"] }
    errors.each_key do |name|
      assert_includes names, "root #{name}"
      assert_includes names, name
    end
    assert_equal errors.size, names.count("query")
    refute_includes names, "client root"
    refute_includes names, "call"
  end

  def test_the_draw_follows_the_contract
    cases = JSON.parse(File.read(File.join(CONTRACT, "traces.json")))["cases"]
    refute_empty cases
    cases.each do |c|
      assert_equal c["expected"], Fita::Tracing::Sampler.sampled?(c["trace_id"], c["rate"]),
                   "#{c["trace_id"]} at #{c["rate"]}: #{c["note"]}"
    end
  end

  def test_the_mark_from_outside_does_not_decide_and_the_local_parent_does
    sampler = Fita::Tracing::Sampler.new(nil) # the fraction 0 from init
    trace_id = ["4bf92f3577b34da6a3ce929d0e0e4736"].pack("H*")
    remote = parent(trace_id, remote: true)
    assert_equal :record_only, decision(sampler, trace_id, remote)
    assert_equal :record_and_sample, decision(sampler, trace_id, parent(trace_id, remote: false))
    assert_equal :record_only, decision(sampler, trace_id, OpenTelemetry::Context.empty)
  end

  def test_the_rate_comes_from_the_environment_then_init_then_start_then_one
    assert_in_delta 0.0, Fita::Tracing::Sampler.new(1).rate # init (0) wins over start (1)
    ENV["FITA_SAMPLE_RATE"] = "0.5"
    assert_in_delta 0.5, Fita::Tracing::Sampler.new(1).rate
    ENV.delete("FITA_SAMPLE_RATE")
    @client.close(0)
    @client = Fita::Client.new(stderr: @stderr)
    @client.init(key: KEY, host: @ingest.url, logger: false, flush_on_exit: false, capture_uncaught: false)
    assert_in_delta 0.3, Fita::Tracing::Sampler.new(0.3).rate
    assert_in_delta 1.0, Fita::Tracing::Sampler.new(nil).rate
    assert_in_delta 1.0, Fita::Tracing::Sampler.new("x").rate
  end

  def test_the_job_becomes_a_consumer_trace_with_its_error
    error = assert_raises(KeyError) do
      Fita::Jobs.run(@client, name: "ChargeJob", id: "j-1", queue: "payments", mechanism: "active_job") do
        @client.info("in the job")
        raise KeyError, "missing key"
      end
    end
    assert_equal "missing key", error.message
    assert @client.flush(3)
    job, = spans
    assert_equal "ChargeJob", job["name"]
    assert_equal 5, job["kind"]
    a = attrs(job)
    assert_equal "active_job", a["messaging.system"]
    assert_equal "payments", a["messaging.destination.name"]
    assert_equal "j-1", a["messaging.message.id"]
    assert_equal 2, job["status"]["code"]
    assert_equal 1, job["events"].count { |e| e["name"] == "exception" }
    @ingest.wait_for("/api/1/envelope/")
    assert_equal job["traceId"], @ingest.events.first["contexts"]["trace"]["trace_id"]
    assert_equal job["traceId"], @ingest.items("/v1/logs").first["trace_id"]
  end

  def test_the_sql_text_goes_without_the_values_and_cut
    sql = "SELECT \"users\".* FROM \"users\" WHERE \"users\".\"email\" = 'ana@example.com' AND id = 42 AND t1.x = $1 LIMIT 1"
    assert_equal "SELECT \"users\".* FROM \"users\" WHERE \"users\".\"email\" = ? AND id = ? AND t1.x = $1 LIMIT ?",
                 Fita::Tracing::Notifications.query(sql, "postgresql")
    # a value whose quote closes after the cut
    long = "SELECT '#{"x" * 5000} ana@example.com', 7, #{"a, " * 1000}"
    assert_equal "#{"SELECT ?, ?, #{"a, " * 1000}"[0, 2000]}…", Fita::Tracing::Notifications.query(long, nil)
    assert_equal "INSERT", Fita::Tracing::Notifications.operation("  insert into x values (1)")
  end
end

# An instrumentation registered like OpenTelemetry's (the registry only asks for `instance`, with `name`, `present?`,
# `install` and `installed?`).
class FakeInstrumentation
  attr_reader :name, :config

  def initialize(name, present: true)
    @name = name
    @present = present
    @installed = false
  end

  def instance = self
  def present? = @present
  def installed? = @installed

  def install(config = {})
    return false if config&.[](:enabled) == false

    @config = config
    @installed = true
  end
end

class AutoInstrumentTest < Minitest::Test
  def test_start_installs_what_the_app_has_except_the_rack_ones
    registry = OpenTelemetry::Instrumentation.registry
    redis = FakeInstrumentation.new("OpenTelemetry::Instrumentation::Redis")
    rack = FakeInstrumentation.new("OpenTelemetry::Instrumentation::Rack")
    absent = FakeInstrumentation.new("OpenTelemetry::Instrumentation::Faraday", present: false)
    [redis, rack, absent].each { |i| registry.register(i) }
    Fita::Tracing.auto_instrument
    assert redis.installed?
    refute rack.installed?
    refute absent.installed?
    assert Fita::Tracing.instrumented?("OpenTelemetry::Instrumentation::Redis")
    refute Fita::Tracing.instrumented?("OpenTelemetry::Instrumentation::Rack")
  end
end
