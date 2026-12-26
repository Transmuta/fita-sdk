# frozen_string_literal: true

require_relative "test_helper"

# The calls: what each one sends and gives back, what it warns about, and that the app's result and its error always go
# through as they came.
class CallsTest < ClientTest
  def logs = @ingest.items("/v1/logs")

  def check_ins
    @ingest.at("/api/1/envelope/").map { |r| r.body.lines.map { |line| JSON.parse(line) } }
           .select { |lines| lines[1]["type"] == "check_in" }.map(&:last)
  end

  # ----- with_fields -----

  def test_the_fields_go_in_the_logs_and_the_errors_inside_and_only_there
    c = start
    result = c.with_fields(order: 7, step: "cart") do
      c.info("inside", step: "pay")
      c.with_fields("item" => "a") { c.capture_error(RuntimeError.new("no stock"), item: "b") }
      :kept
    end
    c.info("outside")
    c.flush(3)
    assert_equal :kept, result
    inside, outside = logs
    assert_equal [7, "pay"], inside.values_at("order", "step")
    assert_nil outside["order"]
    assert_equal({ "order" => 7, "step" => "cart", "item" => "b" }, @ingest.events.first["extra"])
  end

  def test_an_error_caught_outside_the_block_keeps_what_was_around_it
    c = start
    begin
      c.with_user("u1", email: "ana@example.com") { c.with_fields(order: 7) { raise "gateway down" } }
    rescue RuntimeError => e
      c.capture_error(e)
    end
    # another error, later, is nobody's
    c.capture_error(ArgumentError.new("other"))
    c.flush(3)
    down, other = @ingest.events.sort_by { |e| e["exception"]["values"].last["value"] }
    assert_equal({ "id" => "u1", "email" => "ana@example.com" }, down["user"])
    assert_equal 7, down["extra"]["order"]
    assert_nil other["user"]
    assert_empty other["extra"]
  end

  def test_the_error_that_left_the_block_can_still_be_marshalled
    c = start
    error = assert_raises(RuntimeError) { c.with_user("u1") { raise "x" } }
    c.capture_error(error)
    assert_equal "x", Marshal.load(Marshal.dump(error)).message
  end

  # ----- an error in place of the fields -----

  def test_an_error_in_place_of_the_fields_goes_in_the_log
    c = start
    begin
      begin
        raise IOError, "socket closed"
      rescue IOError
        raise "charge failed"
      end
    rescue RuntimeError => e
      c.error("could not charge", e, order: 7)
    end
    c.flush(3)
    log, = logs
    assert_equal 7, log["order"]
    assert_equal "RuntimeError", log["error"]["name"]
    assert_equal "charge failed", log["error"]["message"]
    assert_equal "socket closed", log["error"]["cause"]["message"]
  end

  # ----- with_user -----

  def test_nobody_signed_in_is_nobody
    c = start
    [nil, "", "  "].each { |id| assert_equal(:ran, c.with_user(id, email: "a@example.com") { c.info("nobody") || :ran }) }
    c.with_user("u1") { c.with_user(nil) { c.info("still u1") } }
    c.flush(3)
    assert_equal [nil, nil, nil, "u1"], logs.map { |l| l["user_id"] }
  end

  def test_the_traits_of_the_user_decide_the_flags_and_identify_adds_to_them
    who = { "kind" => "people", "value" => "ana@example.com" }
    @ingest.rules = [toggle("beta", [EVERYONE.merge("who" => who)])]
    c = start
    assert c.ready(3)
    assert(c.with_user("u1", email: "ana@example.com") { c.flag("beta", false) })
    refute(c.with_user("u2") { c.flag("beta", false) })
    c.with_user("u3") do
      refute c.flag("beta", false)
      c.identify("u3", email: "ana@example.com")
      assert c.flag("beta", false)
    end
  end

  # ----- capture_error -----

  def test_the_same_error_twice_answers_the_same_id_and_goes_once
    c = start
    error = RuntimeError.new("x")
    assert_equal c.capture_error(error), c.capture_error(error)
    c.flush(3)
    assert_equal 1, @ingest.events.size
  end

  def test_the_errors_inside_a_group_go_with_it
    group = RuntimeError.new("2 failed")
    inner = [ArgumentError.new("first"), KeyError.new("second")]
    group.define_singleton_method(:errors) { inner }
    c = start
    c.capture_error(group)
    c.flush(3)
    assert_equal %w[KeyError ArgumentError RuntimeError],
                 @ingest.events.first["exception"]["values"].map { |v| v["type"] }
  end

  # ----- span -----

  def test_without_traces_the_span_just_runs_the_block
    c = start
    assert_equal(3, c.span("sum", items: 2) { 1 + 2 })
    assert_equal("no name", c.span(nil) { "no name" })
    assert_nil c.span("no block")
    assert_raises(KeyError) { c.span("breaks") { raise KeyError, "app's" } }
  end

  # ----- heartbeats -----

  def test_with_heartbeat_says_how_the_block_went_and_gives_back_its_result
    c = start
    assert_equal(:done, c.with_heartbeat("backup") { sleep(0.05) && :done })
    assert_raises(IOError) { c.with_heartbeat("backup") { raise IOError, "disk" } }
    assert_equal("early", catch(:out) { c.with_heartbeat("backup") { throw :out, "early" } })
    assert_raises(SystemExit) { c.with_heartbeat("backup") { exit(0) } }
    assert_raises(SystemExit) { c.with_heartbeat("backup") { exit(3) } }
    c.flush(3)
    sent = check_ins
    assert_equal({ "error" => 2, "ok" => 3 }, sent.map { |b| b["status"] }.tally)
    assert(sent.any? { |b| b["duration"] >= 0.05 })
    assert(sent.all? { |b| b["monitor_slug"] == "backup" })
  end

  def test_with_heartbeat_follows_the_thread_the_block_gives_back
    c = start
    good = c.with_heartbeat("good") { Thread.new { sleep(0.1) && 7 } }
    c.flush(1)
    assert_empty check_ins, "the thread was still running"
    bad = c.with_heartbeat("bad") { Thread.new { sleep(0.1) && raise("inside") }.tap { |t| t.report_on_exception = false } }
    assert_equal 7, good.value
    assert_raises(RuntimeError) { bad.value }
    @ingest.wait_for("/api/1/envelope/", 2)
    assert_equal({ "good" => "ok", "bad" => "error" }, check_ins.to_h { |b| b.values_at("monitor_slug", "status") })
    assert(check_ins.all? { |b| b["duration"] >= 0.1 })
  end

  def test_with_heartbeat_sees_the_thread_that_had_already_failed
    c = start
    thread = Thread.new { raise "at once" }.tap { |t| t.report_on_exception = false }
    sleep 0.01 while thread.alive?
    c.with_heartbeat("quick") { thread }
    @ingest.wait_for("/api/1/envelope/")
    assert_equal ["error"], check_ins.map { |b| b["status"] }
  end

  # what a lazy query looks like (`ActiveRecord::Relation`): asking it anything that loads it would run it
  def test_a_lazy_result_is_given_back_without_being_run
    runs = 0
    lazy = [1, 2].lazy.map { |n| (runs += 1) && n }
    c = start
    results = [c.with_heartbeat("report") { lazy }, c.span("load") { lazy }, c.with_user("u1") { lazy },
               c.with_fields(a: 1) { lazy }]
    assert(results.all? { |r| r.equal?(lazy) })
    assert_equal 0, runs
  end

  def test_an_unknown_status_sends_nothing_and_warns
    c = start
    c.heartbeat("backup", :late)
    c.flush(1)
    assert_empty check_ins
    assert_includes warnings, "the status of a heartbeat is :ok or :error"
  end

  # ----- flags for the page -----

  def test_the_browser_gets_only_its_flags_and_the_json_cannot_close_the_script
    page = toggle("banner", [EVERYONE]).merge("client_side" => true, "kind" => "config",
                                              "variants" => [{ "key" => "on", "value" => "</script><b>&\u2028" }],
                                              "fallback" => "on", "rest" => "on")
    @ingest.rules = [page, toggle("server-only", [EVERYONE]).merge("client_side" => false)]
    c = start
    assert c.ready(3)
    all = c.with_user("u1") { c.get_all_flags }
    browser = c.with_user("u1") { c.get_browser_flags }
    assert_equal %w[banner server-only], all.keys.sort
    assert_equal %w[banner], browser.keys
    json = Fita.to_html_json(browser)
    refute_match(/[<>&\u2028]/, json)
    assert_equal browser, JSON.parse(json)
    assert_equal "null", Fita.to_html_json(nil)
    c.flush(3)
    assert_empty @ingest.items("/v1/events"), "listing the flags is not an exposure"
  end

  # ----- exposure -----

  def test_the_exposure_goes_once_per_flag_user_and_variant
    @ingest.rules = [toggle("f", [EVERYONE])]
    c = start
    assert c.ready(3)
    3.times { c.with_user("u1") { c.flag("f", false) } }
    c.with_user("u2") { c.flag("f", false) }
    c.flag("f", false)
    @ingest.etag = '"v2"'
    @ingest.rules = [toggle("f", [], on: false)]
    c.instance_variable_get(:@flags).__send__(:fetch)
    2.times { c.with_user("u1") { refute c.flag("f", true) } }
    c.flush(3)
    seen = @ingest.items("/v1/events").map { |e| e.values_at("person_id", "variant") }
    assert_equal [%w[u1 off], %w[u1 on], %w[u2 on]], seen.sort
  end

  # ----- before init -----

  def test_a_call_before_init_warns_once
    c = Fita::Client.new(stderr: @stderr)
    c.info("lost")
    refute c.flag("x", false)
    assert_equal 1, warnings.scan("was used before Fita.init").size
    assert_includes warnings, "Fita.info was used before Fita.init"
  end

  def test_the_sdk_the_app_turned_off_does_not_warn_of_early_calls
    ENV["FITA_ENABLED"] = "false"
    Fita::Client.new(stderr: @stderr).info("quiet")
    assert_empty warnings
  end

  # ----- metrics of track -----

  def test_an_event_outside_a_request_has_no_page
    c = start
    c.track("signed_up")
    c.flush(3)
    refute_includes @ingest.items("/v1/events").first, "path"
  end

  # ----- the package twice -----

  def test_the_package_loaded_twice_keeps_one_client
    lib = File.expand_path("../lib/fita.rb", __dir__)
    script = "require 'fita'; a = Fita.client; load #{lib.inspect}; print a.equal?(Fita.client)"
    out = IO.popen([RbConfig.ruby, "-w", "-I", File.dirname(lib), "-e", script], err: %i[child out], &:read)
    assert_equal "true", out
  end
end
