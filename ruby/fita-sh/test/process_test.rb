# frozen_string_literal: true

require_relative "test_helper"
require "open3"

# The process: the unhandled error, the end, SIGTERM and fork, in real subprocesses.
class ProcessTest < Minitest::Test
  FIXTURES = File.expand_path("fixtures", __dir__)
  LIB = File.expand_path("../lib", __dir__)

  def setup
    @ingest = FakeIngest.new.start
    @env = ENV.to_h.reject { |k, _| k.start_with?("FITA_") }
    @env.merge!("FITA_KEY" => KEY, "FITA_HOST" => @ingest.url, "FITA_SERVICE" => "process", "FITA_RELEASE" => "1.0.0")
  end

  def teardown
    @ingest.close
  end

  def command(name)
    [@env, RbConfig.ruby, "-I", LIB, File.join(FIXTURES, name), { unsetenv_others: true }]
  end

  def run_fixture(name)
    out, err, status = Open3.capture3(*command(name))
    [out, err, status]
  end

  def messages
    @ingest.items("/v1/logs").map { |l| l["message"] }
  end

  def test_unhandled_error_is_sent_written_to_stderr_and_exits_with_1
    started = Fita::Transport.monotonic
    _, err, status = run_fixture("crash.rb")
    assert_equal 1, status.exitstatus
    assert_includes err, "unhandled crash (TypeError)"
    assert_operator Fita::Transport.monotonic - started, :<, 10
    @ingest.wait_for("/api/1/envelope/")
    last = @ingest.events.first["exception"]["values"].last
    assert_equal ["TypeError", "unhandled crash"], last.values_at("type", "value")
    assert_equal({ "type" => "at_exit", "handled" => false }, last["mechanism"])
    assert_match(/charge\z/, last["stacktrace"]["frames"].last["function"])
  end

  def test_the_app_that_handles_its_own_error_decides
    _, err, status = run_fixture("handled.rb")
    assert_equal "the app handled it its own way: handled by the app\n", err
    assert_equal 1, status.exitstatus
    @ingest.wait_for("/api/1/envelope/")
    assert_equal 1, @ingest.events.size
    assert_equal "handled by the app", @ingest.events.first["exception"]["values"].last["value"]
  end

  def test_the_normal_end_sends_what_is_in_the_queue
    _, err, status = run_fixture("exit_flush.rb")
    assert_equal 0, status.exitstatus, err
    assert_equal ["last log"], messages
  end

  def signal(name)
    stdin, stdout, stderr, wait = Open3.popen3(*command(name))
    stdin.close
    assert_equal "ready", stdout.gets.to_s.strip
    Process.kill("TERM", wait.pid)
    status = wait.value
    [stdout.read, stderr.read, status]
  ensure
    [stdout, stderr].each { |io| io&.close }
  end

  def test_sigterm_sends_what_is_missing_and_ends_by_the_signal
    _, _, status = signal("sigterm.rb")
    assert status.signaled?
    assert_equal Signal.list["TERM"], status.termsig
    assert_equal ["before the signal"], messages
    assert_empty @ingest.at("/api/1/envelope/")
  end

  def test_with_the_app_handler_the_app_decides
    out, _, status = signal("sigterm_app.rb")
    assert_equal 3, status.exitstatus
    assert_includes out, "the app left its own way"
    assert_equal ["before the signal"], messages
  end

  def test_after_fork_the_child_sends_by_itself_and_nothing_goes_twice
    skip "no fork on this platform" unless Process.respond_to?(:fork)

    out, err, status = run_fixture("fork.rb")
    assert_equal 0, status.exitstatus, err
    assert_includes out, "child: flags alive"
    assert_includes out, "child: close true"
    assert_includes out, "child exited with 0"
    assert_includes out, "parent: close true"
    assert_equal ["before the fork", "from the child", "from the parent afterwards"], messages.sort
    assert_equal 3, messages.size
  end

  # Runs the fixture with Fita silent on every route, including the flags one, and returns the status and the time.
  def run_with_a_silent_fita(name)
    @ingest.delay = 20
    started = Fita::Transport.monotonic
    _, err, status = run_fixture(name)
    [status, Fita::Transport.monotonic - started, err]
  end

  def test_with_a_silent_fita_the_process_still_ends_on_time_with_its_code
    # without the last process reading (only the app's metrics), the queue is empty: there is nothing to wait for
    @env["FITA_METRICS"] = "app"
    status, spent, err = run_with_a_silent_fita("only_init.rb")
    assert_equal 0, status.exitstatus, err
    assert_operator spent, :<, 1.9
    @env.delete("FITA_METRICS")

    status, spent, err = run_with_a_silent_fita("crash.rb")
    assert_equal 1, status.exitstatus, err
    assert_includes err, "unhandled crash (TypeError)"
    # the 2 s of sending, plus the time Ruby takes to start
    assert_includes 1.9..4.0, spent
  end

  def test_close_gives_up_at_the_time_it_was_given
    @ingest.delay = 20
    client = Fita::Client.new(stderr: StringIO.new)
    client.init(key: KEY, host: @ingest.url, logger: false, flush_on_exit: false, capture_uncaught: false)
    client.info("stuck")
    client.track("stuck")
    started = Fita::Transport.monotonic
    refute client.close(0.4)
    # a single deadline for all the queues, not one for each
    assert_in_delta 0.4, Fita::Transport.monotonic - started, 0.2
  end

  def test_the_job_libraries_are_wired_and_each_error_goes_once_with_the_job_name
    out, err, status = run_fixture("job_libs.rb")
    assert_equal 0, status.exitstatus, err
    assert_includes out, "the app's on_thread_error: GoodJob's thread"
    got = @ingest.events.map do |event|
      last = event["exception"]["values"].last
      [last["value"], last["mechanism"]["type"], event["transaction"], event["extra"].values_at("job_id", "queue")]
    end
    assert_equal [["GoneWorker", "sidekiq", "GoneWorker", %w[s-4 default]],
                  ["GoodJob's thread", "good_job", nil, [nil, nil]],
                  ["gateway down", "sidekiq", "ChargeWorker", %w[s-2 payments]],
                  ["missing key", "sidekiq", "NotifyJob", ["s-3", nil]],
                  ["no job at all", "sidekiq", nil, [nil, nil]]], got.sort
    expected = Process.respond_to?(:fork) ? ["added", "from the child"] : ["added"]
    assert_equal expected, messages.sort
  end

  # The service name of a Rails app that did not give one, in a separate process (the fake Rails would apply to the other
  # tests).
  def service_with(rails)
    code = <<~RUBY
      module Rails
        class Application; end
        def self.application = @application ||= #{rails}
      end
      module MyShop
        class Application < Rails::Application; end
      end
      require "fita"
      Fita.init(env: "development", logger: false)
      Fita.info("hi")
    RUBY
    env = @env.except("FITA_SERVICE")
    _, err, = Open3.capture3(env, RbConfig.ruby, "-I", LIB, "-e", code, unsetenv_others: true, chdir: FIXTURES)
    JSON.parse(err[/\(development, not sent\) log (.*)$/, 1])["service"]
  end

  def test_the_service_of_a_rails_app_is_its_name
    # Rails 7.1 on tells the name; before that, it comes from the class
    assert_equal "shop-api", service_with('MyShop::Application.new.tap { |app| def app.name = "shop-api" }')
    assert_equal "my_shop", service_with("MyShop::Application.new")
    assert_equal "ruby", service_with("nil")
  end

  def test_the_logger_loaded_after_init_also_goes
    out, err, status = run_fixture("logger_later.rb")
    assert_equal 0, status.exitstatus, err
    assert_includes out, "order 88231 confirmed"
    logs = @ingest.items("/v1/logs")
    assert_equal ["order 88231 confirmed"], logs.map { |l| l["message"] }
    assert_equal "shop", logs.first["logger"]
  end

  def test_the_rails_broadcast_logger_sends_the_line_once
    out, err, status = run_fixture("broadcast.rb")
    assert_equal 0, status.exitstatus, err
    assert_equal 2, out.scan("only once").size
    assert_equal ["only once"], messages
  end
end
