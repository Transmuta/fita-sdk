# frozen_string_literal: true

require_relative "test_helper"
require_relative "contract_test"
require_relative "cost"

# The commands MongoDB's own drivers log (`contract/command_log.json`): the rule, from the file itself, and what the mongo gem
# writes.
class CommandLogTest < Minitest::Test
  COMMANDS = Contract.read("command_log.json")
  GROWTH = Contract.read("driver_text.json")["cost_growth"]
  POLICY = Fita::Redact.make_policy({ patterns: false })

  def test_the_file_has_real_cases
    { "texts" => 30, "items" => 10, "cuts" => 4, "cost" => 7 }.each { |name, least| assert_operator COMMANDS[name].size, :>, least }
  end

  Contract.cases(self, "texts", COMMANDS["texts"], ->(c) { c["name"] }) do |t, c|
    t.assert_equal c["expected"], Fita::Redact.redact_text(c["input"], POLICY)
    t.assert_equal c["expected"], Fita::Redact.redact_text(c["expected"], POLICY)
    # in a text with accents, a byte is not a character
    t.assert_equal "ação: #{c["expected"]}", Fita::Redact.redact_text("ação: #{c["input"]}", POLICY)
  end

  Contract.cases(self, "items", COMMANDS["items"], ->(c) { c["name"] }) do |t, c|
    [c["input"], c["expected"]].each { |input| t.assert_equal c["expected"], Fita::Redact.redact_item(c["type"], input, POLICY) }
  end

  Contract.cases(self, "cost", COMMANDS["cost"], ->(c) { c["name"] }) do |t, c|
    t.assert_equal Cost.build(c["expected"]), Fita::Redact.redact_text(Cost.build(c["input"]), POLICY)
    growth = Cost.growth(c["input"], GROWTH) { |text| Fita::Redact.redact_text(text, POLICY) }
    t.assert_operator growth, :<=, GROWTH["max_ratio"]
  end

  def test_a_document_cut_anywhere_goes_whole
    lead = "commandName find requestId 7 command "
    left = COMMANDS["cuts"].flat_map do |document|
      (1...document.size).flat_map do |size|
        cut = "#{document[0, size]}..."
        texts = [cut, JSON.generate(cut)].reject do |text|
          Fita::Redact.redact_text("#{lead}#{text} serverPort 27017", POLICY) == "#{lead}[redacted]"
        end
        hidden(cut) == "[redacted]" ? texts : [cut, *texts]
      end
    end
    assert_empty left
  end

  def test_a_document_with_more_values_than_what_goes_out_holds_is_not_half_read
    command = "{\"insert\":\"people\",\"documents\":[#{"7," * 16_000}41771]}"
    refute_match(/7,|41771/, Fita::Redact.redact_text("commandName insert requestId 7 command #{command}", POLICY))
    assert_equal "[redacted]", hidden(command)
  end

  def test_the_step_of_the_trail_which_is_cut_after_it
    command = %({"insert":"people","documents":[{"name":"ana"}],"note":"#{"x" * 400}"})
    assert_equal 'commandName insert requestId 7 command {"insert":"people","documents":[{"name":"?"}],"note":"?"}',
                 Fita::Trail.short("commandName insert requestId 7 command #{command}")
  end

  def test_what_is_not_json_goes_whole
    ['{"a": NaN, "b": "ana"}', '{"a"=>"ana"}', '{"a": ana}', '{"a": 1 /* ana */}', "{\"a\": 1 // ana\n}", '{"a": 1} {'].each do |text|
      assert_equal "[redacted]", hidden(text), text
    end
    assert_equal '{"a": "?"}', hidden('{"a": "x/y"}')
    # the same name twice, which the parser warns of
    assert_silent { assert_equal '{"a": "?", "a": "?"}', hidden('{"a": "ana", "a": "bia"}') }
  end

  def test_the_id_of_a_request
    [7, -7, 7.0, "7", 2**80].each { |id| assert_equal '{"a": "?"}', hidden('{"a": "b"}', id), id }
    [nil, true, 7.5, Float::INFINITY, "7a", "7\n", [7]].each { |id| assert_equal({ "a" => "b" }, hidden({ a: "b" }, id), id) }
  end

  def test_the_fields_with_symbols
    log = { commandName: :find, requestId: 7, command: '{"find":"people","filter":{"name":"ana"}}', reply: nil }
    clean = Fita::Redact.redact(log, POLICY)
    assert_equal ["find", '{"find":"people","filter":{"name":"?"}}', nil], clean.values_at("commandName", "command", "reply")
  end

  def test_a_document_that_never_closes_after_a_whole_one
    text = 'commandName a requestId 7 command {"a":"ana"} reply {"b":"bia"'
    assert_equal 'commandName a requestId 7 command {"a":"?"} reply [redacted]', Fita::Redact.redact_text(text, POLICY)
  end

  def test_an_escape_that_is_half_a_character
    text = 'commandName a requestId 7 command "{\\"a\\":\\"\\ud83d\\ude00 \\u00e9 ana\\"}" x'
    assert_equal 'commandName a requestId 7 command "{\\"a\\":\\"?\\"}" x', Fita::Redact.redact_text(text, POLICY)
  end

  def test_a_plain_text_is_the_same_object
    ["the command ran", "a {b} command", "GET /people 200"].each { |text| assert_same text, Fita::DriverText.hide(text) }
  end

  def hidden(command, id = 7) = Fita::Redact.redact({ commandName: "find", requestId: id, command: }, POLICY)["command"]
end
