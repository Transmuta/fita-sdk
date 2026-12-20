# frozen_string_literal: true

require_relative "test_helper"
require "logger"

# An object the app turns into text, or passes in place of it: the password inside does not leave through any door (the
# log, `Logger`, the error, the event, the metric). The rule for the text is in the contract.
class ObjectsTest < ClientTest
  SECRET = "s3cret-stays-in"
  Login = Struct.new(:id, :senha)
  Account = Data.define(:senha, :id)

  class Customer
    def initialize
      @id = 7
      @senha = SECRET
    end
  end

  # What arrived at `path`, after checking that the password did not go through any route.
  def sent(path)
    assert @client.close(3)
    %w[/v1/logs /api/1/envelope/ /v1/events /v1/metrics].each do |route|
      @ingest.at(route).each { |r| refute_includes r.body, SECRET, route }
    end
    path.start_with?("/api") ? @ingest.at(path).map { |r| JSON.parse(r.body.split("\n")[2]) } : @ingest.items(path)
  end

  def messages = sent("/v1/logs").map { |l| l["message"] }

  def test_passed_as_the_message
    c = start
    c.info({ senha: SECRET, order: 1 })
    c.info([{ "senha" => SECRET }, 2])
    c.info(Login.new(1, SECRET))
    c.info(Account.new(senha: SECRET, id: 1))
    # as text, the name has a space and the value a comma: only field redaction hides it
    c.info({ "my senha" => SECRET, "list" => [{ senha: Customer.new }] })
    got = messages
    assert_equal({ senha: "[redacted]", order: 1 }.to_s, got[0])
    assert_equal [{ "senha" => "[redacted]" }, 2].to_s, got[1]
    assert_equal Login.new(1, "[redacted]").to_s, got[2]
    assert_equal Account.new(senha: "[redacted]", id: 1).to_s, got[3]
    assert_equal({ "my senha" => "[redacted]", "list" => [{ senha: "[redacted]" }] }.to_s, got[4])
  end

  def test_a_message_that_points_to_itself_still_goes
    c = start
    loop_hash = { senha: SECRET }
    12.times { |i| loop_hash[i] = loop_hash }
    c.info(loop_hash)
    assert_match(/\[redacted\].*\[circular\]/, messages.first)
  end

  def test_written_in_the_message_and_in_a_field
    c = start
    c.info("login #{{ senha: SECRET, "id" => 7 }}", body: Login.new(1, SECRET).inspect, list: [Customer.new.inspect])
    log = sent("/v1/logs").first
    assert_equal "login #{{ senha: Fita::Redact::REDACTED, "id" => 7 }}", log["message"]
    assert_equal Login.new(1, "[redacted]").inspect, log["body"]
  end

  def test_by_the_logger
    start(logger: true)
    log = Logger.new(StringIO.new)
    log.warn({ senha: SECRET })
    log.warn([{ "my senha" => SECRET }])
    log.warn(Login.new(1, SECRET))
    log.warn("body #{{ senha: SECRET }}")
    log.warn({ message: { "my senha" => SECRET }, order: 1 })
    log.warn(ArgumentError.new({ senha: SECRET }.inspect))
    got = messages
    assert_equal 6, got.size
    assert_equal [{ "my senha" => "[redacted]" }].to_s, got[1]
    assert_equal({ "my senha" => "[redacted]" }.to_s, got[4])
  end

  def test_in_an_error
    c = start(redact: { allow: ["cpf"] })
    c.capture_error(ArgumentError.new({ senha: SECRET }.inspect))
    c.capture_error(RuntimeError.new("failed #{Login.new(1, SECRET)}"))
    c.capture_error({ "my senha" => SECRET, "cpf" => "123" })
    got = sent("/api/1/envelope/").map { |e| e["exception"]["values"].last["value"] }
    assert_equal [{ senha: "[redacted]" }.inspect, "failed #{Login.new(1, "[redacted]")}",
                  '{"my senha":"[redacted]","cpf":"123"}'].sort, got.sort
  end

  def test_in_an_event_and_in_a_metric
    c = start(metrics: "app")
    text = { senha: SECRET }.to_s
    c.track(text, body: text)
    c.metric(text, 1, { body: text })
    refute_empty sent("/v1/events")
    refute_empty @ingest.at("/v1/metrics")
  end

  def test_the_options_of_redact_decide_in_the_text_too
    start(redact: { fields: ["enrollment"], allow: ["cpf"] }).info('{"enrollment":"123","cpf":"456"}')
    assert_equal ['{"enrollment":"[redacted]","cpf":"456"}'], messages
  end
end

# The limit of 200 fields is for the app's fields: the ones the SDK puts in the log are never cut.
class ManyFieldsTest < ClientTest
  def test_the_ceiling_is_of_the_app_s_fields_and_never_cuts_the_log_s_own
    @ingest.rules = [toggle("new", [EVERYONE])]
    c = start(release: "v9")
    assert c.ready(3)
    c.with_user("u_1") do
      c.flag("new", false)
      # a name that belongs to the SDK: the SDK wins, as always
      c.warn("many", { **(0...250).to_h { |i| ["field_#{i}", i] }, "level" => "from the app", "service" => "from the app" })
    end
    assert c.flush(3)
    log = @ingest.items("/v1/logs").first
    app, own = log.partition { |name, _| name.start_with?("field_") }.map(&:to_h)
    assert own.delete("dt")
    assert_equal({ "message" => "many", "level" => "warn", "service" => "checkout", "env" => "production",
                   "release" => "v9", "user_id" => "u_1", "flag.new" => "on" }, own)
    assert_equal (0...200).map { |i| "field_#{i}" }, app.keys
  end
end
