# frozen_string_literal: true

require_relative "test_helper"
require "minitest/mock"

# The server span and the response body, the processor before `Fita.init` and at its limits, and what the package does when
# OpenTelemetry or Fita fail: the app does not see it.
class ServerTest < Minitest::Test
  def setup
    @saved = ENV.to_h.select { |k, _| k.start_with?("FITA_") }
    @saved.each_key { |k| ENV.delete(k) }
    @ingest = FakeIngest.new.start
    @stderr = StringIO.new
    @client = Fita::Client.new(stderr: @stderr)
    @tracing = Fita::Tracing.start
  end

  def teardown
    Fita::Tracing.processor.limits = Fita::Tracing::Processor::LIMITS
    @tracing.shutdown
    @client.close(0.5)
    @ingest.close
    @saved.each { |k, v| ENV[k] = v }
  end

  def init(**)
    @client.init(key: KEY, host: @ingest.url, logger: false, flush_on_exit: false, capture_uncaught: false,
                 service: "shop", metrics: "app", **)
  end

  def call(app, env = {})
    Fita::Rack.new(app, client: @client).call({ "REQUEST_METHOD" => "GET", "PATH_INFO" => "/x" }.merge(env))
  end

  def server = @ingest.spans.find { |s| s["kind"] == 2 }

  def tracer = OpenTelemetry.tracer_provider.tracer("app")

  # Rack 3's streaming body: it responds to `call`, and has no `each`.
  class Streamed
    attr_reader :active

    def call(stream)
      @active = OpenTelemetry::Trace.current_span.recording?
      stream << "piece"
    end
  end

  def test_the_streamed_body_runs_inside_the_span_and_only_has_what_the_app_gave
    init
    streamed = Streamed.new
    _, _, body = call(->(_env) { [200, {}, streamed] })
    assert_respond_to body, :call
    refute_respond_to body, :to_path
    assert_raises(NoMethodError) { body.to_path }
    out = []
    body.call(out)
    assert_equal ["piece"], out
    assert streamed.active
    body.close
    assert @client.flush(3)
    assert_equal 1, @ingest.spans.count { |s| s["kind"] == 2 }
  end

  def test_the_body_that_breaks_while_it_is_read_marks_the_span_and_the_error_goes_on
    init
    broken = Object.new
    def broken.each = raise(IOError, "the database went down halfway")
    _, _, body = call(->(_env) { [200, {}, broken] })
    assert_raises(IOError) { body.each { nil } }
    assert @client.flush(3)
    assert_equal({ "code" => 2, "message" => "the database went down halfway" }, server["status"])
  end

  def test_the_address_the_protocol_and_the_agent_of_the_request
    init
    call(->(_env) { [204, {}, []] },
         "HTTP_HOST" => "[::1]:8443", "SERVER_PROTOCOL" => "HTTP/2", "HTTP_USER_AGENT" => "curl/8",
         "SCRIPT_NAME" => "/shop", "rack.url_scheme" => "https")[2].close
    assert @client.flush(3)
    got = attrs(server)
    assert_equal ["::1", 8443, "2", "curl/8", "/shop/x", "https"],
                 got.values_at("server.address", "server.port", "network.protocol.version", "user_agent.original",
                               "url.path", "url.scheme")
  end

  def test_what_is_traced_before_init_waits_for_it_up_to_a_ceiling
    max = Fita::Tracing::Processor::MAX_WAITING
    (max + 5).times { |i| tracer.start_span("before #{i}").finish }
    init
    assert @client.flush(10)
    names = @ingest.spans.map { |s| s["name"] }
    assert_equal max, names.size
    # the oldest ones go first
    refute_includes names, "before 4"
    assert_includes names, "before 5"
  end

  def test_shutdown_of_the_processor_forgets_what_was_waiting
    init(sample_rate: 0)
    root = tracer.start_span("root")
    OpenTelemetry::Trace.with_span(root) { tracer.in_span("piece") { nil } }
    processor = Fita::Tracing.processor
    assert_equal Fita::Tracing::Processor::SUCCESS, processor.shutdown(timeout: 1)
    assert_equal Fita::Tracing::Processor::SUCCESS, processor.force_flush(timeout: 1)
    root.status = OpenTelemetry::Trace::Status.error("crashed")
    root.finish
    assert @client.flush(3)
    assert_equal ["root"], @ingest.spans.map { |s| s["name"] }
  end

  def test_too_many_waiting_traces_and_the_ones_that_never_end_are_left_out_with_one_warning
    init(sample_rate: 0)
    processor = Fita::Tracing.processor
    processor.limits = Fita::Tracing::Processor::LIMITS.dup.tap { |l| l.traces = 2 }
    roots = Array.new(4) { |i| tracer.start_span("root #{i}") }
    roots.each { |root| OpenTelemetry::Trace.with_span(root) { tracer.in_span("piece") { nil } } }
    assert_equal 1, @stderr.string.scan("more than 2 unsampled traces").size

    processor.limits = Fita::Tracing::Processor::LIMITS.dup.tap { |l| l.seconds = 0.0 }
    tracer.in_span("another root") { tracer.in_span("piece") { nil } }
    assert_equal 1, @stderr.string.scan("without its root span ending").size
    # an error that arrives after the decision does not bring the trace back
    roots.each do |root|
      root.status = OpenTelemetry::Trace::Status.error("late")
      root.finish
    end
    assert @client.flush(3)
    assert_empty @ingest.spans
  end

  def test_each_type_of_attribute_goes_in_otlp_and_what_has_no_type_stays_out
    init
    tracer.in_span("types", attributes: { "f" => 1.5, "t" => true, "l" => %w[a b], "i" => 7 }) { nil }
    assert @client.flush(3)
    values = @ingest.spans.first["attributes"].to_h { |a| [a["key"], a["value"]] }
    assert_equal({ "doubleValue" => 1.5 }, values["f"])
    assert_equal({ "boolValue" => true }, values["t"])
    assert_equal({ "arrayValue" => { "values" => [{ "stringValue" => "a" }, { "stringValue" => "b" }] } }, values["l"])
    assert_equal({ "intValue" => "7" }, values["i"])
    assert_nil Fita::Tracing::Otlp.value(Object.new)
    assert_nil Fita::Tracing::Otlp.value(Float::NAN)
  end

  # An OpenTelemetry that raises on everything.
  class BrokenTracer
    def start_span(*, **) = raise("defect in OpenTelemetry")
  end

  def test_a_broken_opentelemetry_does_not_reach_the_request_nor_the_job
    init
    Fita::Tracing.stub(:tracer, BrokenTracer.new) do
      assert_equal [200, {}, ["ok"]], call(->(_env) { [200, {}, ["ok"]] })
      assert_equal 3, Fita::Jobs.run(@client, name: "AddJob") { 3 }
    end
    refute_includes @stderr.string, "internal error"
  end

  def test_the_gem_name_is_what_the_bundler_requires
    code = 'require "fita/sh/tracing"; print Fita::Tracing.respond_to?(:start)'
    out = IO.popen([RbConfig.ruby, "-I", File.expand_path("../lib", __dir__), "-e", code], &:read)
    assert_equal "true", out
  end
end
