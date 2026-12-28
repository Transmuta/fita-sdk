# frozen_string_literal: true

require_relative "test_helper"

# What the traces leave out, where the `traceparent` goes, the address of the outgoing calls, `Fita.span` and the job that
# continues the trace of whoever queued it.
class OutgoingTest < Minitest::Test
  def setup
    @saved = ENV.to_h.select { |k, _| k.start_with?("FITA_") }
    @saved.each_key { |k| ENV.delete(k) }
    @ingest = FakeIngest.new.start
  end

  def teardown
    @tracing&.shutdown
    @client&.close(0.5)
    @ingest.close
    @saved.each { |k, v| ENV[k] = v }
  end

  def start(**)
    @client = Fita::Client.new(stderr: StringIO.new)
    @client.init(key: KEY, host: @ingest.url, logger: false, flush_on_exit: false, capture_uncaught: false,
                 service: "shop", release: "1", **)
    @tracing = Fita::Tracing.start
    @client
  end

  def tracer = OpenTelemetry.tracer_provider.tracer("app")

  def spans
    @client.flush(3)
    @ingest.spans
  end

  def serve(path, headers = {}, method: "GET", &block)
    env = { "REQUEST_METHOD" => method, "PATH_INFO" => path, "SCRIPT_NAME" => "", "QUERY_STRING" => "",
            "SERVER_NAME" => "127.0.0.1", "SERVER_PORT" => "80", "SERVER_PROTOCOL" => "HTTP/1.1",
            "rack.url_scheme" => "http" }.merge(headers)
    app = lambda do |_env|
      block&.call
      [200, {}, ["ok"]]
    end
    Fita::Rack.new(app, client: @client).call(env).last.close
  end

  # The `traceparent` an instrumentation would put on a call with these attributes.
  def injected(attributes, kind: :client)
    carrier = {}
    tracer.in_span("call", kind: kind, attributes: attributes) { OpenTelemetry.propagation.inject(carrier) }
    carrier["traceparent"]
  end

  # ----- targets -----

  def test_the_traceparent_goes_only_to_the_targets
    start(trace_propagation_targets: ["api.example.com"])
    assert injected({ "url.full" => "https://api.example.com/orders", "http.request.method" => "GET" })
    assert_nil injected({ "url.full" => "https://other.example.com/", "http.request.method" => "GET" })
    # `Net::HTTP`'s instrumentation gives the address in parts, with the old and the new names
    assert injected({ "http.method" => "GET", "http.scheme" => "https", "http.target" => "/x", "net.peer.name" => "api.example.com",
                      "net.peer.port" => 443 })
    assert_nil injected({ "http.request.method" => "GET", "url.scheme" => "https", "server.address" => "other.example.com" })
    # it knows it is a call, and not where to
    assert_nil injected({ "http.request.method" => "GET" })
  end

  def test_by_default_the_traceparent_goes_to_no_address_and_the_call_is_still_a_span
    start
    assert_nil injected({ "url.full" => "https://api.example.com/", "http.request.method" => "GET" })
    assert_equal ["call"], spans.map { |s| s["name"] }
  end

  def test_what_is_not_an_http_call_keeps_the_traceparent
    start
    assert injected({ "messaging.system" => "sidekiq" }, kind: :producer)
    assert injected({ "db.system.name" => "postgresql" })
    assert injected({}, kind: :internal)
  end

  # ----- routine -----

  def test_the_routine_is_no_trace_and_neither_is_what_it_starts_even_with_an_error
    start(ignore_paths: ["/internal"])
    parent = { "HTTP_TRACEPARENT" => "00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01" }
    ["/healthz", "/metrics", "/internal/jobs", "/assets/app.js"].each do |path|
      serve(path, parent) do
        tracer.in_span("ping") do |span|
          span.status = OpenTelemetry::Trace::Status.error("down")
          tracer.in_span("inner") { nil }
        end
      end
    end
    # the same trace id from outside, on a request that counts
    serve("/orders", parent) { tracer.in_span("load") { nil } }
    serve("/assets/app.js", {}, method: "POST")
    assert_equal %w[GET POST load], spans.map { |s| s["name"].split.first }.sort
  end

  def test_trace_routine_brings_them_back
    start(trace_routine: true, ignore_static_assets: false)
    %w[/healthz /assets/app.js].each { |path| serve(path) }
    assert_equal 2, spans.size
  end

  # ----- the address -----

  def test_the_address_of_an_outgoing_call_leaves_without_the_secret_in_its_path
    start
    path = "/services/T0000/B0000/XXXXslackWEBHOOKsecret"
    tracer.in_span("new", kind: :client, attributes: { "url.full" => "https://hooks.slack.com#{path}?token=abc&page=2",
                                                       "server.address" => "hooks.slack.com" }) { nil }
    tracer.in_span("old", kind: :client, attributes: { "http.scheme" => "https", "net.peer.name" => "hooks.slack.com",
                                                       "http.target" => "#{path}?page=2" }) { nil }
    tracer.in_span("in", kind: :server, attributes: { "url.path" => "/orders/7" }) { nil }
    found = spans.to_h { |s| [s["name"], attrs(s)] }
    refute_includes JSON.generate(found), "XXXXXXXX"
    refute_includes JSON.generate(found), "abc"
    assert found["new"]["url.full"].start_with?("https://hooks.slack.com/"), found["new"]["url.full"]
    assert_includes found["new"]["url.full"], "page=2"
    assert_includes found["old"]["http.target"], "page=2"
    assert_equal "/orders/7", found["in"]["url.path"]
  end

  def test_full_paths_keeps_the_path
    start(breadcrumbs: { full_paths: true })
    url = "https://hooks.slack.com/services/T0000/B0000/XXXXslackWEBHOOKsecret"
    tracer.in_span("call", kind: :client, attributes: { "url.full" => url }) { nil }
    assert_equal url, attrs(spans.first)["url.full"]
  end

  # ----- Fita.span -----

  def test_span_is_a_child_with_its_attributes_and_the_app_s_result
    c = start
    result = nil
    serve("/orders") { result = c.span("check stock", item: "a", count: 2, ok: true, kind: :fast, list: [1]) { :in_stock } }
    assert_equal :in_stock, result
    inner, server = spans.sort_by { |s| s["kind"] }
    assert_equal server["spanId"], inner["parentSpanId"]
    assert_equal({ "item" => "a", "count" => 2, "ok" => true, "kind" => "fast" }, attrs(inner))
  end

  def test_the_error_of_the_block_marks_the_span_and_goes_on
    c = start
    assert_raises(IOError) { c.span("charge") { raise IOError, "gateway down" } }
    assert_raises(SystemExit) { c.span("leave") { exit(0) } }
    charge, leave = spans.sort_by { |s| s["name"] }
    assert_equal [2, "gateway down"], charge["status"].values_at("code", "message")
    refute_equal 2, leave["status"].to_h["code"]
  end

  def test_the_span_lasts_until_the_thread_the_block_gives_back_ends
    c = start
    thread = c.span("export") { Thread.new { sleep(0.1) && raise("inside") }.tap { |t| t.report_on_exception = false } }
    assert_empty spans
    assert_raises(RuntimeError) { thread.value }
    found = nil
    50.times { break unless (found = spans).empty? && sleep(0.02) }
    assert_equal 2, found.first["status"]["code"]
    took = (found.first["endTimeUnixNano"].to_i - found.first["startTimeUnixNano"].to_i) / 1e9
    assert_operator took, :>=, 0.1
  end

  # ----- somebody else's spans -----

  def test_the_route_sinatra_left_names_the_span
    start
    serve("/orders/7", { "sinatra.route" => "GET /orders/:id" })
    server, = spans
    assert_equal ["GET /orders/:id", "/orders/:id"], [server["name"], attrs(server)["http.route"]]
  end

  def test_the_row_in_a_postgres_error_recorded_by_an_instrumentation_does_not_go
    start
    message = "PG::UniqueViolation: ERROR:  duplicate key\nDETAIL:  Key (email)=(ana@example.com) already exists.\n"
    assert_raises(RuntimeError) { tracer.in_span("INSERT", kind: :client) { raise message } }
    event = spans.first["events"].first
    assert_equal "PG::UniqueViolation: ERROR:  duplicate key", attrs(event)["exception.message"]
    refute_includes @ingest.at("/v1/traces").map(&:body).join, "ana@example.com"
  end

  def test_what_a_driver_writes_leaves_neither_in_the_name_the_attributes_nor_the_status
    start(redact: { patterns: false, allow: ["password"] })
    address = "postgres://shop:password@db.example/shop"
    row = "#{address} said Duplicate entry 'ana@example.com' for key 'users.email'"
    assert_raises(RuntimeError) { @client.span(address, { "note" => row }) { raise row } }
    span, = spans
    clean = "postgres://shop:[redacted]@db.example/shop"
    assert_equal clean, span["name"]
    assert_equal "#{clean} said Duplicate entry '[redacted]' for key 'users.email'", attrs(span)["note"]
    assert_includes span["status"]["message"], "[redacted]"
    sent = @ingest.at("/v1/traces").map(&:body).join
    refute_includes sent, "ana@example.com"
    refute_includes sent, "shop:password"
  end

  def test_start_after_the_app_added_the_processor_does_not_send_each_span_twice
    start
    @tracing.shutdown
    @tracing = Fita::Tracing.start
    provider = OpenTelemetry::SDK::Trace::TracerProvider.new
    provider.add_span_processor(Fita::Tracing.processor)
    before = OpenTelemetry.tracer_provider
    OpenTelemetry.tracer_provider = provider
    @tracing.shutdown
    @tracing = Fita::Tracing.start
    tracer.in_span("once") { nil }
    assert_equal ["once"], spans.map { |s| s["name"] }
  ensure
    OpenTelemetry.tracer_provider = before if before
  end

  # ----- jobs -----

  def test_a_job_continues_the_trace_of_whoever_queued_it
    c = start
    data = {}
    serve("/orders") { Fita::Jobs.with_trace(data) }
    assert data.key?("fita_trace")
    Thread.new { Fita::Jobs.run(c, name: "ChargeJob", carrier: data["fita_trace"]) { c.info("charging") } }.join
    Fita::Jobs.run(c, name: "AloneJob") { nil }
    all = spans
    server = all.find { |s| s["kind"] == 2 }
    job, alone = %w[ChargeJob AloneJob].map { |name| all.find { |s| s["name"] == name } }
    assert_equal server.values_at("traceId", "spanId"), job.values_at("traceId", "parentSpanId")
    refute_equal server["traceId"], alone["traceId"]
    assert_equal job["traceId"], @ingest.items("/v1/logs").first["trace_id"]
  end

  def test_a_sidekiq_job_carries_the_trace_and_the_wrapped_one_leaves_it_to_activejob
    start
    native = { "class" => "ChargeWorker" }
    wrapped = { "class" => "JobWrapper", "wrapped" => "ChargeJob" }
    results = tracer.in_span("request") do
      [native, wrapped].map { |job| Fita::Jobs::SidekiqTrace.new.call("ChargeWorker", job, "default", nil) { :pushed } }
    end
    assert_equal %i[pushed pushed], results
    assert_match(/\A00-\h{32}-\h{16}-\h\h\z/, native.dig("fita_trace", "traceparent"))
    refute wrapped.key?("fita_trace")
  end

  def test_outside_a_trace_the_job_carries_nothing
    start
    assert_empty Fita::Jobs.with_trace({})
  end

  def test_a_carrier_that_is_not_one_starts_a_trace_of_its_own
    c = start
    ["text", { "traceparent" => "zz" }, { "traceparent" => 7 }].each do |carrier|
      assert_equal(1, Fita::Jobs.run(c, name: "J", carrier: carrier) { 1 })
    end
    assert_equal 3, spans.map { |s| s["traceId"] }.uniq.size
  end

  def test_the_package_loaded_twice_keeps_its_processor
    processor = Fita::Tracing.processor
    load File.expand_path("../lib/fita/tracing.rb", __dir__)
    assert_same processor, Fita::Tracing.processor
  end
end
