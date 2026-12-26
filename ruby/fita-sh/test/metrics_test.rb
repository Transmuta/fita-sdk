# frozen_string_literal: true

require_relative "test_helper"
require_relative "metrics_points"
require "net/http"
require "open3"

# Metrics through the whole client: what goes out to `/v1/metrics`, when it goes, and what does not go.
class MetricsTest < ClientTest
  include MetricsPoints

  def start(interval: nil, **)
    @client = Fita::Client.new(stderr: @stderr, **(interval ? { metrics_interval: interval } : {}))
    @client.init(key: KEY, host: @ingest.url, logger: false, flush_on_exit: false, capture_uncaught: false,
                 service: "shop", **)
    @client
  end

  def test_a_thousand_calls_become_one_point_in_delta_with_the_service_and_the_key
    c = start(release: "2.14.1")
    1000.times { c.metric("orders", 1, { gateway: :pix }, type: :counter) }
    assert c.flush(3)
    assert_equal "Bearer #{KEY}", @ingest.at("/v1/metrics").first.headers["authorization"]
    all = points(@ingest)
    assert_equal 1, all.size
    point = all.first
    assert_equal ["orders", "sum", 1000.0, 1, true],
                 point.values_at("name", "kind", "asDouble", "aggregationTemporality", "isMonotonic")
    assert_equal({ "gateway" => "pix" }, point["labels"])
    assert_equal "fita-sh.ruby", point["scope"]["name"]
    assert_equal %w[shop production 2.14.1],
                 point["resource"].values_at("service.name", "deployment.environment.name", "service.version")
    refute_empty point["resource"]["host.name"]
    from, to = point.values_at("startTimeUnixNano", "timeUnixNano").map { |n| Integer(n) }
    assert_operator from, :<=, to
    assert_in_delta Time.now.to_f, to / 1e9, 10
  end

  def test_it_goes_alone_in_the_interval_and_the_next_period_starts_over
    c = start(interval: 0.1, metrics: "app")
    c.metric("queue", 3)
    @ingest.wait_for("/v1/metrics")
    c.metric("orders", 2, type: "counter")
    @ingest.wait_for("/v1/metrics", 2)
    assert_equal [["queue", 3.0], ["orders", 2.0]], points(@ingest).map { |p| p.values_at("name", "asDouble") }
  end

  def test_many_threads_at_once_lose_nothing
    c = start(interval: 0.05, metrics: "app")
    threads = Array.new(8) do |n|
      Thread.new do
        1000.times do |i|
          c.metric("orders", 1, { thread: n % 4 }, type: :counter)
          c.metric("elapsed", 0.2, { i: i % 7 }, type: :histogram, unit: "s")
        end
      end
    end
    threads.each(&:join)
    assert c.flush(5)
    assert_equal 8000, points(@ingest, "orders").sum { |p| p["asDouble"] }
    assert_equal 8000, points(@ingest, "elapsed").sum { |p| p["count"] }
  end

  def test_the_person_and_the_flag_are_not_labels_and_the_password_does_not_leave
    c = start
    c.with_user("u_4932") { c.metric("logins", 1, senha: "must-not-leak", customer: "529.982.247-25") }
    c.flush(3)
    assert_equal({ "customer" => "[redacted]", "senha" => "[redacted]" }, points(@ingest, "logins").first["labels"])
    refute_includes @ingest.at("/v1/metrics").map(&:body).join, "must-not-leak"
  end

  def test_with_fita_down_the_point_waits_in_the_queue_and_arrives_later
    c = start(metrics: "app")
    @ingest.status["/v1/metrics"] = 503
    c.metric("queue", 3)
    refute c.flush(0.3)
    at = points(@ingest).first["timeUnixNano"]
    @ingest.status.delete("/v1/metrics")
    sleep 1.1
    assert c.flush(3)
    # the time is the period's, not the time of sending
    assert_equal [3.0, at], points(@ingest).last.values_at("asDouble", "timeUnixNano")
  end

  def test_it_never_raises_not_even_off_and_says_what_did_not_go
    Fita::Client.new(stderr: @stderr).metric("queue", 1)
    c = start(metrics: "app")
    c.metric("a", 1, { "x" => Object.new, 3 => "z" })
    c.metric("b", "x")
    c.metric(nil, 1)
    c.metric("c", 1, "not a hash")
    c.metric("d", 10**400)
    c.metric("e", 1, type: ["gauge"], unit: 3)
    c.metric("f", Complex(1, 2))
    c.metric("g", Float::NAN)
    assert_includes warnings, '"b" came without a number'
    assert c.flush(3)
    assert_equal %w[a c e], points(@ingest).map { |p| p["name"] }.sort
  end

  def test_inside_a_signal_handler_it_does_not_raise
    c = start(metrics: "app")
    raised = []
    before = trap("USR1") do
      c.metric("queue", 1)
      c.info("in the signal")
    rescue Exception => e # rubocop:disable Lint/RescueException
      raised << e
    end
    Process.kill("USR1", Process.pid)
    sleep 0.1
    assert_empty raised
  ensure
    trap("USR1", before || "DEFAULT")
  end

  def test_numbers_of_ruby_and_the_same_series_for_the_same_text
    c = start(metrics: "app")
    c.metric("revenue", Rational("129.90"), gateway: "pix", type: :counter)
    c.metric("yes", true)
    [1, 1.0, true].each { |v| c.metric("n", 1, { v: v }, type: :counter) }
    [{ g: :pix }, { "g" => "pix" }].each { |labels| c.metric("g", 1, labels, type: :counter) }
    c.flush(3)
    assert_equal [129.9, { "gateway" => "pix" }], points(@ingest, "revenue").first.values_at("asDouble", "labels")
    assert_empty points(@ingest, "yes")
    assert_equal [["1", 2.0], ["true", 1.0]], points(@ingest, "n").map { |p| [p["labels"]["v"], p["asDouble"]] }.sort
    assert_equal [2.0], points(@ingest, "g").map { |p| p["asDouble"] }
  end

  def test_more_than_500_points_go_in_parts
    c = start(metrics: "app")
    600.times { |i| c.metric("m#{i}", 1) }
    c.flush(3)
    assert_equal 600, points(@ingest).size
  end

  # ----- what is on -----

  def test_off_sends_nothing_and_app_only_the_app_s_and_the_variable_wins
    c = start(metrics: "off")
    c.metric("queue", 1)
    c.close(2)
    assert_empty points(@ingest)
    ENV["FITA_METRICS"] = "app"
    c = start(metrics: "all")
    c.metric("queue", 1)
    c.close(2)
    assert_equal ["queue"], points(@ingest).map { |p| p["name"] }
  end

  def test_the_public_key_and_development_send_nothing
    [{ key: "fita_br_pub_test1234567890" }, { env: "development" }].each do |options|
      c = start(**options)
      c.metric("queue", 1)
      c.close(2)
    end
    assert_empty points(@ingest)
    assert_includes warnings, "(development, not sent)"
  end

  # ----- the process metrics -----

  def test_the_process_s_go_in_the_interval_and_once_in_the_close
    c = start
    50_000.times { +"garbage" }
    GC.start
    c.close(3)
    { "process.cpu.utilization" => "1", "process.memory.usage" => "By", "process.thread.count" => "{thread}",
      "ruby.memory.live_objects" => "{object}" }.each do |name, unit|
      found = points(@ingest, name)
      assert_equal 1, found.size, name
      assert_equal ["gauge", unit, {}], found.first.values_at("kind", "unit", "labels"), name
    end
    value = points(@ingest).to_h { |p| [p["name"], p["asDouble"]] }
    assert_operator value["process.memory.usage"], :>, 5_000_000
    assert_includes 0.0..1.0, value["process.cpu.utilization"]
    # only the GC time since init, not the process total
    gc = points(@ingest, "ruby.gc.duration").first
    assert_equal %w[sum s], gc.values_at("kind", "unit")
    assert_operator gc["asDouble"], :<=, GC.stat(:time) / 1000.0

    ticking = start(interval: 0.1)
    @ingest.wait_for("/v1/metrics", 3)
    ticking.close(2)
  end

  def test_the_app_s_flush_does_not_send_them_nor_a_function
    c = start
    c.metric("queue", 1)
    c.flush(3)
    assert_equal ["queue"], points(@ingest).map { |p| p["name"] }
    ENV["AWS_LAMBDA_FUNCTION_NAME"] = "charge"
    c = start
    c.metric("other", 1)
    c.close(3)
    last = points(@ingest).last
    assert_equal "other", last["name"]
    refute_includes last["resource"], "host.name"
  ensure
    ENV.delete("AWS_LAMBDA_FUNCTION_NAME")
  end

  def test_the_cores_follow_the_container_limit
    { "max 100000" => 8, "150000 100000" => 1, "400000 100000" => 4, "50000 100000" => 1, "garbage" => 8,
      nil => 8 }.each { |text, cores| assert_equal cores, Fita::Runtime.cores(8, text), text.inspect }
  end

  # ----- the request metrics -----

  def call(app, env = {})
    Fita::Rack.new(app, client: @client).call({ "REQUEST_METHOD" => "GET", "PATH_INFO" => "/orders/88231" }.merge(env))
  end

  def test_the_duration_by_method_route_and_status_and_never_the_address
    start
    sinatra = lambda do |env|
      env["sinatra.route"] = "GET /orders/:id"
      [201, {}, ["ok"]]
    end
    2.times { call(sinatra) }
    call(->(_env) { [404, {}, []] }, "REQUEST_METHOD" => "post")
    assert_raises(IOError) { call(->(_env) { raise IOError, "crashed" }) }
    # the server killed the request halfway: it counts, without a status
    catch(:out) { call(->(_env) { throw :out }) }
    # a WebSocket: the connection belongs to the app, and there is no response
    call(->(_env) { [-1, {}, []] })
    @client.flush(3)
    assert_equal [["GET", "/orders/:id", "201", 2], ["GET", nil, "500", 1], ["GET", nil, nil, 1],
                  ["POST", nil, "404", 1]], durations(@ingest)
    assert_equal %w[histogram s], points(@ingest, DURATION).first.values_at("kind", "unit")
    refute_includes @ingest.at("/v1/metrics").map(&:body).join, "88231"
  end

  class Slow
    attr_reader :closed

    def each
      yield "a"
      sleep 0.1
      yield "b"
    end

    def close = @closed = true
  end

  class Listed
    attr_reader :closed

    def each = yield("x")
    def to_ary = ["x"]
    def to_path = "/tmp/x"
    def close = @closed = true
  end

  def test_the_duration_goes_to_the_end_of_the_body_and_the_body_is_the_app_s
    start
    slow = Slow.new
    _, _, body = call(->(_env) { [200, {}, slow] })
    chunks = []
    body.each { |chunk| chunks << chunk }
    body.close
    assert_equal %w[a b], chunks
    assert slow.closed
    refute_respond_to body, :to_path
    refute_respond_to body, :to_ary

    listed = Listed.new
    _, _, body = call(->(_env) { [200, {}, listed] })
    assert_equal ["x", "/tmp/x"], [body.to_ary.first, body.to_path]
    assert listed.closed

    # a list that is already complete goes on as it came
    ready = ["ok"]
    assert_same ready, call(->(_env) { [200, {}, ready] })[2]
    @client.flush(3)
    point = points(@ingest, DURATION).first
    assert_equal 3, point["count"]
    assert_includes 0.1..2.0, point["sum"]
  end

  def test_the_server_that_says_it_finished_measures_without_touching_the_body
    start
    finished = []
    slow = Slow.new
    assert_same slow, call(->(_env) { [200, {}, slow] }, "rack.response_finished" => finished)[2]
    sleep 0.05
    finished.reverse_each { |f| f.call({}, 200, {}, nil) }
    @client.flush(3)
    point = points(@ingest, DURATION).first
    assert_equal 1, point["count"]
    assert_operator point["sum"], :>=, 0.05
  end

  def test_two_layers_measure_once_and_off_measures_nothing
    start
    inner = Fita::Rack.new(->(_env) { [200, {}, []] }, client: @client)
    call(inner)
    @client.flush(3)
    assert_equal [["GET", nil, "200", 1]], durations(@ingest)
    start(metrics: "app")
    env = { "REQUEST_METHOD" => "GET" }
    Fita::Rack.new(->(_env) { [200, {}, []] }, client: @client).call(env)
    # the measurement is only what ends the request's context
    assert_equal ["REQUEST_METHOD", Fita::Requests::KEY], env.keys
    @client.flush(3)
    assert_equal [["GET", nil, "200", 1]], durations(@ingest)
  end

  # ----- the process -----

  FIXTURES = File.expand_path("fixtures", __dir__)
  LIB = File.expand_path("../lib", __dir__)

  def command(name)
    env = ENV.to_h.reject { |k, _| k.start_with?("FITA_") }
    env.merge!("FITA_KEY" => KEY, "FITA_HOST" => @ingest.url, "FITA_SERVICE" => "shop", "FITA_RELEASE" => "1.0.0")
    [env, RbConfig.ruby, "-I", LIB, File.join(FIXTURES, name), { unsetenv_others: true }]
  end

  def test_the_end_of_the_process_sends_the_app_s_and_the_process_s_once
    { "end" => :success?.to_proc, "error" => ->(s) { s.exitstatus == 1 },
      "signal" => ->(s) { s.termsig == Signal.list["TERM"] } }.each_with_index do |(how, ended), i|
      env, *rest = command("metrics_end.rb")
      _, err, status = Open3.capture3(env.merge("HOW" => how), *rest)
      assert ended.call(status), "#{how}: #{status.inspect} #{err}"
      assert_equal [2.0] * (i + 1), points(@ingest, "orders").map { |p| p["asDouble"] }, how
      assert_equal i + 1, points(@ingest, "process.cpu.utilization").size, how
    end
  end

  def test_what_the_parent_summed_goes_once_and_each_child_sums_its_own
    skip "no fork on this platform" unless Process.respond_to?(:fork)

    stdin, stdout, stderr, wait = Open3.popen3(*command("prefork.rb"))
    stdin.close
    port = Integer(stdout.gets)
    answers = Array.new(8) do
      Thread.new { Array.new(25) { Net::HTTP.get(URI("http://127.0.0.1:#{port}/")) } }
    end.flat_map(&:value)
    # the interval is 0.3 s in the fixture: each child's timer sends by itself
    deadline = Fita::Transport.monotonic + 10
    sleep 0.05 while points(@ingest, DURATION).sum { |p| p["count"] } < 200 && Fita::Transport.monotonic < deadline
    assert_equal 200, points(@ingest, DURATION).sum { |p| p["count"] }
    Process.kill("TERM", wait.pid)
    wait.value
    assert_equal "", stderr.read
    assert_operator answers.uniq.size, :>, 1, "only one process served"
    assert_equal 5, points(@ingest, "from.parent").sum { |p| p["asDouble"] }
    assert_equal 200, points(@ingest, "orders").sum { |p| p["asDouble"] }
    assert_equal 1, points(@ingest, "after.daemon").size if Process.respond_to?(:daemon)
  ensure
    [stdout, stderr].each { |io| io&.close }
  end
end
