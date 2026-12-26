# frozen_string_literal: true

require "minitest/autorun"
require "open3"
require_relative "../../fita-sh/test/fake_ingest"
require_relative "../../fita-sh/test/metrics_points"

# The Railtie in a real Rails app: each scenario starts the app in its own process (Rails only initializes once per
# process), against a fake ingest.
class RailtieTest < Minitest::Test
  KEY = "fita_br_sec_test1234567890"
  APP = File.expand_path("../app.rb", __dir__)

  def setup
    @ingest = FakeIngest.new.start
  end

  def teardown
    @ingest.close
  end

  def boot(scenario, extra = {}, app = APP)
    env = ENV.to_h.reject { |k, _| k.start_with?("FITA_", "OTEL_") }
    env.merge!("FITA_HOST" => @ingest.url, "FITA_KEY" => KEY).merge!(extra)
    env.delete("FITA_KEY") if extra["FITA_KEY"].nil? && extra.key?("FITA_KEY")
    out, err, status = Open3.capture3(env, RbConfig.ruby, app, scenario.to_s, unsetenv_others: true)
    assert status.success?, "the app exited with #{status.exitstatus}:\n#{err}"
    [JSON.parse(out[/^FACTS (.*)$/, 1]), out, err]
  end

  def run_app(name, extra = {})
    boot("", extra, File.expand_path("../#{name}.rb", __dir__))
  end

  def logs(message)
    @ingest.items("/v1/logs").select { |l| l["message"] == message }
  end

  def events
    @ingest.events.map do |e|
      last = e["exception"]["values"].last
      [last["type"], last["value"], last["mechanism"]]
    end
  end

  def test_with_init_the_railtie_puts_the_middleware_the_logger_and_the_rails_errors
    facts, out, = boot("on")
    assert_equal "Fita::Rack", facts["first_middleware"]
    assert_equal({ "log" => 200, "boom" => 500, "handled" => 200, "sent" => 500 }, facts["status"])
    assert facts["close"]

    # Rails.logger: the usual line still comes out (on both loggers), and goes once to Fita
    assert_equal 2, out.scan("charging in rails").size
    logs = @ingest.items("/v1/logs").select { |l| l["message"] == "charging in rails" }
    assert_equal 1, logs.size
    assert_equal %w[info api], logs.first.values_at("level", "service")

    got = events
    # the 500 page: Rails handled it, and reported it as unhandled
    assert_includes got, ["ArgumentError", "crashed in the route", { "type" => "rails", "handled" => false }]
    # Rails.error.handle
    assert_includes got, ["IOError", "handled by rails", { "type" => "rails", "handled" => true }]
    # the app sent it and raised again: Rails reported the same error, which does not go again
    assert_includes got, ["KeyError", "sent by the app", { "type" => "generic", "handled" => true }]
    assert_equal 3, got.size, got.inspect
    crashed = @ingest.events.find { |e| e["exception"]["values"].last["value"] == "crashed in the route" }
    assert_equal({ "method" => "GET", "url" => "/boom" }, crashed["request"])
    handled = @ingest.events.find { |e| e["exception"]["values"].last["value"] == "handled by rails" }
    assert_equal 7, handled["extra"]["order"]
    assert_equal [1, { "sku" => "a" }], handled["extra"]["items"]
    assert_empty handled["extra"].keys & %w[customer list]
  end

  def test_the_error_that_climbs_to_the_server_goes_once
    facts, = boot("propagate")
    assert_equal "Fita::Rack", facts["first_middleware"]
    assert_equal "escaped: ArgumentError", facts["status"]["boom"]
    # Rails reports it and lets it go up, and Fita::Rack sees the same error passing by: it goes only once
    assert_equal 1, events.count { |type, _, _| type == "ArgumentError" }, events.inspect
  end

  def test_without_the_key_the_railtie_does_nothing
    facts, out, err = boot("on", "FITA_KEY" => nil)
    refute_equal "Fita::Rack", facts["first_middleware"]
    assert_equal 500, facts["status"]["boom"]
    assert_includes err, "no key"
    assert_includes out, "charging in rails"
    sleep 0.2
    assert_empty @ingest.at("/v1/logs")
    assert_empty @ingest.at("/api/1/envelope/")
  end

  def test_without_init_the_railtie_does_nothing
    facts, = boot("on", "NO_INIT" => "1")
    refute_equal "Fita::Rack", facts["first_middleware"]
    assert_equal 500, facts["status"]["boom"]
    sleep 0.2
    assert_empty @ingest.at("/v1/logs")
    assert_empty @ingest.at("/api/1/envelope/")
    assert_empty @ingest.at("/v1/flags/rules")
  end

  # ----- the automatic user: Warden (Devise) and Rails 8's Current -----

  def test_the_logged_in_person_becomes_with_user_only_with_the_id_and_does_not_leak
    facts, = run_app("user")
    assert_equal [200, 200, 200, 200, 200, 500, 200, 200, 200, 200], facts["status"]
    assert facts["close"]
    who = ->(message) { logs(message).map { |l| l["user_id"] } }
    assert_equal [nil, nil, nil], who.call("open page")
    assert_equal ["5"], who.call("logged in")
    assert_equal ["5", nil], who.call("in the account")
    assert_equal ["from-code"], who.call("using with_user")
    assert_equal [nil], who.call("logged out")
    assert_equal ["77"], who.call("through current")
    event, = @ingest.events
    assert_equal({ "id" => "5" }, event["user"])
    refute_includes JSON.generate(@ingest.items("/v1/logs") + @ingest.events), "ana@example.com"
  end

  def test_capture_user_false_turns_the_automatic_person_off
    run_app("user", "NO_USER" => "1")
    assert_equal [nil], logs("logged in").map { |l| l["user_id"] }
    assert_equal [nil], logs("through current").map { |l| l["user_id"] }
    assert_nil @ingest.events.first["user"]
  end

  # ----- ActiveJob -----

  def test_the_failed_job_goes_once_with_its_name_and_what_the_app_handles_does_not
    facts, = run_app("jobs")
    assert facts["close"]
    # charge runs through the adapter and through the app's perform_now; the one in the fork counts in the child
    assert_equal({ "charge" => 2, "add" => 1, "retry" => 2, "exhaust" => 2, "discard" => 1 }, facts["tries"])
    assert_equal "the app handled it: gateway down 2", facts["handled"]
    got = @ingest.events.map do |e|
      last = e["exception"]["values"].last
      [last["type"], last["value"], last["mechanism"], e["transaction"], e["tags"]["job"]]
    end
    active_job = { "type" => "active_job", "handled" => false }
    assert_includes got, ["IOError", "gateway down 1", active_job, "ChargeJob", "ChargeJob"]
    assert_includes got, ["KeyError", "exhausted", active_job, "ExhaustJob", "ExhaustJob"]
    assert_includes got, ["TypeError", "seen by rails", active_job, "AddJob", "AddJob"]
    if facts["fork"]
      assert_equal 0, facts["fork"]
      # the forked child sent before exit!, which skips at_exit
      assert_includes got, ["IOError", "gateway down 3", active_job, "ChargeJob", "ChargeJob"]
      assert_equal 1, logs("charging 3").size
    end
    assert_equal(facts["fork"] ? 4 : 3, got.size, got.inspect)
    charge = @ingest.events.find { |e| e["exception"]["values"].last["value"] == "gateway down 1" }
    assert_equal "payments", charge["extra"]["queue"]
    assert_match(/\A[0-9a-f-]{36}\z/, charge["extra"]["job_id"])
    refute(charge["extra"].keys.any? { |k| k.include?("job") && k != "job" && k != "job_id" })
  end

  # ----- traces -----

  def spans = @ingest.spans

  def attrs(span)
    span["attributes"].to_h do |a|
      kind, value = a["value"].first
      [a["key"], kind == "intValue" ? value.to_i : value]
    end
  end

  def test_with_sample_rate_zero_only_the_failed_request_arrives_whole_with_route_sql_and_http
    facts, = run_app("traces", "FITA_SAMPLE_RATE" => "0")
    assert_equal [200, 500], facts["status"]
    assert facts["close"]
    all = spans
    assert_equal 1, all.map { |s| s["traceId"] }.uniq.size, all.map { |s| s["name"] }.inspect
    server = all.find { |s| s["kind"] == 2 }
    assert_equal "GET /crash", server["name"]
    assert_equal "/crash", attrs(server)["http.route"]
    assert_equal 2, server["status"]["code"]
    sql = all.find { |s| attrs(s)["db.system.name"] == "sqlite" }
    assert_equal "Order Load", sql["name"]
    assert_equal server["spanId"], sql["parentSpanId"]
    refute_includes attrs(sql)["db.query.text"], "42"
    http = all.find { |s| s["kind"] == 3 && s != sql }
    assert http, all.map { |s| s["name"] }.inspect
    refute(all.any? { |s| attrs(s)["url.path"] == "/orders/7" })
  end

  def test_with_every_request_sampled_the_route_has_the_pattern_and_the_query_has_no_values
    run_app("traces")
    server = spans.find { |s| s["kind"] == 2 && attrs(s)["url.path"] == "/orders/7" }
    assert_equal "GET /orders/:id", server["name"]
    sql = spans.find { |s| s["traceId"] == server["traceId"] && attrs(s)["db.system.name"] == "sqlite" }
    text = attrs(sql)["db.query.text"]
    refute_includes text, "ana@example.com"
    assert_includes text, "?"
    log, = logs("order shown")
    assert_equal server["traceId"], log["trace_id"]
  end

  # ----- whose the work is -----

  def test_the_jobs_the_futures_and_the_json_lines_of_a_request
    facts, = run_app("follow", "FITA_IGNORE_PATHS" => "/up")
    assert_equal [200] * 7, facts["status"]
    assert_equal "lazy", facts["loaded"], "the SDK ran the app's lazy query"
    servers = spans.select { |s| s["kind"] == 2 }.to_h { |s| [attrs(s)["url.path"], s] }
    refute servers.key?("/up"), "the health check became a trace"
    jobs = spans.select { |s| s["kind"] == 5 }
    assert_equal 12, jobs.size
    (1..6).each do |id|
      trace = servers["/orders/#{id}"]["traceId"]
      # the job continues the trace of the request, and is nobody's: the pool was born inside the first request
      job, = logs("job #{id}")
      assert_equal [trace, nil, nil], job.values_at("trace_id", "user_id", "order")
      # the one that runs right there is still the request's
      inline, = logs("job inline #{id}")
      assert_equal [trace, "u#{id}", id.to_s], inline.values_at("trace_id", "user_id", "order")
      future, = logs("future #{id}")
      assert_equal ["u#{id}", id.to_s], future.values_at("user_id", "order")
      paid, = logs("paid #{id}")
      assert_equal ["warn", "pix", "u#{id}"], paid.values_at("level", "gateway", "user_id")
    end
    check_ins = @ingest.at("/api/1/envelope/").map { |r| JSON.parse(r.body.lines.last) }
    assert_equal({ "report" => "ok", "later" => "error" }, check_ins.to_h { |b| b.values_at("monitor_slug", "status") })
  end

  # ----- metrics -----

  def test_the_duration_of_the_requests_goes_by_the_pattern_of_the_route_without_tracing
    facts, = run_app("metrics")
    assert_equal({ "status" => [200, 200, 500, 404, 200], "close" => true }, facts)
    assert_equal [["GET", "/till/:id", "200", 1], ["GET", "/orders/:id", "200", 2], ["GET", "/crash/:id", "500", 1],
                  ["GET", nil, "404", 1]].sort_by(&:to_s), MetricsPoints.durations(@ingest)
    body = @ingest.at("/v1/metrics").map(&:body).join
    refute_includes body, "8823"
    assert_equal 1, MetricsPoints.points(@ingest, "process.memory.usage").size
  end

  # ----- semantic_logger -----

  def check_semantic(out)
    assert_includes out, "charging with password s3cr3t-x" # the usual log still comes out
    charging, = logs("charging with password [redacted]")
    assert charging, @ingest.items("/v1/logs").inspect
    assert_equal 7, charging["order"]
    assert_equal "[redacted]", charging["senha"]
    assert_equal "u_9", charging["user_id"]
    assert_equal "Billing", charging["logger"]
    assert_equal "info", charging["level"]
    slow, = logs("slow")
    assert_equal %w[warn downtown], slow.values_at("level", "shop")
    failed, = logs("failed")
    assert_equal "error", failed["level"]
    assert_equal "RuntimeError", failed["error"]["name"]
    assert_equal [8], @ingest.items("/v1/logs").filter_map { |l| l["order"] if l["message"] == "" }
    assert_empty logs("below the level")
    # each line once, even though it also goes through the ordinary Logger (the Wrapper appender)
    assert_equal 4, @ingest.items("/v1/logs").size, @ingest.items("/v1/logs").map { |l| l["message"] }.inspect
    refute_includes JSON.generate(@ingest.items("/v1/logs")), "s3cr3t-x"
  end

  def test_semantic_logger_goes_by_the_appender_once_with_the_person_of_the_thread
    facts, out, = run_app("semantic")
    assert facts["close"]
    check_semantic(out)
  end

  def test_semantic_logger_in_sync_mode
    facts, out, = run_app("semantic", "SYNC" => "1")
    assert facts["close"]
    check_semantic(out)
  end
end
