# frozen_string_literal: true

require_relative "test_helper"
require_relative "contract_test"
require_relative "cost"

# What a driver writes in a text and never leaves the app (`contract/driver_text.json`): the rule, from the file itself, and
# each way a text has out of the app.
class DriverTextContractTest < Minitest::Test
  DRIVER = Contract.read("driver_text.json")
  # no option lets it through
  POLICY = Fita::Redact.make_policy({ "patterns" => false, "allow" => ["password"] })

  def test_the_file_has_real_cases
    assert_operator DRIVER["passwords"].size, :>, 10
    assert_operator DRIVER["rows"].size, :>, 20
    assert_operator DRIVER["statements"].size, :>, 20
    assert_operator DRIVER["query_logs"].size, :>, 40
    assert_operator DRIVER["query_loggers"].size, :>, 10
    assert_operator DRIVER["items"].size, :>, 5
  end

  %w[passwords rows statements].each do |kind|
    Contract.cases(self, kind, DRIVER[kind], ->(c) { c["name"] }) do |t, c|
      t.assert_equal c["expected"], Fita::Redact.redact_text(c["input"], POLICY), c["name"]
      t.assert_equal c["expected"], Fita::Redact.redact_text(c["expected"], POLICY), c["name"]
      # in a text with accents, a byte is not a character
      t.assert_equal "ação: #{c["expected"]}", Fita::Redact.redact_text("ação: #{c["input"]}", POLICY)
    end
  end

  # the last one is a name that would be read again after each sentence
  costs = [*DRIVER["cost"], { "name" => "a long name", **%w[input expected].to_h { |k| [k, [["$1Unknown expression ", 1500]]] } }]
  Contract.cases(self, "cost", costs, ->(c) { c["name"] }) do |t, c|
    t.assert_equal Cost.build(c["expected"]), Fita::Redact.redact_text(Cost.build(c["input"]), POLICY)
    rule = DRIVER["cost_growth"]
    t.assert_operator Cost.growth(c["input"], rule) { |text| Fita::Redact.redact_text(text, POLICY) }, :<=, rule["max_ratio"]
  end

  # a secret whose digits are between dashes: nothing of it stays when the statement's rule takes the numbers
  JOINED = "ab-4932-notasecret-77-x"
  ["Bearer VALUE", "eyJab-41-x.eyJab-41-y.z-41-notasecret", "{token: VALUE}", "[token] => VALUE"].each_with_index do |form, at|
    define_method(:"test_a_token_in_a_statement_goes_whole_#{at}") do
      assert_whole "select * from t where a = #{form.sub("VALUE", JOINED)}"
    end
  end

  def test_a_secret_with_no_quotes_in_a_statement_goes_whole
    ["api_key: ", "token = ", "token : ", "token=", "`token` = ", "\"token\" = ", "[token] = ", "t.token != ", "token <> "].each do |name|
      assert_whole "select * from t where #{name}#{JOINED} and b = 1"
    end
    kept = "select * from t where token = [redacted] and a_b = [redacted]-x and key = $1"
    assert_equal kept, Fita::Redact.redact_text(kept, Fita::Redact.make_policy)
    prose = "the token: expired-yesterday"
    assert_equal prose, Fita::Redact.redact_text(prose, Fita::Redact.make_policy)
  end

  def test_a_list_under_a_secret_name_goes_whole
    said = %q(syntax error at or near "{"token":["notasecret','8S-4932']}")
    refute_includes Fita::Redact.redact_text(said, Fita::Redact.make_policy), "notasecret"
  end

  def test_a_step_follows_the_names_of_the_app
    text = "select * from t where badge = ab-4932-notasecret-77-x"
    assert_includes Fita::Trail.short(text), "notasecret"
    refute_includes Fita::Trail.short(text, nil, Fita::Redact.make_policy(["badge"])), "notasecret"
  end

  def test_what_closes_around_a_secret_stays
    [["({token: ", "})"], ["[token = ", "]"]].each do |before, after|
      hidden = Fita::Redact.redact_text("insert into t values #{before}#{JOINED}#{after}", Fita::Redact.make_policy)
      assert_equal "insert into t values #{before}[redacted]#{after}", hidden
    end
  end

  def test_the_line_after_a_name_in_brackets_goes
    text = "select * from t where a = [token] => #{JOINED} and b = 1"
    assert_equal "select * from t where a = [token] => [redacted]", Fita::Redact.redact_text(text, Fita::Redact.make_policy)
  end

  def assert_whole(text)
    policy = Fita::Redact.make_policy
    [nil, "gorm"].each do |logger|
      log = { "message" => text, "logger" => logger }.compact
      refute_includes Fita::Redact.redact_item("log", log, policy)["message"], "notasecret"
      refute_includes Fita::Redact.redact_text(Fita::Trail.short(text, logger), policy), "notasecret"
    end
    item = { "message" => "x", "sql" => "select * from t where a = 1", "where" => text[/(?<=where ).*/] }
    refute_includes Fita::Redact.redact_item("log", item, policy)["where"], "notasecret"
  end

  { "secrets with nothing hidden" => "token=", "words" => "token = a-b ", "hidden ones" => "select token = 8-1-x " }.each do |name, piece|
    define_method(:"test_the_cost_of_#{name.tr(" ", "_")}_grows_with_the_text") do
      policy = Fita::Redact.make_policy
      rule = DRIVER["cost_growth"]
      assert_operator Cost.growth([[piece, 1500]], rule) { |text| Fita::Redact.redact_text(text, policy) }, :<=, rule["max_ratio"]
    end
  end

  # the measure itself: each `ab` looks for an end that isn't there
  def test_a_quadratic_rule_fails_the_measure
    rule = DRIVER["cost_growth"]
    slow = Cost.growth([["ab", 8000]], rule) do |text|
      at = -1
      text.byteindex(/[yz]/, at) while (at = text.byteindex("ab", at + 1))
    end
    assert_operator slow, :>, rule["max_ratio"]
    assert_operator Cost.growth([["ab", 8000]], rule) { |text| text.scan("ab") }, :<=, rule["max_ratio"]
  end

  Contract.cases(self, "query_logs", DRIVER["query_logs"], ->(c) { c["name"] }) do |t, c|
    logger = c.slice("logger")
    hide = ->(message) { Fita::Redact.redact_item("log", { **logger, "message" => message }, POLICY)["message"] }
    t.assert_equal c["expected"], hide.call(c["input"])
    t.assert_equal c["expected"], hide.call(c["expected"])
    t.assert_equal c["expected"], Fita::Redact.redact_text(c["input"], POLICY) if logger.empty?
  end

  Contract.cases(self, "items", DRIVER["items"], ->(c) { c["name"] }) do |t, c|
    t.assert_equal c["expected"], Fita::Redact.redact_item(c["type"], c["input"], POLICY)
    t.assert_equal c["expected"], Fita::Redact.redact_item(c["type"], c["expected"], POLICY)
  end

  def test_the_loggers_of_the_queries
    DRIVER["query_loggers"].each do |name|
      [name, "#{name}.x", "#{name}:x"].each { |logger| assert Fita::QueryLog.logger?(logger), logger }
      refute Fita::QueryLog.logger?("#{name}x")
    end
    refute Fita::QueryLog.logger?(nil)
  end

  def test_a_step_of_the_trail_from_the_logger_of_the_queries
    trail = Fita::Trail.new
    trail.log("debug", "('ana', 41)", "activerecord")
    trail.log("debug", "('ana', 41)", "app")
    trail.log("debug", "('ana', 41)")
    assert_equal ["([redacted])", "('ana', 41)", "('ana', 41)"], trail.values.map { |step| step["message"] }
  end

  Contract.cases(self, "steps", DRIVER["steps"], ->(c) { c["name"] }) do |t, c|
    trail = Fita::Trail.new
    trail.log("info", c["input"])
    t.assert_equal [c["expected"]], trail.values.map { |step| step["message"] }
  end

  def test_a_piece_of_the_query_that_starts_with_an_accent
    assert_equal " at or near \"[redacted]\"", Fita::Redact.redact_text(" at or near \"é'ana\"", POLICY)
  end

  # what the sqlite3 gem raises, in each way Ruby writes an error
  def test_the_statement_after_the_message_of_sqlite3
    # its `unrecognized token: "…"` looks like a field with a secret
    policy = Fita::Redact.make_policy({ "patterns" => false, "allow" => ["token"] })
    messages = [
      "near \"'ana@example.com'\": syntax error:\nselect * from t whre 'ana@example.com'\n                     ^",
      "unrecognized token: \"'ana@example.com\":\nselect 'ana@example.com\n       ^",
      "no such table: nope:\nselect 1 from nope where e = 'ana@example.com'"
    ]
    messages.each do |said|
      error = ArgumentError.new(said)
      written = [false, true].map { |highlight| error.full_message(highlight: highlight) }
      [said, error.inspect, *written, *written.map(&:inspect), *written.map(&:to_json)].each do |text|
        hidden = Fita::Redact.redact_text(text, policy)
        refute_includes hidden, "ana@example.com"
        assert_includes hidden, "select "
      end
    end
  end

  # the spaces a text may have around a secret, and two that only some languages take for a space
  def test_unusual_spaces_around_a_secret
    spaces = [0xa0, 0xfeff, 0x1680, *0x2000..0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000].map { |c| [c].pack("U") }
    [
      "token=password", "https://x.example/?a=1&token=password", "{token: \"password\"}",
      "postgres://shop:password@db.example/x"
    ].each do |text|
      spaces.each do |space|
        written = "#{space}#{text}#{space}x"
        refute_includes Fita::Redact.redact_text(written, Fita::Redact.make_policy(nil)), "password", written.inspect
      end
      # they are part of the value
      ["\u0085", "\u001c"].each do |space|
        hidden = Fita::Redact.redact_text(text.sub("password", "pass#{space}word"), Fita::Redact.make_policy(nil))
        refute_includes hidden, "word"
      end
    end
  end

  # what is looked for has a sign, or it would not be looked for at all
  def test_each_text_to_look_for_has_a_sign
    starts = Fita::StatementText::WRITTEN.map(&:first) + [Fita::StatementText::DASH, "://", "[", "\n", "\\n"]
    Fita::DriverText::SENTENCES.each do |sign, sentences|
      starts.concat(sentences.map { |s| [s.start, s.middle, s.quote, (sign if sign.size == 1)].join })
    end
    starts.each { |start| assert Fita::DriverText.signed?(start), start }
  end

  def test_the_filter_mongodb_repeats
    start = "error processing query: ns=lab.usersTree: "
    finish = "Sort: {}\nProj: {}\n planner returned error :: caused by :: hint provided does not correspond to an index"
    said = "#{start}$and\n    email $eq \"ana@example.com\"\n    n $gt 98765\n#{finish}"
    clean = "#{start}[redacted]\n#{finish}"
    assert_equal clean, Fita::Redact.redact_text(said, POLICY)
    assert_equal clean.inspect, Fita::Redact.redact_text(said.inspect, POLICY)
    assert_equal "#{start}[redacted]", Fita::Redact.redact_text(said[0, 80], POLICY)
  end

  # `full_message` starts each line with a colour, for a terminal
  def test_the_lines_of_postgres_with_colours
    error = ArgumentError.new("ERROR:  syntax error\nLINE 1: select 'ana@example.com' whre\n   ^")
    text = error.full_message(highlight: true)
    [text, text.inspect, text.to_json].each do |written|
      hidden = Fita::Redact.redact_text(written, POLICY)
      assert_includes hidden, "LINE 1: [redacted]"
      refute_includes hidden, "ana@example.com"
    end
    # the colours of any other text stay
    line = "\e[1m\e[36mOrder Load (0.1ms)\e[0m"
    assert_equal line, Fita::Redact.redact_text(line, POLICY)
  end

  def test_the_columns_of_a_key_go_up_to_1000_characters_with_accents_too
    name = "ã" * 980
    assert_equal " (#{name})=([redacted]) x", Fita::Redact.redact_text(" (#{name})=(ana) x", POLICY)
    far = " (#{"ã" * 1000})=(ana) x"
    assert_equal far, Fita::Redact.redact_text(far, POLICY)
  end
end

class DriverTextPathsTest < ClientTest
  ADDRESS = "postgres://shop:password@db.example:5432/shop"
  CLEAN_ADDRESS = "postgres://shop:[redacted]@db.example:5432/shop"
  ROW = "duplicate key \"users_email_key\"\nDETAIL:  Key (email)=(ana@example.com) already exists."
  CLEAN_ROW = "duplicate key \"users_email_key\"\nDETAIL:  Key (email)=([redacted]) already exists."
  TEXT = "#{ADDRESS} said #{ROW}".freeze
  CLEAN = "#{CLEAN_ADDRESS} said #{CLEAN_ROW}".freeze

  def start = super(redact: { patterns: false, allow: ["password"] })

  def assert_nothing_left
    sent = %w[/api/1/envelope/ /v1/logs].flat_map { |path| @ingest.at(path).map(&:body) }.join
    refute_empty sent
    refute_includes sent, "ana@example.com"
    refute_includes sent, "shop:pass"
  end

  def test_a_log_its_fields_and_their_names
    c = start
    c.info(TEXT, { "note" => TEXT, "nested" => { "list" => [TEXT] }, ROW => 1 })
    c.flush(3)
    log, = @ingest.items("/v1/logs")
    assert_equal [CLEAN, CLEAN, { "list" => [CLEAN] }, 1], log.values_at("message", "note", "nested", CLEAN_ROW)
    assert_nothing_left
  end

  def test_the_inspect_of_an_error
    c = start
    error = RuntimeError.new("no column \"e\"\nLINE 1: select * from users whre e = 'ana@example.com'\n        ^")
    c.error("failed: #{error.inspect}", note: error.inspect)
    c.flush(3)
    log, = @ingest.items("/v1/logs")
    assert_operator log["message"], :end_with?, "\\nLINE 1: [redacted]"
    assert_operator log["note"], :end_with?, "\\nLINE 1: [redacted]"
    assert_nothing_left
  end

  def failure
    raise ArgumentError, TEXT
  rescue ArgumentError
    begin
      raise "no: #{TEXT}"
    rescue RuntimeError => e
      e
    end
  end

  def test_an_error_its_cause_and_the_steps_before_it
    c = start
    error = failure
    c.with_user("7") do
      c.info(TEXT)
      c.info("failed\nDETAIL:  Token \"ana@example.com\" is invalid.")
      # the cut of a step takes the end of the address away
      c.info("#{"x" * 277} #{ADDRESS}")
      c.error("failed", error)
      c.capture_error(error)
    end
    c.flush(3)
    event, = @ingest.events
    assert_equal [CLEAN, "no: #{CLEAN}"], event["exception"]["values"].map { |v| v["value"] }
    steps = event["breadcrumbs"]["values"].map { |step| step["message"] }
    assert_equal [CLEAN.split.join(" "), "failed DETAIL: [redacted]", "#{"x" * 277} postgres://shop:[reda…"], steps.first(3)
    log = @ingest.items("/v1/logs").last["error"]
    assert_equal ["no: #{CLEAN}", CLEAN], [log["message"], log["cause"]["message"]]
    assert_includes log["stack"], CLEAN
    assert_nothing_left
  end
end
