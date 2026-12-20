# frozen_string_literal: true

require_relative "test_helper"
require "net/http"
require "open3"

# A Net::HTTP instrumentation like OpenTelemetry's (opentelemetry-instrumentation-net_http): each call becomes a client
# span, except inside `untraced`. With it, an SDK that did not protect itself would trace its own requests.
module FakeNetHttpInstrumentation
  def request(req, body = nil, &)
    return super if OpenTelemetry::Common::Utilities.untraced? || !started?

    OpenTelemetry.tracer_provider.tracer("net_http").in_span(
      "HTTP #{req.method}", kind: :client, attributes: { "server.port" => port }
    ) { super }
  end
end
Net::HTTP.prepend(FakeNetHttpInstrumentation)

class TracingTest < Minitest::Test
  def setup
    @saved = ENV.to_h.select { |k, _| k.start_with?("FITA_") }
    @saved.each_key { |k| ENV.delete(k) }
    @ingest = FakeIngest.new.start
    @ingest.rules = [toggle("new-checkout", [EVERYONE])]
    @stderr = StringIO.new
    @client = Fita::Client.new(stderr: @stderr)
    @client.init(key: KEY, host: @ingest.url, logger: false, flush_on_exit: false, capture_uncaught: false,
                 service: "shop")
    @tracing = Fita::Tracing.start
    assert @client.ready(3)
  end

  def teardown
    @tracing.shutdown
    @client.close(0.5)
    @ingest.close
    @saved.each { |k, v| ENV[k] = v }
  end

  def spans = @ingest.spans

  def env_for(path, query = "", headers = {})
    { "REQUEST_METHOD" => "GET", "PATH_INFO" => path, "QUERY_STRING" => query, "SCRIPT_NAME" => "",
      "SERVER_NAME" => "127.0.0.1", "SERVER_PORT" => "8080", "HTTP_HOST" => "127.0.0.1:8080",
      "REMOTE_ADDR" => "127.0.0.1", "SERVER_PROTOCOL" => "HTTP/1.1", "rack.url_scheme" => "http" }.merge(headers)
  end

  # Serves like a Rack server: calls, reads the body and closes it.
  def serve(app, env)
    status, headers, body = Fita::Rack.new(app, client: @client).call(env)
    chunks = []
    body.each { |c| chunks << c }
    [status, headers, chunks.join]
  ensure
    body&.close
  end

  def test_the_names_of_spans_and_events_and_the_status_follow_the_contract
    cases = JSON.parse(File.read(File.join(CONTRACT, "traces.json")))["names"]
    assert_operator cases.size, :>, 3
    tracer = OpenTelemetry.tracer_provider.tracer("names")
    cases.each do |c|
      span = tracer.start_span(c["input"])
      span.add_event(c["input"])
      span.status = OpenTelemetry::Trace::Status.error(c["input"])
      span.finish
    end
    assert @client.flush(5)
    got = spans.map { |s| [s["name"], s["events"][0]["name"], s["status"]["message"]] }
    assert_equal cases.map { |c| [c["expected"]] * 3 }.sort, got.sort
  end

  def test_the_request_becomes_a_trace_with_flag_person_log_and_error_and_the_sdk_does_not_trace_itself
    c = @client
    app = lambda do |_env|
      c.with_user("u_4932") do
        c.flag("new-checkout", false)
        c.info("charging order", order: 1)
        begin
          raise IOError, "gateway down"
        rescue IOError => e
          c.capture_error(e)
        end
      end
      [502, { "content-type" => "text/plain" }, ["down"]]
    end
    # the caller is in this process: the client span is the root, and the traceparent connects the server to it
    tracer = OpenTelemetry.tracer_provider.tracer("test")
    status = tracer.in_span("GET", kind: :client, attributes: { "url.full" => "http://127.0.0.1:8080/v1/checkout?token=must-not-leak&id=7" }) do
      carrier = {}
      OpenTelemetry.propagation.inject(carrier)
      serve(app, env_for("/v1/checkout", "token=must-not-leak&id=7", "HTTP_TRACEPARENT" => carrier["traceparent"]))[0]
    end
    assert_equal 502, status
    assert c.flush(3)

    all = spans
    server = all.find { |s| s["kind"] == 2 }
    client = all.find { |s| s["kind"] == 3 && s["name"] == "GET" }
    assert_equal client["traceId"], server["traceId"]
    assert_equal client["spanId"], server["parentSpanId"]
    sa = attrs(server)
    ca = attrs(client)
    assert_equal "u_4932", sa["enduser.id"]
    assert_equal "on", sa["flag.new-checkout"]
    assert_equal "GET", sa["http.request.method"]
    assert_equal "/v1/checkout", sa["url.path"]
    assert_equal "token=[redacted]&id=7", sa["url.query"]
    assert_equal 502, sa["http.response.status_code"]
    assert_equal "127.0.0.1", sa["server.address"]
    assert_equal 8080, sa["server.port"]
    # the trace's root span (the client's, here) also carries the user and the variant
    assert_equal "u_4932", ca["enduser.id"]
    assert_equal "on", ca["flag.new-checkout"]
    assert_equal "http://127.0.0.1:8080/v1/checkout?token=[redacted]&id=7", ca["url.full"]
    assert_equal({ "code" => 2, "message" => "gateway down" }, server["status"])
    exception, = server["events"].select { |e| e["name"] == "exception" }
    ea = attrs(exception)
    assert_equal "IOError", ea["exception.type"]
    refute_includes ea["exception.stacktrace"], 'raise IOError, "gateway down"'
    refute_includes JSON.generate(all), "must-not-leak"

    log, = @ingest.items("/v1/logs")
    assert_equal server["traceId"], log["trace_id"]
    assert_equal server["spanId"], log["span_id"]
    @ingest.wait_for("/api/1/envelope/")
    assert_equal server["traceId"], @ingest.events.first["contexts"]["trace"]["trace_id"]

    # the SDK does not trace itself: no span for the requests to the ingest
    ingest_port = @ingest.url.split(":").last.to_i
    assert(all.none? { |s| attrs(s)["server.port"] == ingest_port })

    resource = @ingest.at("/v1/traces").first.json["resourceSpans"].first["resource"]
    ra = attrs(resource)
    assert_equal "shop", ra["service.name"]
    assert_equal "ruby", ra["telemetry.sdk.language"]
  end

  # The race CI found on Ruby 3.2: the app turns traces on right after init, and the first fetch of the rules, which had
  # already checked whether it needed to leave tracing (it did not yet), becomes a span in the Net::HTTP instrumentation. A
  # span created in one of the SDK's threads does not go out.
  def test_a_span_born_in_an_sdk_thread_never_leaves_even_outside_untraced
    Thread.new do
      Fita::Transport.mark_sdk_thread
      OpenTelemetry.tracer_provider.tracer("net_http").in_span("HTTP GET", kind: :client) { nil }
    end.join
    OpenTelemetry.tracer_provider.tracer("app").in_span("from the app") { nil }
    assert @client.flush(3)
    assert_equal ["from the app"], spans.map { |s| s["name"] }
  end

  def test_an_exception_that_escapes_the_app_marks_the_span_and_goes_on_to_the_app
    app = ->(_env) { raise "escaped" }
    assert_raises(RuntimeError) { Fita::Rack.new(app, client: @client).call(env_for("/")) }
    @client.flush(3)
    server = spans.find { |s| s["kind"] == 2 }
    assert_equal 2, server["status"]["code"]
    exceptions = server["events"].select { |e| e["name"] == "exception" }
    assert_equal ["RuntimeError"], exceptions.map { |e| attrs(e)["exception.type"] }
    # Fita::Rack sent the error from inside the span: it carries the request's trace
    @ingest.wait_for("/api/1/envelope/")
    event = @ingest.events.first
    assert_equal({ "type" => "rack", "handled" => false }, event["exception"]["values"].last["mechanism"])
    assert_equal server["traceId"], event["contexts"]["trace"]["trace_id"]
  end

  def test_the_body_keeps_the_span_open_until_close
    body = Object.new
    def body.each = yield("a")
    def body.close = (@closed = true)
    def body.closed? = @closed
    status, headers, wrapped = Fita::Rack.new(->(_env) { [200, {}, body] }, client: @client).call(env_for("/x"))
    assert_equal 200, status
    assert_empty(headers)
    refute wrapped.respond_to?(:to_ary)
    @client.flush(1)
    assert_empty(spans.select { |s| s["kind"] == 2 })
    wrapped.close
    assert body.closed?
    @client.flush(3)
    assert_equal 1, spans.count { |s| s["kind"] == 2 }
  end

  def test_the_source_line_that_error_highlight_adds_does_not_leave
    error = begin
      nil.charge_order
    rescue NoMethodError => e
      e
    end
    OpenTelemetry.tracer_provider.tracer("other").in_span("with error") do |span|
      span.record_exception(error)
    end
    @client.flush(3)
    event = spans.find { |s| s["name"] == "with error" }["events"].first
    stack = attrs(event)["exception.stacktrace"]
    assert_includes stack, "charge_order"
    assert_includes stack, "tracing_test.rb:"
    refute_includes stack, "nil.charge_order"
    refute_includes stack, "^^^"
  end

  def test_shutdown_lets_the_requests_pass_straight
    @tracing.shutdown
    calls = []
    app = lambda do |env|
      calls << env["PATH_INFO"]
      [200, {}, ["ok"]]
    end
    status, _, body = Fita::Rack.new(app, client: @client).call(env_for("/x"))
    assert_equal 200, status
    assert_equal ["ok"], body
    assert_equal ["/x"], calls
    @tracing = Fita::Tracing.start
  end

  def test_a_defect_in_the_conversion_never_reaches_the_app
    broken = Object.new
    def broken.resource = raise("defect")
    Fita::Bridge.sink = broken
    OpenTelemetry.tracer_provider.tracer("x").in_span("carries on") { 1 }
    assert true
  ensure
    Fita::Bridge.sink = nil
  end
end

class ConfigureTest < Minitest::Test
  def test_the_app_with_its_own_opentelemetry_adds_fita_s_processor
    ingest = FakeIngest.new.start
    env = ENV.to_h.reject { |k, _| k.start_with?("FITA_", "OTEL_") }
    env.merge!("FITA_KEY" => KEY, "FITA_HOST" => ingest.url, "FITA_SERVICE" => "app")
    out, err, status = Open3.capture3(env, RbConfig.ruby, "-I", File.expand_path("../lib", __dir__),
                                      File.expand_path("fixtures/configure.rb", __dir__), unsetenv_others: true)
    assert_equal 0, status.exitstatus, err
    assert_includes out, "close true"
    refute_match(/otlp|exporter/i, err)
    names = ingest.spans
    assert_equal ["after init", "before init"], names.map { |s| s["name"] }.sort
    inside = names.find { |s| s["name"] == "after init" }
    log, = ingest.items("/v1/logs")
    assert_equal inside["traceId"], log["trace_id"]
    assert_equal "u_1", log["user_id"]
  ensure
    ingest&.close
  end
end
