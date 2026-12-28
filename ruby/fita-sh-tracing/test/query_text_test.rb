# frozen_string_literal: true

require_relative "test_helper"

# The query of a database span without its values (`contract/driver_text.json`): the rule, from the file itself, and the way
# out of the app, whatever instrumentation made the span.
class QueryTextTest < Minitest::Test
  DRIVER = JSON.parse(File.read(File.expand_path("../../../contract/driver_text.json", __dir__)))
  QueryText = Fita::Tracing::QueryText
  Commands = Fita::Tracing::Commands

  def test_the_file_has_real_cases
    assert_operator DRIVER["queries"].size, :>, 20
    assert_operator DRIVER["query_names"].size, :>, 3
    assert_operator DRIVER["query_spans"].size, :>, 5
  end

  def test_the_commands_are_the_ones_of_the_contract
    assert_equal DRIVER["redis_commands"].sort, Commands::REDIS.keys.sort
    assert_equal DRIVER["redis_modules"].sort, Commands::MODULES.sort
    assert_equal DRIVER["mongodb_commands"].sort, Commands::MONGO.keys.sort
    assert_equal DRIVER["mongodb_on_collection"].sort, Commands::ON_COLLECTION.keys.sort
  end

  DRIVER["queries"].each do |c|
    define_method("test_#{c["name"]}") do
      system = c["system"].to_s
      operation = c["operation"]
      assert_equal c["expected"], QueryText.hide(c["input"], system, operation:)
      assert_equal c["expected"], QueryText.hide(c["expected"], system, operation:)
    end
  end

  DRIVER["query_spans"].each do |c|
    define_method("test_the_span_of_#{c["name"]}") do
      [c["span"], c["expected"]].each do |span|
        name, attributes = QueryText.hide_span(span["name"], span["attributes"])
        assert_equal c["expected"], { "name" => name, "attributes" => attributes }
      end
    end
  end

  DRIVER["query_cost"].each do |c|
    define_method("test_cost_#{c["name"]}") do
      given, expected = %w[input expected].map { |k| c[k].map { |text, times| text * times }.join }
      best = Array.new(3) do
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        got = QueryText.hide(given, c["system"].to_s)
        spent = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000
        assert_equal expected, got
        spent
      end.min
      # counting the lines makes each one slower, and the limit is of the code without it
      slower = defined?(Coverage) && Coverage.running? ? 2 : 1
      assert_operator best, :<, DRIVER["cost_max_ms"] * slower
    end
  end

  def test_a_query_longer_than_what_goes_out_stops_being_read
    got = QueryText.hide("select 'ana', #{"é 'ana@example.com', " * 10_000}", "postgresql")
    assert_equal (32 * 1024) + 1, got.length
    refute_includes got, "ana"
  end

  def test_no_span_takes_a_value_out
    ingest = FakeIngest.new.start
    client = Fita::Client.new(stderr: StringIO.new)
    client.init(key: KEY, host: ingest.url, logger: false, flush_on_exit: false, capture_uncaught: false,
                service: "shop", release: "1", redact: { patterns: false })
    tracing = Fita::Tracing.start
    tracer = OpenTelemetry.tracer_provider.tracer("a driver")
    DRIVER["query_names"].each do |c|
      tracer.in_span(c["span"], attributes: { "db.system.name" => c["system"], "db.query.text" => c["query"] }) { nil }
    end
    # a value whose quote closes after the cut of the redaction, and the names of before
    long = "select '#{"x" * 40_000} ana@example.com' from u where id = 7"
    tracer.in_span("SELECT", attributes: { "db.system" => "postgresql", "db.statement" => long }) { nil }
    client.flush(3)
    spans = ingest.spans
    assert_equal [*DRIVER["query_names"].map { |c| c["expected"] }, "SELECT"], spans.map { |s| s["name"] }
    DRIVER["query_names"].zip(spans) do |c, span|
      assert_equal QueryText.hide(c["query"], c["system"]), attrs(span)["db.query.text"]
    end
    assert_equal "select ? from u where id = ?", attrs(spans.last)["db.statement"]
    refute_includes ingest.at("/v1/traces").map(&:body).join, "ana"
  ensure
    tracing&.shutdown
    client&.close(0.5)
    ingest&.close
  end
end
