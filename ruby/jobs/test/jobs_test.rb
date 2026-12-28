# frozen_string_literal: true

require "minitest/autorun"
require "json"
require "open3"
require "rbconfig"
require_relative "../../fita-sh/test/fake_ingest"

# The real Sidekiq and GoodJob, each in its own worker, against a fake ingest: a job that fails becomes a single
# error, with the job's name, even with Rails, Sidekiq and GoodJob all seeing the same error; what works and what
# the app handles are not errors; and the job's log arrives, even with the worker ending by SIGTERM. Needs
# REDIS_URL and DATABASE_URL.
class JobsTest < Minitest::Test
  KEY = "fita_br_sec_test1234567890"
  DIR = File.expand_path("..", __dir__)

  def setup
    skip "without REDIS_URL and DATABASE_URL" unless ENV["REDIS_URL"] && ENV["DATABASE_URL"]
    @ingest = FakeIngest.new.start
  end

  def teardown
    @ingest&.close
  end

  def env(adapter)
    base = ENV.to_h.reject { |k, _| k.start_with?("FITA_", "OTEL_") }
    base.merge("FITA_KEY" => KEY, "FITA_HOST" => @ingest.url, "ADAPTER" => adapter)
  end

  def bundle(*args)
    [Gem.bin_path("bundler", "bundle"), "exec", *args]
  end

  # Enqueues, starts the worker, waits for the errors to arrive and ends the worker with SIGTERM.
  def work(adapter, worker, errors:, logs:)
    out, status = Open3.capture2e(env(adapter), RbConfig.ruby, *bundle("ruby", "enqueue.rb", adapter), chdir: DIR)
    assert status.success?, out
    read, write = IO.pipe
    pid = Process.spawn(env(adapter), RbConfig.ruby, *bundle(*worker), chdir: DIR, out: write, err: write)
    write.close
    output = +""
    reader = Thread.new { output << read.read.to_s }
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 60
    until (@ingest.events.size >= errors && logs.all? { |m| messages.include?(m) }) ||
          Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      sleep 0.2
    end
    sleep 1 # anything extra that might still come
    Process.kill("TERM", pid)
    _, status = Process.wait2(pid)
    reader.join(5)
    [status, output]
  ensure
    begin
      Process.kill("KILL", pid) if pid && Process.waitpid(pid, Process::WNOHANG).nil?
    rescue SystemCallError
      nil
    end
  end

  def messages
    @ingest.items("/v1/logs").map { |l| l["message"] }
  end

  def errors
    @ingest.events.map do |e|
      last = e["exception"]["values"].last
      [last["type"], last["value"], last["mechanism"], e["transaction"], e["tags"]["job"]]
    end
  end

  # The real pg gem, through ActiveRecord: the error's code and names go, and the row never does, also when the app writes
  # the message in a log.
  def test_the_error_of_a_real_postgres
    script = <<~RUBY
      require "active_record"
      require "fita"
      Fita.init(logger: false)
      ActiveRecord::Base.establish_connection(ENV.fetch("DATABASE_URL"))
      db = ActiveRecord::Base.connection
      db.execute("CREATE TEMP TABLE people (id int PRIMARY KEY, email text NOT NULL)")
      begin
        db.execute("INSERT INTO people VALUES (2, NULL), (2, 'ana@example.com')")
      rescue ActiveRecord::StatementInvalid => e
        Fita.warn("could not save: \#{e.message}")
      end
      2.times { db.execute("INSERT INTO people VALUES (1, 'ana@example.com')") }
    RUBY
    out, = Open3.capture2e(env("good_job"), RbConfig.ruby, *bundle("ruby", "-e", script), chdir: DIR)
    event, = @ingest.events
    assert event, out
    assert_equal({ "error.code" => "23505", "error.table" => "people", "error.constraint" => "people_pkey" },
                 event["extra"].slice("error.code", "error.table", "error.constraint"))
    refute_includes JSON.generate(event), "(id)=(1)"
    message, = messages
    assert_includes message, "Failing row contains ([redacted])"
  end

  def test_good_job
    status, output = work("good_job", %w[good_job start], errors: 1, logs: ["charging 1", "added 3", "retried and worked"])
    assert_includes output, "the app's on_thread_error: gateway down 1"
    assert_equal [["IOError", "gateway down 1", { "type" => "active_job", "handled" => false }, "ChargeJob", "ChargeJob"]],
                 errors, output
    event, = @ingest.events
    assert_equal "default", event["extra"]["queue"]
    refute_nil status
  end

  def test_sidekiq
    status, output = work("sidekiq", %w[sidekiq -r ./config/environment.rb -c 2], errors: 2, logs: ["charging in sidekiq 1", "added in sidekiq 3", "charging 2"])
    got = errors
    assert_includes got, ["IOError", "gateway down 1", { "type" => "sidekiq", "handled" => false }, "ChargeWorker", "ChargeWorker"],
                    output
    # an ActiveJob run by Sidekiq: the name is the job's, not JobWrapper's
    assert_includes got, ["IOError", "gateway down 2", { "type" => "active_job", "handled" => false }, "ChargeJob", "ChargeJob"]
    assert_equal 2, got.size, output
    assert_equal 0, status.exitstatus, output
  end
end
