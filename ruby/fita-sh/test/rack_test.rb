# frozen_string_literal: true

require_relative "test_helper"

class RackTest < ClientTest
  def env = { "REQUEST_METHOD" => "GET", "PATH_INFO" => "/order" }

  def test_the_request_passes_and_the_response_comes_back_as_it_was
    c = start
    app = ->(_env) { [201, { "x-a" => "1" }, ["ok"]] }
    assert_equal [201, { "x-a" => "1" }, ["ok"]], Fita::Rack.new(app, client: c).call(env)
  end

  def test_the_error_that_escapes_goes_once_unhandled_and_goes_on_to_the_server
    c = start
    app = ->(_env) { raise ArgumentError, "escaped the route" }
    error = assert_raises(ArgumentError) { Fita::Rack.new(app, client: c).call(env) }
    assert_equal "escaped the route", error.message
    c.flush(2)
    @ingest.wait_for("/api/1/envelope/")
    last = @ingest.events.first["exception"]["values"].last
    assert_equal ["ArgumentError", "escaped the route"], last.values_at("type", "value")
    assert_equal({ "type" => "rack", "handled" => false }, last["mechanism"])
  end

  def test_the_error_the_app_already_sent_does_not_go_twice
    c = start
    app = lambda do |_env|
      raise IOError, "sent by the app"
    rescue IOError => e
      c.capture_error(e)
      raise
    end
    # two layers, like one `use Fita::Rack` too many
    stack = Fita::Rack.new(Fita::Rack.new(app, client: c), client: c)
    assert_raises(IOError) { stack.call(env) }
    c.flush(2)
    sleep 0.2
    assert_equal 1, @ingest.events.size
    assert_equal({ "type" => "generic", "handled" => true }, @ingest.events.first["exception"]["values"].last["mechanism"])
  end

  def test_exit_and_signals_are_not_errors
    c = start
    assert_raises(SystemExit) { Fita::Rack.new(->(_env) { exit 3 }, client: c).call(env) }
    c.flush(1)
    assert_empty @ingest.at("/api/1/envelope/")
  end

  def test_without_init_it_only_passes
    app = ->(_env) { raise "without init" }
    assert_raises(RuntimeError) { Fita::Rack.new(app, client: Fita::Client.new(stderr: @stderr)).call(env) }
    assert_empty warnings
  end

  class Around
    attr_reader :envs

    def initialize = @envs = []

    def around_request(env)
      @envs << env["PATH_INFO"]
      yield
    end
  end

  class BrokenBefore
    def around_request(_env) = raise("defect before the app")
  end

  def test_with_tracing_the_request_runs_inside_the_request_span
    c = start
    around = Around.new
    Fita::Bridge.tracing = around
    assert_equal 200, Fita::Rack.new(->(_env) { [200, {}, []] }, client: c).call(env)[0]
    assert_equal ["/order"], around.envs
  ensure
    Fita::Bridge.tracing = nil
  end

  def test_a_defect_of_tracing_before_the_app_does_not_reach_the_app_and_the_app_runs_once
    c = start
    calls = 0
    Fita::Bridge.tracing = BrokenBefore.new
    app = lambda do |_env|
      calls += 1
      [200, {}, []]
    end
    assert_equal 200, Fita::Rack.new(app, client: c).call(env)[0]
    assert_equal 1, calls
  ensure
    Fita::Bridge.tracing = nil
  end
end

class EntryPointsTest < Minitest::Test
  LIB = File.expand_path("../lib", __dir__)

  # `require "fita"` in the code; `fita/sh` is what Bundler.require looks for with the fita-sh gem.
  def test_both_requires_load_the_same_fita_and_rails_stays_out
    %w[fita fita/sh].each do |path|
      out = IO.popen([RbConfig.ruby, "--disable-gems", "-I", LIB, "-e",
                      "require #{path.inspect}; print Fita.respond_to?(:info), ' ', defined?(Fita::Rack).inspect, ' ', defined?(Fita::Railtie).inspect, ' ', defined?(Fita::Sh).inspect"],
                     err: File::NULL, &:read)
      assert_equal 'true "constant" nil nil', out, path
    end
  end
end
