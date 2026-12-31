# frozen_string_literal: true

require_relative "test_helper"

class LogsTest < ClientTest
  def test_go_in_batches_with_the_key_in_the_header_and_never_in_the_address
    c = start
    c.info("first", { "order" => 1 })
    c.warn("second", order: 2)
    assert c.flush(2)
    req, = @ingest.wait_for("/v1/logs")
    assert_equal "Bearer #{KEY}", req.headers["authorization"]
    assert_equal "fita-sh-ruby/#{Fita::VERSION}", req.headers["user-agent"]
    assert_equal "application/json", req.headers["content-type"]
    refute_includes req.path + req.query, KEY
    first, second = req.json
    assert_equal "first", first["message"]
    assert_equal "info", first["level"]
    assert_equal 1, first["order"]
    assert_equal "checkout", first["service"]
    assert_equal "production", first["env"]
    assert_match(/\A\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z\z/, first["dt"])
    assert_equal "warn", second["level"]
    assert_equal 2, second["order"]
  end

  def test_password_and_cpf_do_not_leave_even_if_before_send_puts_them_back
    before_send = lambda do |item|
      item[:data]["senha"] = "put back"
      item[:data]["note"] = "cpf 529.982.247-25"
      item
    end
    c = start(before_send: before_send)
    c.info("charging", { "senha" => "x", "cpf" => "529.982.247-25", "token" => "t" })
    c.flush(2)
    log, = @ingest.items("/v1/logs")
    assert_equal "[redacted]", log["senha"]
    assert_equal "[redacted]", log["cpf"]
    assert_equal "[redacted]", log["token"]
    assert_equal "cpf [redacted]", log["note"]
    # the time may have the same digits in its milliseconds
    refute_includes JSON.generate(log.except("dt")), "529"
  end

  def test_before_send_can_drop_and_change
    c = start(before_send: ->(item) { item[:data]["message"] == "out" ? nil : item })
    c.info("out")
    c.info("stays")
    c.flush(2)
    assert_equal ["stays"], @ingest.items("/v1/logs").map { |l| l["message"] }

    c.capture_error(ArgumentError.new("afterwards"))
    assert c.close(1)
    sleep 0.2
    assert_equal 1, @ingest.at("/v1/logs").size
  end

  def test_the_redact_option_allows_an_exact_name_and_warns_when_it_is_a_password
    c = start(redact: { allow: %w[card_brand password], fields: ["enrollment"] })
    c.info("x", card_brand: "visa", password: "p", enrollment: "123")
    c.flush(2)
    log, = @ingest.items("/v1/logs")
    assert_equal "visa", log["card_brand"]
    assert_equal "p", log["password"]
    assert_equal "[redacted]", log["enrollment"]
    assert_includes warnings, "redact.allow lets password through: the value goes to Fita in the clear."
  end

  def test_below_the_minimum_level_does_not_leave
    c = start(log_level: "warn")
    c.debug("d")
    c.info("i")
    c.warn("w")
    c.error("e")
    c.flush(2)
    assert_equal %w[w e], @ingest.items("/v1/logs").map { |l| l["message"] }
  end

  def test_outside_production_the_default_level_is_debug
    c = start(env: "staging")
    c.debug("d")
    c.flush(2)
    log, = @ingest.items("/v1/logs")
    assert_equal "staging", log["env"]
    assert_equal "debug", log["level"]
  end
end

module Deep
  module_function

  def failure
    raise Timeout::Error, "database timeout"
  rescue Timeout::Error
    raise IOError, "gateway down"
  end
end

class ErrorsTest < ClientTest
  def test_go_in_the_sentry_envelope_with_the_chain_and_the_person
    c = start(release: "v1")
    ident = nil
    c.with_user("u_1") do
      c.identify("u_1", email: "ana@example.com")
      begin
        Deep.failure
      rescue IOError => e
        ident = c.capture_error(e, { "order" => 7, "senha" => "s" })
      end
    end
    assert_match(/\A[0-9a-f]{32}\z/, ident)
    c.flush(2)
    req, = @ingest.wait_for("/api/1/envelope/")
    assert_equal "application/x-sentry-envelope", req.headers["content-type"]
    assert_equal "Sentry sentry_version=7, sentry_key=#{KEY}, sentry_client=fita-sh-ruby/#{Fita::VERSION}",
                 req.headers["x-sentry-auth"]
    refute req.headers.key?("authorization")
    header, item, body, = req.body.split("\n")
    assert_equal ident, JSON.parse(header)["event_id"]
    assert_equal body.bytesize, JSON.parse(item)["length"]
    event = JSON.parse(body)
    assert_equal "ruby", event["platform"]
    assert_equal "production", event["environment"]
    assert_equal "v1", event["release"]
    assert_equal "checkout", event["tags"]["service"]
    assert_equal({ "id" => "u_1", "email" => "ana@example.com" }, event["user"])
    assert_equal({ "order" => 7, "senha" => "[redacted]" }, event["extra"])
    values = event["exception"]["values"]
    assert_equal [["Timeout::Error", "database timeout"], ["IOError", "gateway down"]], values.map { |v| [v["type"], v["value"]] }
    assert_equal({ "type" => "generic", "handled" => true }, values.last["mechanism"])
    frames = values.last["stacktrace"]["frames"]
    # "Deep.failure" from Ruby 3.4 on; "rescue in failure" before
    assert_match(/(\A|[. ])failure\z/, frames.last["function"])
    assert frames.last["in_app"]
    assert_equal File.expand_path(__FILE__), frames.last["abs_path"]
    refute_includes body, "raise IOError"
  end

  def test_without_argument_inside_rescue_it_sends_what_is_being_handled
    c = start
    ident = begin
      raise KeyError, "gone"
    rescue KeyError
      c.capture_error
    end
    refute_nil ident
    c.flush(2)
    @ingest.wait_for("/api/1/envelope/")
    assert_equal "KeyError", @ingest.events.first["exception"]["values"].last["type"]
  end

  def test_what_is_not_an_exception_becomes_the_message
    c = start
    c.capture_error("just a text")
    c.flush(2)
    @ingest.wait_for("/api/1/envelope/")
    assert_equal [{ "type" => "Error", "value" => "just a text", "mechanism" => { "type" => "generic", "handled" => true } }],
                 @ingest.events.first["exception"]["values"]
  end

  def test_the_message_does_not_carry_the_source_line_of_error_highlight
    c = start
    begin
      nil.charge_order
    rescue NoMethodError => e
      c.capture_error(e)
    end
    c.flush(2)
    @ingest.wait_for("/api/1/envelope/")
    value = @ingest.events.first["exception"]["values"].last
    assert_includes value["value"], "charge_order"
    refute_includes value["value"], "nil.charge_order"
    refute_includes value["value"], "^^^"
  end
end

class FlagsTest < ClientTest
  def test_answer_right_away_fallback_until_the_rules_arrive_and_then_the_rule
    @ingest.rules = [toggle("new", [EVERYONE])]
    @ingest.delay = 0.3
    c = start
    refute c.flag("new", false)
    assert c.flag("no-rule", true)
    assert c.ready(3)
    assert c.flag("new", false)
    assert c.flag("new", true)
    req, = @ingest.at("/v1/flags/rules")
    assert_equal "env=production", req.query
    assert_equal "Bearer #{KEY}", req.headers["authorization"]
  end

  def test_the_off_flag_gives_its_fallback_and_variant_and_config_come_right
    @ingest.rules = [
      toggle("turned-off", [EVERYONE], on: false),
      { "key" => "button", "kind" => "variants", "variants" => [{ "key" => "blue", "value" => nil }, { "key" => "green", "value" => nil }],
        "fallback" => "blue", "on" => true, "rest" => "blue",
        "rules" => [{ "who" => { "kind" => "everyone" }, "percent" => 100, "split" => { "green" => 100 } }] },
      { "key" => "limit", "kind" => "config", "variants" => [{ "key" => "low", "value" => "10" }, { "key" => "high", "value" => "100" }],
        "fallback" => "low", "on" => true, "rest" => "low",
        "rules" => [{ "who" => { "kind" => "everyone" }, "percent" => 100, "split" => { "high" => 100 } }] }
    ]
    c = start
    assert c.ready(3)
    refute c.flag("turned-off", true)
    assert_equal "green", c.variant("button", "x")
    assert_equal "100", c.variant("limit", "1")
    assert_equal "default", c.variant("none", "default")
  end

  def test_inside_with_user_the_variant_goes_in_logs_and_errors_and_exposure_leaves_once_per_person
    @ingest.rules = [toggle("new", [EVERYONE])]
    c = start
    c.ready(3)
    c.with_user("u_1") do
      assert c.flag("new", false)
      assert c.flag("new", false)
      c.info("inside")
      c.capture_error(RuntimeError.new("x"))
    end
    c.with_user(2) { c.flag("new", false) }
    c.info("out")
    c.flush(2)
    logs = @ingest.items("/v1/logs")
    assert_equal "u_1", logs[0]["user_id"]
    assert_equal "on", logs[0]["flag.new"]
    refute logs[1].key?("user_id")
    refute logs[1].key?("flag.new")
    @ingest.wait_for("/api/1/envelope/")
    assert_equal "on", @ingest.events.first["tags"]["flag.new"]
    exposures = @ingest.items("/v1/events").select { |e| e["type"] == "exposure" }
    assert_equal [%w[new on u_1 u_1 server], %w[new on 2 2 server]],
                 exposures.map { |e| e.values_at("flag", "variant", "person_id", "visitor_id", "session_id") }
  end

  def test_with_user_returns_the_block_value_and_the_app_error_goes_to_the_app
    c = start
    assert_equal 42, c.with_user("u_1") { 42 }
    assert_raises(ZeroDivisionError) { c.with_user("u_1") { 1 / 0 } }
    c.info("afterwards")
    c.flush(2)
    refute @ingest.items("/v1/logs").first.key?("user_id")
  end

  def test_a_thread_born_inside_with_user_keeps_the_person
    c = start
    c.with_user("u_7") { Thread.new { c.info("in the thread") }.join }
    c.flush(2)
    assert_equal "u_7", @ingest.items("/v1/logs").first["user_id"]
  end

  def test_the_rule_that_did_not_change_comes_back_as_304_by_the_etag
    @ingest.rules = [toggle("new", [EVERYONE])]
    c = start(flags_interval: 0.1)
    c.ready(3)
    reqs = @ingest.wait_for("/v1/flags/rules", 2)
    assert_equal '"v1"', reqs[1].headers["if-none-match"]
    assert c.flag("new", false)
  end

  def test_ready_gives_up_on_time_when_fita_does_not_answer
    @ingest.status["/v1/flags/rules"] = 503
    c = start
    started = Fita::Transport.monotonic
    refute c.ready(0.3)
    assert_operator Fita::Transport.monotonic - started, :<, 1.5
    refute c.flag("new", false)
  end

  COHORT = { "who" => { "kind" => "cohort", "value" => "vip" }, "percent" => 100, "split" => { "on" => 100 } }.freeze

  def test_the_cohort_rule_asks_the_api
    @ingest.rules = [toggle("cohort", [COHORT])]
    c = start
    c.ready(3)
    c.with_user("u_1") { refute c.flag("cohort", false) }
    req, = @ingest.wait_for("/v1/flags")
    assert_equal({ "env" => "production", "context" => { "id" => "u_1" } }, req.json)
  end

  # Asks until the cohort answer arrives (it comes on a separate thread).
  def in_cohort?(client, id)
    50.times do
      return true if client.with_user(id) { client.flag("cohort", false) }

      sleep 0.02
    end
    false
  end

  def test_the_answer_of_the_cohort_decides_and_is_asked_once
    @ingest.rules = [toggle("cohort", [COHORT])]
    @ingest.cohort = { "cohort" => { "variant" => "on", "value" => "true" } }
    c = start
    c.ready(3)
    assert in_cohort?(c, "u_1")
    10.times { c.with_user("u_1") { assert c.flag("cohort", false) } }
    assert_equal 1, @ingest.at("/v1/flags").size
  end

  def test_without_an_answer_of_the_cohort_the_flag_decides_without_it
    @ingest.rules = [toggle("cohort", [COHORT])]
    @ingest.cohort = { "cohort" => "not an answer" }
    c = start
    c.ready(3)
    c.with_user("u_1") { refute c.flag("cohort", true) }
    @ingest.wait_for("/v1/flags")
    sleep 0.1
    c.with_user("u_1") { refute c.flag("cohort", true) }
    @ingest.status["/v1/flags"] = 500
    c.with_user("u_2") { refute c.flag("cohort", true) }
    @ingest.wait_for("/v1/flags", 2)
    refute_includes warnings, "internal error"
  end

  def test_after_close_the_flags_decide_with_the_last_rules_even_the_cohort_ones
    @ingest.rules = [toggle("cohort", [COHORT]), toggle("cohort-or-everyone", [COHORT, EVERYONE]), toggle("new", [EVERYONE])]
    @ingest.cohort = { "cohort" => { "variant" => "on", "value" => "true" } }
    c = start
    c.ready(3)
    assert in_cohort?(c, "u_1")
    c.close(1)
    asked = @ingest.at("/v1/flags").size
    # whoever already had the cohort answer keeps it, and whoever did not decides without the cohort
    c.with_user("u_1") { assert c.flag("cohort", false) }
    c.with_user("u_2") do
      refute c.flag("cohort", true)
      assert c.flag("cohort-or-everyone", false)
      assert c.flag("new", false)
    end
    refute_includes warnings, "internal error"
    sleep 0.1
    assert_equal asked, @ingest.at("/v1/flags").size
  end

  def test_a_refused_key_warns_and_fita_is_asked_again_when_it_was_down
    @ingest.status["/v1/flags/rules"] = 401
    c = start(flags_interval: 0.05)
    @ingest.wait_for("/v1/flags/rules")
    sleep 0.3
    assert_equal 1, @ingest.at("/v1/flags/rules").size
    assert_includes warnings, "flags: the key was rejected"
    c.close(0.5)

    @ingest.status["/v1/flags/rules"] = 500
    c = start(flags_interval: 0.05)
    @ingest.wait_for("/v1/flags/rules", 2)
    @ingest.status.delete("/v1/flags/rules")
    @ingest.rules = [toggle("new", [EVERYONE])]
    # the second attempt comes after 1 s
    assert c.ready(3)
    assert c.flag("new", false)
  end
end

class AnalyticsTest < ClientTest
  def test_track_and_identify_leave_with_the_person_of_the_request
    c = start
    c.with_user("u_9") do
      c.identify("u_9", email: "ana@example.com", company: "Shop X", name: "Ana")
      c.track("purchased", { "revenue" => 129.9, "order" => 88_231 })
    end
    c.track("no-user", plan: "pro")
    c.track("")
    c.flush(2)
    identify, bought, anonymous = @ingest.items("/v1/events")
    assert_equal "identify", identify["type"]
    assert_equal({ "email" => "ana@example.com", "company" => "Shop X" }, identify["traits"])
    assert_equal "u_9", identify["person_id"]
    assert_equal "event", bought["type"]
    assert_equal "purchased", bought["name"]
    assert_equal({ "revenue" => 129.9, "order" => 88_231 }, bought["properties"])
    assert_equal "u_9", bought["visitor_id"]
    assert_equal "server", bought["session_id"]
    assert_equal "production", bought["env"]
    assert_equal "server", anonymous["visitor_id"]
    assert_equal({ "plan" => "pro" }, anonymous["properties"])
    refute anonymous.key?("person_id")
  end
end

class DoesNotGetInTheWayTest < ClientTest
  def test_without_a_key_it_does_not_start_warns_once_and_calls_do_nothing
    @client = Fita::Client.new(stderr: @stderr)
    2.times { @client.init(logger: false, flush_on_exit: false, capture_uncaught: false) }
    @client.info("nothing")
    assert_nil @client.capture_error(ArgumentError.new("x"))
    refute @client.flag("x", false)
    refute @client.ready(0.1)
    assert @client.flush(0.1)
    assert_equal 1, warnings.scan("no key").size
    assert_empty @ingest.at("/v1/logs")
  end

  def test_the_api_key_does_not_send
    c = start(key: "fita_br_api_test1234567890")
    assert_includes warnings, "the public API key does not send data"
    c.info("nothing")
    c.flush(0.2)
    assert_empty @ingest.at("/v1/logs")
  end

  def test_refuses_http_host_outside_the_machine
    c = start(host: "http://collector.example")
    assert_includes warnings, "the host must use HTTPS"
    c.info("nothing")
    assert_empty @ingest.at("/v1/logs")
  end

  def test_warns_when_the_public_key_is_used_on_the_server
    start(key: "fita_br_pub_test1234567890")
    assert_includes warnings, "use the secret key"
  end

  class Weird
    def to_s
      raise "do not read me"
    end
  end

  # An app object that raises on everything it is asked (a broken proxy).
  class Hostile < BasicObject
    def method_missing(name, *) = ::Kernel.raise("do not read me: #{name}")
    def respond_to_missing?(*) = true
  end

  # A `to_s` that does not return text.
  class Blank
    def to_s = nil
  end

  def test_an_object_that_raises_when_read_never_raises_in_the_app_nor_takes_the_rest_away
    c = start
    bad = Hostile.new
    c.info(bad)
    c.info("fields", bad)
    c.info("field", "x" => bad, "order" => 7)
    c.info("field name", { "order" => 8 }.compare_by_identity.tap { |h| h[Weird.new] = 1 })
    refute_nil c.capture_error(bad)
    refute_nil c.capture_error(RuntimeError.new("with a field"), "x" => bad, "order" => 9)
    c.track(bad)
    c.track("purchased", "x" => bad, "order" => 10)
    c.identify(bad, bad, email: bad)
    c.identify("u_1", email: bad, company: "Shop X")
    c.metric(bad, 1)
    c.metric("no-number", bad)
    c.metric("queue", 1, bad)
    assert_equal 1, c.with_user(bad) { 1 }
    assert_equal 2, c.with_user(Blank.new) { 2 }
    assert_nil c.capture_unhandled(bad, mechanism: "rack")
    # the rules may have arrived by now
    assert_includes [true, false], c.ready(bad)
    refute_includes warnings, "internal error"
    # a flag name that cannot be read answers the fallback
    assert_equal "a", c.variant(bad, "a")

    assert c.flush(bad)
    refute c.flush(Complex(1, 2))
    logs = @ingest.items("/v1/logs")
    assert_equal ["<DoesNotGetInTheWayTest::Hostile>", "fields", "field", "field name"], logs.map { |l| l["message"] }
    assert_equal ["<DoesNotGetInTheWayTest::Hostile>", 7], logs[2].values_at("x", "order")
    assert_equal 8, logs[3]["order"]
    # errors go several at a time: the order they arrive in is not the order they were sent
    assert_includes @ingest.events.map { |e| e["extra"] }, { "x" => "<DoesNotGetInTheWayTest::Hostile>", "order" => 9 }
    bought = @ingest.items("/v1/events").find { |e| e["name"] == "purchased" }
    assert_equal({ "x" => "<DoesNotGetInTheWayTest::Hostile>", "order" => 10 }, bought["properties"])
    identified, = @ingest.items("/v1/events").select { |e| e["type"] == "identify" }
    assert_equal "Shop X", identified["traits"]["company"]
  end

  # An error that raises on everything read from it.
  class BrokenError < StandardError
    def message = raise("message")
    def cause = raise("cause")
    def backtrace_locations = raise("stack")
  end

  def test_an_error_that_cannot_be_read_still_goes_with_its_class
    c = start
    refute_nil c.capture_error(BrokenError.new)
    # frozen, the error does not keep the mark that it was already sent, and goes anyway
    refute_nil c.capture_error(RuntimeError.new("frozen").freeze)
    c.flush(2)
    @ingest.wait_for("/api/1/envelope/", 2)
    assert_equal [["DoesNotGetInTheWayTest::BrokenError", "<DoesNotGetInTheWayTest::BrokenError>"], %w[RuntimeError frozen]],
                 @ingest.events.map { |e| e["exception"]["values"].last.values_at("type", "value") }.sort
  end

  # A stderr the app has already closed.
  class ClosedStderr
    def write(*) = raise(IOError, "closed stream")
  end

  def test_a_closed_stderr_does_not_reach_the_app
    @client = Fita::Client.new(stderr: ClosedStderr.new)
    assert_nil @client.init(servce: "x")
  end

  def test_a_call_from_inside_another_does_not_loop
    calls = 0
    c = nil
    c = start(before_send: lambda { |item|
      calls += 1
      c.info("from inside before_send")
      item
    })
    c.info("from outside")
    c.flush(2)
    assert_equal 1, calls
    assert_equal ["from outside"], @ingest.items("/v1/logs").map { |l| l["message"] }
  end

  def test_strange_input_and_raising_before_send_break_nothing
    loop_hash = {}
    loop_hash["me"] = loop_hash
    c = start(before_send: ->(_item) { raise "I broke" })
    c.info(Weird.new, { "x" => Weird.new, "loop" => loop_hash, "basic" => BasicObject.new, 3 => "number",
                        "binary" => "\xFF\xFEok".b, "nan" => Float::NAN })
    c.info("ok", nil)
    c.capture_error(Weird.new)
    c.track(nil)
    c.identify(nil)
    refute c.flag(nil, false)
    c.with_user(Weird.new) { c.info("inside") }
    c.init(made_up_option: 1)
    c.flush(2)
    logs = @ingest.items("/v1/logs")
    assert_equal "<DoesNotGetInTheWayTest::Weird>", logs[0]["message"]
    assert_equal({ "me" => "[circular]" }, logs[0]["loop"])
    assert_equal "<DoesNotGetInTheWayTest::Weird>", logs[0]["x"]
    assert_equal "<BasicObject>", logs[0]["basic"]
    assert_equal "number", logs[0]["3"]
    assert_equal "\uFFFD\uFFFDok", logs[0]["binary"]
    assert_equal "NaN", logs[0]["nan"]
    assert_includes warnings, "before_send raised"
    refute_includes warnings, "internal error"
  end

  def test_unknown_option_warns
    start(servce: "x")
    assert_includes warnings, "unknown option in Fita.init, ignored: servce"
  end

  def test_refusal_warns_once_with_the_reason_and_does_not_repeat
    @ingest.status["/v1/logs"] = 401
    c = start
    c.info("a")
    c.flush(2)
    c.info("b")
    c.flush(2)
    assert_equal 2, @ingest.at("/v1/logs").size
    assert_equal 1, warnings.scan("the key was rejected").size
  end

  def test_each_refusal_says_what_to_do
    @ingest.status.merge!("/v1/events" => 403, "/api/1/envelope/" => 413, "/v1/metrics" => 302)
    c = start(metrics: "app")
    c.track("x")
    c.capture_error("x")
    c.metric("x", 1)
    # what was rejected leaves the queue: the flush finished
    assert c.flush(2)
    assert_includes warnings, "events: rejected (forced): the plan does not include the product"
    assert_includes warnings, "errors: rejected (413 forced)"
    assert_includes warnings, "metrics: rejected (302 redirect)"
  end

  def test_retries_when_fita_is_down
    @ingest.status["/v1/logs"] = 503
    c = start
    c.info("a")
    @ingest.wait_for("/v1/logs", 1)
    @ingest.status.delete("/v1/logs")
    assert c.flush(3)
    assert_equal ["a"], @ingest.items("/v1/logs").select { |x| x.is_a?(Hash) && x["message"] }.map { |x| x["message"] }.last(1)
  end

  def test_in_development_it_writes_to_stderr_and_sends_nothing
    c = start(env: "development")
    c.info("local only", order: 1)
    refute c.ready(0.1)
    c.flush(0.2)
    assert_includes warnings, "(development, not sent) log"
    assert_empty @ingest.at("/v1/logs")
    assert_empty @ingest.at("/v1/flags/rules")
  end

  def test_the_environment_variable_wins_over_the_code
    ENV["FITA_SERVICE"] = "from-env"
    ENV["FITA_RELEASE"] = "r9"
    ENV["FITA_ENV"] = "staging"
    ENV["FITA_LOG_LEVEL"] = "error"
    c = start(service: "from-code", release: "r1", env: "production")
    c.warn("does not pass")
    c.error("passes")
    c.flush(2)
    log, = @ingest.items("/v1/logs")
    assert_equal %w[from-env r9 staging], log.values_at("service", "release", "env")
  end

  def test_the_key_and_host_come_from_the_environment
    ENV["FITA_KEY"] = KEY
    ENV["FITA_HOST"] = @ingest.url
    @client = Fita::Client.new(stderr: @stderr)
    @client.init(key: "fita_br_sec_other12345678", host: "https://wrong.example", logger: false,
                 flush_on_exit: false, capture_uncaught: false)
    @client.info("arrived")
    @client.flush(2)
    assert_equal "Bearer #{KEY}", @ingest.wait_for("/v1/logs").first.headers["authorization"]
  end

  def test_fita_enabled_false_turns_everything_off
    ENV["FITA_ENABLED"] = "false"
    c = start
    c.info("nothing")
    c.flush(0.2)
    assert_empty @ingest.at("/v1/logs")
  end

  def test_after_close_nothing_leaves
    c = start
    assert c.close(1)
    c.info("afterwards")
    c.capture_error(ArgumentError.new("afterwards"))
    c.track("afterwards")
    sleep 0.2
    assert_empty @ingest.at("/v1/logs")
    assert_empty @ingest.at("/api/1/envelope/")
  end

  def test_a_full_queue_drops_the_lowest_level_first
    @ingest.status["/v1/logs"] = 503
    c = start(buffer_bytes: 4000, log_level: "debug")
    20.times { |i| c.debug("debug #{i}", pad: "x" * 100) }
    c.error("the error stays", pad: "x" * 100)
    assert_includes warnings, "the logs queue is full"
    kept = c.lanes["logs"].items.map { |item| JSON.parse(item.data)["message"] }
    assert_includes kept, "the error stays"
  end

  def test_the_module_functions_never_raise
    assert_nil Fita.info("before init")
    refute Fita.flag("x", false)
    assert_equal "a", Fita.variant("x", "a")
    assert_equal 1, Fita.with_user("u") { 1 }
    assert Fita.flush(0.1)
  end
end

class TracingBridgeTest < ClientTest
  class Fake
    attr_reader :calls, :suppressed

    def initialize
      @calls = []
      @suppressed = 0
    end

    def current = ["a" * 32, "b" * 16]
    def on_flag(name, variant) = @calls << [:flag, [name, variant]]
    def on_user(id) = @calls << [:user, id]
    def on_error(error) = @calls << [:error, error.message]
    def flush = @calls << [:flush, nil]

    def suppress
      @suppressed += 1
      yield
    end
  end

  def setup
    super
    @fake = Fake.new
    Fita::Bridge.tracing = @fake
  end

  def teardown
    Fita::Bridge.tracing = nil
    super
  end

  def test_log_and_error_carry_the_trace_and_flag_person_and_error_go_to_the_span
    @ingest.rules = [toggle("new", [EVERYONE])]
    c = start
    c.ready(3)
    c.with_user("u_1") do
      c.flag("new", false)
      c.info("inside")
      c.capture_error(RuntimeError.new("crashed"))
    end
    c.flush(2)
    log, = @ingest.items("/v1/logs")
    assert_equal ["a" * 32, "b" * 16], log.values_at("trace_id", "span_id")
    @ingest.wait_for("/api/1/envelope/")
    assert_equal({ "trace_id" => "a" * 32, "span_id" => "b" * 16 }, @ingest.events.first["contexts"]["trace"])
    assert_includes @fake.calls, [:user, "u_1"]
    assert_includes @fake.calls, [:flag, %w[new on]]
    assert_includes @fake.calls, [:error, "crashed"]
    assert_includes @fake.calls, [:flush, nil]
  end

  def test_every_sdk_send_runs_outside_tracing
    c = start
    c.ready(3)
    c.info("x")
    c.flush(2)
    # the rules and the logs: every request went through suppress
    assert_operator @fake.suppressed, :>=, 2
  end

  def test_the_sink_sends_clean_spans_to_v1_traces
    # an explicit version: without it, the version comes from the environment (GITHUB_SHA, on CI)
    c = start(release: "v1")
    sink = Fita::Bridge.sink
    assert_equal({ "url.query" => "token=[redacted]&id=1", "senha" => "[redacted]", "ok" => 1 },
                 sink.clean({ "url.query" => "token=abc&id=1", "senha" => "x", "ok" => 1 }))
    assert_equal({ "service" => "checkout", "env" => "production", "release" => "v1" }, sink.resource)
    sink.send_spans({ "resource" => { "attributes" => [] }, "scopeSpans" => [] })
    c.close(2)
    req, = @ingest.wait_for("/v1/traces")
    assert_equal({ "resourceSpans" => [{ "resource" => { "attributes" => [] }, "scopeSpans" => [] }] }, req.json)
    assert_equal "Bearer #{KEY}", req.headers["authorization"]
    assert_nil Fita::Bridge.sink
  end

  class Broken < BasicObject
    def method_missing(*)
      ::Kernel.raise "defect in the trace"
    end

    def respond_to_missing?(*) = true
  end

  def test_a_defect_in_the_tracing_package_does_not_reach_the_app
    Fita::Bridge.tracing = Broken.new
    c = start
    c.with_user("u_1") do
      c.flag("x", false)
      c.info("carries on")
      c.capture_error(ArgumentError.new("e"))
    end
    c.flush(2)
    assert_equal ["carries on"], @ingest.items("/v1/logs").map { |l| l["message"] }
    refute_includes warnings, "internal error"
  end
end

class PackageTest < Minitest::Test
  ROOT = File.expand_path("..", __dir__)

  def test_the_code_version_is_the_gemspec_one
    spec = Gem::Specification.load(File.join(ROOT, "fita-sh.gemspec"))
    assert_equal "0.2.0", spec.version.to_s
    assert_equal Fita::VERSION, spec.version.to_s
    assert_empty spec.runtime_dependencies
  end

  # Only what comes with Ruby itself and does not become a dependency: the "default" gems. The "bundled" ones (such as
  # `logger` on Ruby 4 and `base64` on 3.4) count as dependencies, and are left out.
  DEFAULT_LIBS = %w[json socket strscan uri net/http zlib digest rbconfig time etc].freeze

  # The integration that only loads when the app already has the library, and asks for the app's.
  INTEGRATIONS = { "semantic_logger.rb" => %w[semantic_logger] }.freeze

  def test_the_gem_only_requires_default_libraries
    Dir[File.join(ROOT, "lib/fita.rb"), File.join(ROOT, "lib/fita/*.rb")].each do |path|
      allowed = DEFAULT_LIBS + INTEGRATIONS.fetch(File.basename(path), [])
      File.foreach(path) do |line|
        next unless (m = line.match(/^\s*require\s+["']([^"']+)["']/))

        assert_includes allowed, m[1], "#{File.basename(path)}: #{line.strip}"
      end
    end
    # and none of them loads with the gem
    loaded = File.read(File.join(ROOT, "lib/fita.rb")).scan(%r{require_relative "fita/([a-z_]+)"}).flatten
    INTEGRATIONS.each_key { |file| refute_includes loaded, File.basename(file, ".rb") }
  end

  def test_the_gem_does_not_load_logger_nor_opentelemetry
    out = IO.popen([RbConfig.ruby, "--disable-gems", "-I", File.join(ROOT, "lib"), "-e",
                    'require "fita"; Fita.init; print defined?(::Logger).inspect, " ", defined?(::OpenTelemetry).inspect'],
                   err: File::NULL, &:read)
    assert_equal "nil nil", out
  end
end

# The ids of traces and errors are random hexadecimals, and sometimes they have a CPF or a card number in the middle. Here
# they are fixed: 52998224725 is a valid CPF, and 4111111111111111 passes Luhn. A span_id made only of digits is the case
# where the rule for text (the number does not touch a letter) is not enough.
class IdsTest < ClientTest
  TRACE_ID = "abcdef52998224725abcdefabcdefabc"
  SPAN_ID = "4111111111111111"
  EVENT_ID = "fedcba52998224725fedcbafedcbafed"

  # the event_id, fixed while the test runs
  module FixedEventId
    class << self
      attr_accessor :on
    end

    def event_id = FixedEventId.on ? EVENT_ID : super
  end
  Fita::Errors.singleton_class.prepend(FixedEventId)

  class FixedTrace
    def current = [TRACE_ID, SPAN_ID]
    def on_flag(*) = nil
    def on_user(*) = nil
    def on_error(*) = nil
    def flush = nil
    def suppress = yield
  end

  def setup
    super
    Fita::Bridge.tracing = FixedTrace.new
    FixedEventId.on = true
  end

  def teardown
    FixedEventId.on = false
    Fita::Bridge.tracing = nil
    super
  end

  def test_the_trace_and_event_ids_go_intact_and_the_same_numbers_in_text_stay_hidden
    c = start
    c.info("with the trace", note: "the same number in the text: #{TRACE_ID} and #{SPAN_ID}")
    ident = c.capture_error(RuntimeError.new("with the trace"))
    c.flush(2)
    log, = @ingest.items("/v1/logs")
    assert_equal [TRACE_ID, SPAN_ID], log.values_at("trace_id", "span_id")
    # in the text, the hexadecimal stays (the number touches a letter), and the card number on its own does not
    assert_equal "the same number in the text: #{TRACE_ID} and [redacted]", log["note"]
    assert_equal EVENT_ID, ident
    @ingest.wait_for("/api/1/envelope/")
    event = @ingest.events.first
    assert_equal EVENT_ID, event["event_id"]
    assert_equal({ "trace_id" => TRACE_ID, "span_id" => SPAN_ID }, event["contexts"]["trace"])
  end

  def test_what_is_not_an_id_in_the_id_field_is_still_redacted
    before_send = lambda do |item|
      item[:data]["trace_id"] = "cpf 529.982.247-25" if item[:type] == "log"
      item[:data]["span_id"] = "52998224725" if item[:type] == "log"
      item
    end
    c = start(before_send: before_send)
    c.info("replaced by the app")
    c.flush(2)
    log, = @ingest.items("/v1/logs")
    assert_equal ["cpf [redacted]", "[redacted]"], log.values_at("trace_id", "span_id")
  end
end
