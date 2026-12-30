# frozen_string_literal: true

require_relative "test_helper"
require "logger"

# The queries the ORMs and the drivers of Ruby log, as each of them writes one. What the contract asks of every language is
# in `driver_text_test.rb`.
class QueryLogTest < ClientTest
  POLICY = Fita::Redact.make_policy({ "patterns" => false })

  # what it writes and what goes
  LOGS = {
    "Rails, the parameters" => [
      %(  User Load (0.4ms)  SELECT "users".* FROM "users" WHERE "users"."email" = $1 LIMIT $2  [["email", "a]b"], ["LIMIT", 1]]),
      %(  User Load (0.4ms)  SELECT "users".* FROM "users" WHERE "users"."email" = $1 LIMIT $2  [[redacted]])
    ],
    "Rails, a statement nobody finishes" => ["   (0.2ms)  selct 'ana'", "   (0.2ms)  selct '[redacted]'"],
    "Rails, no statement at all" => ["  Setup (0.2ms)  ATTACH 'ana' AS x", "  Setup (0.2ms)  ATTACH '[redacted]' AS x"],
    "Rails, another thread" => [
      "  ASYNC User Load (0.1ms) (db time 0.4ms)  SELECT * FROM users WHERE id = 7",
      "  ASYNC User Load (0.1ms) (db time 0.4ms)  SELECT * FROM users WHERE id = [redacted]"
    ],
    "Rails, with colours and tags" => [
      "  \e[1m\e[35m (0.2ms)\e[0m  \e[1m\e[34mselct 'ana' /*app:shop*/\e[0m", "   (0.2ms)  selct '[redacted]' /*app:shop*/"
    ],
    "Rails, a number that does not fit" => [
      "70012300000000000 is out of range for ActiveModel::Type::Integer with limit 4 bytes",
      "[redacted] is out of range for ActiveModel::Type::Integer with limit 4 bytes"
    ],
    "Sequel" => [
      "(0.000062s) SELECT * FROM `t` WHERE (`email` LIKE '%ana%' ESCAPE '\\') LIMIT 5",
      "(0.000062s) SELECT * FROM `t` WHERE (`email` LIKE '[redacted]' ESCAPE '[redacted]') LIMIT [redacted]"
    ],
    "Sequel, a prepared statement" => [
      %[(0.000049s) (conn: 1336) EXECUTE by_email; {"e" => "a}na"}], "(0.000049s) (conn: 1336) EXECUTE by_email; {[redacted]}"
    ],
    "Sequel, on Postgres" => ['(0.000049s) EXECUTE by_email; ["ana"]', "(0.000049s) EXECUTE by_email; [[redacted]]"],
    "the mongo gem" => [
      'MONGODB | db.example:27017 req:1 conn:1:1 sconn:9 | shop.find | STARTED | {"find" => "users", "filter" => {"e" => "a}"}}',
      "MONGODB | db.example:27017 req:1 conn:1:1 sconn:9 | shop.find | STARTED | [redacted]"
    ],
    "the mongo gem, cut" => [
      'MONGODB | db.example:27017 | shop.find | STARTED | {"find" => "ana…', "MONGODB | db.example:27017 | shop.find | STARTED | {[redacted]"
    ]
  }.freeze
  # what the same libraries write, and logs of an app that look like these
  STAY = [
    "MONGODB | db.example:27017 req:1 | shop.find | FAILED | no such collection | 0.0012s",
    "MONGODB | Topology type 'unknown' initializing.",
    "Completed 200 OK in 12ms (Views: 5.1ms | ActiveRecord: 2.0ms (3 queries, 1 cached))",
    "  Rendered users/show.html.erb within layouts/application (Duration: 0.5ms | GC: 0.0ms)",
    "Performed SendMail (Job ID: 7) from Async(default) in 12.5ms",
    "  Parameters: {\"page\" => \"2\"}",
    "(0.000062s) 5 jobs; [1, 2]",
    "7 is out of range for the page",
    "User Load balancer (2ms)  5 'ok'"
  ].freeze

  def hide(message, logger = nil)
    Fita::Redact.redact_item("log", { "message" => message, "logger" => logger }.compact, POLICY)["message"]
  end

  LOGS.each do |name, (text, expected)|
    define_method("test_#{name.gsub(/\W+/, "_")}") do
      assert_equal expected, hide(text)
      assert_equal expected, hide(expected)
    end
  end

  def test_what_stays
    STAY.each { |text| assert_equal text, hide(text) }
  end

  def test_the_parts_of_a_log_of_rails_semantic_logger
    item = { "message" => "User Load", "logger" => "ActiveRecord", "sql" => "SELECT * FROM users WHERE id = 7",
             "binds" => { "email" => "ana" }, "duration_ms" => 2 }
    got = Fita::Redact.redact_item("log", item, POLICY)
    assert_equal({ **item, "sql" => "SELECT * FROM users WHERE id = [redacted]", "binds" => "[redacted]" }, got)
  end

  # a Hash as each Ruby writes it, in the text of a log
  def test_an_object_with_a_query_in_a_text
    ['{:sql=>"select a from t where b = ?", :binds=>["ana", 7]}', '{sql: "select a from t where b = ?", binds: ["ana", 7]}'].each do |text|
      assert_equal "query #{text.sub('"ana", 7', "[redacted]")}", hide("query #{text}")
    end
    assert_equal '{sql: "a plan", binds: ["ana"]}', hide('{sql: "a plan", binds: ["ana"]}')
  end

  def test_what_one_rule_hid_another_never_brings_back
    # each character is there once; the ranges come in any order, one over the other
    text = Array.new(60) { |i| (0x4e00 + i).chr("UTF-8") }.join
    chance = Random.new(7)
    3000.times do
      ranges = Array.new(chance.rand(1..6)) { chance.rand(60).then { |from| [from, [60, from + chance.rand(20)].min] } }
      values = Fita::StatementText::Values.new(text)
      ranges.each { |from, to| values.cover(from * 3, to * 3) }
      left = text.chars.reject.with_index { |_, i| ranges.any? { |from, to| i >= from && i < to } }
      assert_equal left, values.to_s.gsub("[redacted]", "").chars
    end
  end

  def test_the_error_of_a_driver_of_mysql
    values = ->(type) { { "exception" => { "values" => [{ "type" => type, "value" => 'x: insert into t values ("ana") - no' }] } } }
    { "Trilogy::ProtocolError" => "[redacted]", "Mysql2::Error" => "[redacted]", "PG::Error" => "ana" }.each do |type, left|
      got = Fita::Redact.redact_item("error", values.call(type), POLICY)["exception"]["values"].first["value"]
      assert_equal "x: insert into t values (\"#{left}\") - no", got
    end
  end

  def test_the_name_of_the_logger_goes_with_the_log_and_with_its_step
    c = start(logger: true, redact: { patterns: false }, log_level: "debug")
    engine = Logger.new(StringIO.new, progname: "activerecord")
    shop = Logger.new(StringIO.new, progname: "shop")
    c.with_user("7") do
      [engine, shop].each { |logger| logger.info('["ana", 41]') }
      c.capture_error(RuntimeError.new("no"))
    end
    c.flush(3)
    expected = ["[[redacted]]", '["ana", 41]']
    assert_equal expected, @ingest.items("/v1/logs").map { |log| log["message"] }
    assert_equal expected, @ingest.events.first["breadcrumbs"]["values"].map { |step| step["message"] }
  end
end
