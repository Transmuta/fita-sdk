# frozen_string_literal: true

require_relative "contract_test"
require "logger"

# The contract's files on what a server SDK does, read from the files themselves: who the user is, the device, the shape of
# the flag rules, what is left out of traces and metrics, the lines in JSON, the burst cap, the steps, the errors ignored
# and their details, the targets and the heartbeats.
class ServerContractTest < ClientTest
  FLAG_RULES, PERSON, DEVICES, ROUTINE, STATIC, TARGETS, LINES, BURST, CRUMBS, IGNORE, DETAILS, HEARTBEATS, SENDING =
    %w[flag_rules person devices routine static-assets targets log-lines burst breadcrumbs ignore_errors error_details
       heartbeats sending].map { |name| Contract.read("#{name}.json") }

  def self.each_case(prefix, items, &) = Contract.cases(self, prefix, items, ->(c) { c["name"] || c["note"] || c.to_s }, &)

  def self.patterns(list) = (list || []).map { |p| p.is_a?(Hash) ? Regexp.new(p["regex"]) : p }

  # ----- flags and the user -----

  each_case("flag_rules", FLAG_RULES["cases"]) do |t, c|
    kept = Fita::FlagRules.read(c["body"])
    expected = c["expected"]["keys"]
    expected.nil? ? t.assert_nil(kept) : t.assert_equal(expected, kept.map { |f| f["key"] })
  end

  def test_rules_in_another_shape_keep_the_last_ones_without_the_etag_and_warn_once
    @ingest.rules = [toggle("new", [EVERYONE])]
    c = start
    assert c.ready(3)
    rules = c.instance_variable_get(:@flags)
    body = JSON.generate({ "schema" => 2, "flags" => [] })
    2.times do
      refute rules.__send__(:accept?, body, '"v2"')
    end
    assert c.flag("new", false)
    assert_equal '"v1"', rules.instance_variable_get(:@etag)
    assert_equal 1, warnings.scan("in a shape this SDK does not know").size
  end

  each_case("context", PERSON["contexts"]) do |t, c|
    id = Fita::Person.id_text(c["id"])
    user = id.empty? ? nil : Fita::Person.read(c["traits"]).merge("id" => id)
    t.assert_equal c["expected"], Fita::Person.context_of(user, c["request_device"])
  end

  each_case("id", PERSON["ids"]) { |t, c| t.assert_equal c["expected"].to_s, Fita::Person.id_text(c["id"]) }

  each_case("kept", PERSON["kept"]) do |t, c|
    client = t.start(keep_properties: c["keep_properties"])
    client.identify("u1", c["traits"])
    client.flush(3)
    t.assert_equal c["expected"], t.ingest.items("/v1/events").first["traits"]
  end

  each_case("device", DEVICES["cases"]) { |t, c| c["expected"].nil? ? t.assert_nil(Fita::Device.of(c["user_agent"])) : t.assert_equal(c["expected"], Fita::Device.of(c["user_agent"])) }

  # ----- what is left out -----

  def test_the_default_paths
    assert_equal ROUTINE["default_paths"], Fita::Routine::DEFAULT_PATHS
  end

  each_case("routine", ROUTINE["cases"]) do |t, c|
    list = Fita::Routine.paths(c["extra"] || [], c["routine"] == true)
    t.assert_equal c["expected"], Fita::Routine.new(list, false).ignored?("GET", c["path"]), c["path"]
  end

  each_case("routine_env", ROUTINE["env"]) { |t, c| t.assert_equal c["expected"], Fita::Routine.read_list(c["value"]) }

  each_case("static", STATIC["cases"]) do |t, c|
    t.assert_equal c["expected"], Fita::Routine.new([], c["ignore_static_assets"] != false).ignored?(c["method"], c["path"])
  end

  def test_the_lists_of_static_files
    STATIC["extensions"].each { |ext| assert Fita::Routine.static?("GET", "/a.#{ext.delete_prefix(".")}"), ext }
    assert_equal STATIC["metadata_paths"], Fita::Routine::METADATA
    assert_equal STATIC["build_folders"], Fita::Routine::BUILD_FOLDERS
    assert_equal STATIC["build_files"], Fita::Routine::BUILD_FILES
  end

  each_case("static_env", STATIC["env"]) do |t, c|
    got = Fita::Options.switch(c["value"])
    c["expected"].nil? ? t.assert_nil(got) : t.assert_equal(c["expected"], got)
  end

  # ----- outgoing calls -----

  each_case("target", TARGETS["cases"]) do |t, c|
    targets = Fita::Targets.read(patterns(c["targets"])) { |message| t.flunk(message) }
    t.assert_equal c["expected"], Fita::Targets.include?(c["url"], targets)
  end

  each_case("target_env", TARGETS["env"]) do |t, c|
    ENV["FITA_TRACE_PROPAGATION_TARGETS"] = c["env"] if c["env"]
    client = t.start(trace_propagation_targets: c["code"])
    t.assert_equal c["expected"], client.instance_variable_get(:@config).propagation_targets
    t.assert_equal c["warns"] == true, t.warnings.include?("trace_propagation_targets must be a list")
  end

  each_case("url", CRUMBS["urls"]) do |t, c|
    t.assert_equal c["expected"], Fita::Address.clean(c["input"])
    t.assert_equal c["full"], Fita::Address.clean(c["input"], full_paths: true)
  end

  def test_the_steps_limits_and_levels
    assert_equal CRUMBS["max"], Fita::Trail::MAX
    assert_equal CRUMBS["message_max"], Fita::Trail::MESSAGE_MAX
    assert_equal CRUMBS["levels"], Fita::Trail::LEVELS
    assert_equal CRUMBS["secret_hosts"], Fita::Address::SECRET_HOSTS
    trail = Fita::Trail.new
    60.times { |i| trail.log("info", "step #{i} #{"x" * 400}") }
    assert_equal CRUMBS["max"], trail.values.size
    assert trail.values.first["message"].start_with?("step 10 ")
    assert_equal CRUMBS["message_max"], trail.values.first["message"].length
  end

  # ----- logs -----

  def test_the_names_and_the_limit_of_a_line
    assert_equal LINES["max_bytes"], Fita::LogLines::MAX_BYTES
    text = JSON.generate({ "message" => "x" * LINES["max_bytes"] })
    assert_nil Fita::LogLines.read(text, "info")
    names = LINES["names"]
    assert_equal names["message"], Fita::LogLines::MESSAGE_NAMES
    assert_equal names["level"], Fita::LogLines::LEVEL_NAMES
    assert_equal names["time"], Fita::LogLines::TIME_NAMES
    assert_equal names["levels"], Fita::LogLines::LEVELS
  end

  # Through the app's `Logger`, which is how a line gets here.
  each_case("line", LINES["cases"]) do |t, c|
    client = t.start(logger: true, log_level: "debug")
    logger = Logger.new(StringIO.new)
    logger.public_send(c["level"], c["line"])
    client.flush(3)
    log = t.ingest.items("/v1/logs").first
    expected = c["expected"]
    t.assert_equal expected.values_at("message", "level"), log.values_at("message", "level")
    t.assert_equal expected["fields"] || {}, log.except(*%w[message level service env release dt])
  end

  def test_the_default_of_the_burst
    assert_equal [BURST["default"]["max"], BURST["default"]["period_ms"] / 1000.0], Fita::Burst::DEFAULT.to_h.values
  end

  each_case("burst", BURST["cases"]) do |t, c|
    burst = Fita::Burst.new(Fita::Burst::Limits.new(c["limits"]["max"], c["limits"]["period_ms"] / 1000.0))
    kept = []
    summaries = []
    flushed = false
    flush = lambda do
      dropped = burst.drain
      summaries << { "before" => "flush", "dropped" => dropped } if dropped.positive?
      flushed = true
    end
    c["logs"].each_with_index do |at, i|
      flush.call if c["flush_at"] && !flushed && at > c["flush_at"]
      keep, dropped = burst.admit(at / 1000.0, %w[warn error].include?(c.dig("levels", i)))
      summaries << { "before" => i, "dropped" => dropped } if dropped.positive?
      kept << i if keep
    end
    flush.call if c["flush_at"] && !flushed
    t.assert_equal c["kept"], kept
    t.assert_equal c["summaries"], summaries
  end

  # ----- errors -----

  def named(type)
    Class.new(StandardError).tap { |kind| kind.define_singleton_method(:name) { type } }
  end

  each_case("ignore", IGNORE["cases"]) do |t, c|
    client = t.start(ignore_errors: patterns(c["patterns"]))
    id = client.capture_error(t.named(c["error"]["type"]).new(c["error"]["message"]))
    t.assert_equal c["ignored"], id.nil?
    client.flush(3)
    t.assert_equal c["ignored"] ? 0 : 1, t.ingest.events.size
  end

  def test_the_names_and_the_limits_of_the_details
    assert_equal DETAILS["names"].sort, Fita::ErrorDetails::NAMES.keys.sort
    assert_equal DETAILS["max_text"], Fita::ErrorDetails::MAX_TEXT
    assert_equal DETAILS["max_errors"], Fita::ErrorDetails::MAX_ERRORS
  end

  each_case("details", DETAILS["cases"]) do |t, c|
    links = c["chain"].map do |values|
      error = RuntimeError.new("x")
      values.each { |name, value| error.define_singleton_method(name) { value } }
      error
    end
    links.each_cons(2) { |error, cause| error.define_singleton_method(:cause) { cause } }
    client = t.start
    client.capture_error(links.first)
    client.flush(3)
    t.assert_equal c["expected"], t.ingest.events.first["extra"]
  end

  each_case("group", DETAILS["groups"]) do |t, c|
    group = RuntimeError.new(c["message"])
    inner = c["errors"].map { |message| RuntimeError.new(message) }
    group.define_singleton_method(:errors) { inner }
    t.assert_equal c["expected"], Fita::Errors.exception_values(group).map { |v| v["value"] }
  end

  def test_capturing_nothing_says_so
    c = start
    assert_match(/\A[0-9a-f]{32}\z/, c.capture_error(nil))
    c.flush(3)
    value = @ingest.events.first["exception"]["values"].first
    assert_equal ["Error", "#{DETAILS["nothing"]} (nil)"], value.values_at("type", "value")
  end

  def test_a_burst_of_errors_arrives_before_the_end
    assert_equal SENDING["errors_at_once"], Fita::Lanes::ERRORS_AT_ONCE
    c = start
    assert c.ready(3)
    @ingest.delay = SENDING["case"]["answer_ms"] / 1000.0
    SENDING["case"]["errors"].times { |i| c.capture_error(RuntimeError.new("burst #{i}")) }
    assert c.close(SENDING["case"]["within_ms"] / 1000.0)
    assert_equal SENDING["case"]["errors"], @ingest.events.size
  end

  # ----- heartbeats -----

  each_case("heartbeat", HEARTBEATS["cases"]) do |t, c|
    client = t.start
    args = [c["slug"], c["status"]].compact
    client.heartbeat(*args, **(c["duration_ms"] ? { duration: c["duration_ms"] / 1000.0 } : {}))
    client.flush(3)
    sent = t.ingest.at("/api/1/envelope/").map { |r| r.body.lines.map { |line| JSON.parse(line) } }
    if c["expected"].nil?
      t.assert_empty sent
      t.assert_includes t.warnings, "heartbeat needs the heartbeat's slug"
    else
      _, item, body = sent.first
      t.assert_equal({ "type" => "check_in" }, item)
      t.assert_match(/\A[0-9a-f]{32}\z/, body["check_in_id"])
      t.assert_equal c["expected"].merge("environment" => "production", "release" => "1.0.0"), body.except("check_in_id")
    end
  end
end
