# frozen_string_literal: true

require_relative "test_helper"
require "logger"

class LoggerTest < ClientTest
  def setup
    super
    @out = StringIO.new
    @log = Logger.new(@out, progname: "shop.orders", level: Logger::INFO)
  end

  def test_what_the_app_writes_with_logger_also_goes_and_is_still_written
    c = start(logger: true)
    @log.info("order 88231 confirmed")
    @log.debug("below the logger's level")
    begin
      raise ArgumentError, "went wrong"
    rescue ArgumentError => e
      @log.error(e)
    end
    @log.warn { "from the block, evaluated once" }
    @log.add(Logger::INFO, { "message" => "structured", "order" => 7, "senha" => "x" })
    @log.info(88_231)
    c.init # the warning about the repeated init goes to stderr, not to Logger
    c.flush(2)
    logs = @ingest.items("/v1/logs")
    assert_equal ["order 88231 confirmed", "went wrong", "from the block, evaluated once", "structured", "88231"], logs.map { |l| l["message"] }
    first, second, third, fourth = logs
    assert_equal "shop.orders", first["logger"]
    assert_equal "info", first["level"]
    assert_equal "error", second["level"]
    assert_equal "ArgumentError", second["error"]["name"]
    assert_includes second["error"]["stack"], "logger_test.rb:"
    refute_includes second["error"]["stack"], 'raise ArgumentError, "went wrong"'
    assert_equal "warn", third["level"]
    assert_equal 7, fourth["order"]
    assert_equal "[redacted]", fourth["senha"]
    assert_includes warnings, "Fita.init was called again"
    assert_includes @out.string, "order 88231 confirmed"
    assert_equal 1, @out.string.scan("from the block, evaluated once").size
    refute_includes @out.string, "below the logger's level"
  end

  def test_the_block_runs_once_even_with_the_hook
    start(logger: true)
    calls = 0
    @log.info do
      calls += 1
      "counted"
    end
    assert_equal 1, calls
  end

  def test_a_logger_without_device_and_the_fatal_and_unknown_levels
    c = start(logger: true)
    Logger.new(nil).error("to nowhere")
    @log.fatal("fatal")
    @log.unknown("unknown")
    @log.add(nil, "no level")
    # Logger refuses a level that is not a number, with or without the SDK: the error is the same as always
    assert_raises(ArgumentError) { @log.add(:odd, "odd level") }
    c.flush(2)
    assert_equal [%w[fatal error], %w[unknown error], ["no level", "error"]],
                 @ingest.items("/v1/logs").map { |l| l.values_at("message", "level") }
  end

  def test_the_sdk_minimum_level_also_counts
    c = start(logger: true, log_level: "warn")
    @log.info("below Fita's level")
    @log.warn("passes")
    c.flush(2)
    assert_equal ["passes"], @ingest.items("/v1/logs").map { |l| l["message"] }
    assert_includes @out.string, "below Fita's level"
  end

  def test_close_unties_the_logger
    c = start(logger: true)
    c.close(0.5)
    @log.info("after close")
    sleep 0.1
    assert_empty @ingest.at("/v1/logs")
    assert_includes @out.string, "after close"
  end

  def test_without_the_option_the_logger_is_not_read
    c = start(logger: false)
    @log.info("stays in the app")
    c.flush(0.5)
    assert_empty @ingest.at("/v1/logs")
  end
end
