# frozen_string_literal: true

require_relative "test_helper"
require_relative "cost"

# The contract shared by every SDK (`contract/flags.json`, `redact.json`, `keys.json`, `errors.json` and `text.json`), read
# from the file itself, with one test per case. What depends on Ruby (the stack format, cycles, the language's types) is in
# the other tests.
module Contract
  def self.read(name)
    JSON.parse(File.read(File.join(CONTRACT, name), encoding: "UTF-8"))
  end

  def self.slug(text)
    text.downcase.gsub(/[^a-z0-9]+/, "_").gsub(/\A_|_\z/, "")[0, 60]
  end

  # One test method per case, so the report says which case failed.
  def self.cases(klass, prefix, items, label)
    items.each_with_index do |item, i|
      name = label ? label.call(item) : i.to_s
      klass.define_method(format("test_%s_%03d_%s", prefix, i, slug(name.to_s))) { yield(self, item) }
    end
  end

  FLAGS = read("flags.json")
  REDACT = read("redact.json")
  KEYS = read("keys.json")
  ERRORS = read("errors.json")
  TEXT = read("text.json")
end

class FlagsContractTest < Minitest::Test
  def test_the_file_has_real_cases
    assert_operator Contract::FLAGS["cases"].size, :>, 50
  end

  Contract.cases(self, "bucket", Contract::FLAGS["buckets"], ->(c) { "#{c["key"][0, 20]}/#{c["id"][0, 20]}" }) do |t, c|
    t.assert_equal c["bucket"], Fita::Flags.bucket(c["key"], c["id"])
  end

  Contract.cases(self, "case", Contract::FLAGS["cases"], ->(c) { c["name"] }) do |t, c|
    t.assert_equal c["expected"], Fita::Flags.evaluate(c["flag"], c["context"]), c["name"]
  end
end

class RedactContractTest < Minitest::Test
  def self.policy(options)
    fields = (options["fields"] || []).map { |f| f.is_a?(String) ? f : Regexp.new(f["regex"]) }
    Fita::Redact.make_policy(options.merge("fields" => fields))
  end

  def test_the_marker
    assert_equal Contract::REDACT["redacted"], Fita::Redact::REDACTED
  end

  def test_the_spaces
    codes = [*0..0xd7ff, *0xe000..0x10ffff]
    found = codes.select { |code| [code].pack("U").match?(/[#{Fita::StatementText::SPACE}]/) }
    assert_equal Contract::REDACT["v2"]["spaces"].map(&:hex).sort, found
  end

  # Version 2 of the rule: its cases take the place of the ones in `replaces`.
  def self.version2(kind)
    v2 = Contract::REDACT["v2"]
    Contract::REDACT[kind].reject { |c| v2["replaces"].include?(c["name"]) } + v2[kind]
  end

  Contract.cases(self, "text", version2("text"), ->(c) { c["name"] }) do |t, c|
    policy = policy({ "patterns" => c["patterns"] }.merge(c["options"] || {}))
    t.assert_equal c["expected"], Fita::Redact.redact_text(c["input"], policy), c["name"]
  end

  Contract.cases(self, "objects", version2("objects"), ->(c) { c["name"] }) do |t, c|
    policy = policy(c["options"] || {})
    got = Fita::Redact.redact_text(c["input"], policy)
    t.assert_equal c["expected"], got, c["name"]
    # text already redacted goes through again (an error message that goes in a field) without changing
    t.assert_equal got, Fita::Redact.redact_text(got, policy), c["name"]
  end

  %w[cost objects_cost].each do |kind|
    Contract.cases(self, kind, Contract::REDACT[kind], ->(c) { c["name"] }) do |t, c|
      policy = Fita::Redact.make_policy
      rule = Contract::REDACT["cost_growth"]
      t.assert_equal Cost.build(c["expected"]), Fita::Redact.redact_text(Cost.build(c["input"]), policy)
      t.assert_operator Cost.growth(c["input"], rule) { |text| Fita::Redact.redact_text(text, policy) }, :<=, rule["max_ratio"]
    end
  end

  Contract.cases(self, "fields", version2("fields"), ->(c) { c["name"] }) do |t, c|
    policy = policy(c["options"])
    t.assert_equal c["expected"], Fita::Redact.redact(c["input"], policy), c["name"]
    t.assert_equal c["released"] || [], policy.released
  end

  Contract.cases(self, "ids", Contract::REDACT["ids"], ->(c) { c["name"] }) do |t, c|
    t.assert_equal c["expected"], Fita::Redact.redact_item(c["type"], c["input"], Fita::Redact.make_policy), c["name"]
  end

  Contract.cases(self, "limits", Contract::REDACT["limits"], ->(c) { c["name"] }) do |t, c|
    t.assert_equal c["expected"], Fita::Redact.redact(c["input"], Fita::Redact.make_policy), c["name"]
  end
end

class KeysContractTest < Minitest::Test
  Contract.cases(self, "key", Contract::KEYS["keys"], ->(c) { c["input"].empty? ? "empty" : c["input"] }) do |t, c|
    got = Fita::Keys.parse_key(c["input"])
    if c["expected"].key?("error")
      t.assert_kind_of String, got
    else
      t.assert_equal c["expected"], got.to_h.merge(value: got.value.reveal).transform_keys(&:to_s)
    end
  end

  Contract.cases(self, "host", Contract::KEYS["hosts"], ->(c) { c["input"] }) do |t, c|
    got = Fita::Keys.safe_host(c["input"])
    c["expected"].nil? ? t.assert_nil(got) : t.assert_equal(c["expected"], got)
  end

  Contract.cases(self, "region", Contract::KEYS["regions"], ->(c) { c["region"] }) do |t, c|
    t.assert_equal c["expected"], Fita::Keys.region_host(c["region"])
  end
end

class ErrorsContractTest < Minitest::Test
  # Builds from the inside out: the last in the list is the deepest cause. The cause goes the way Ruby puts it, raising the
  # error inside the `rescue` of its cause.
  def self.chain(links)
    raise_link = lambda do |rest|
      link, *deeper = rest
      kind = Class.new(StandardError)
      kind.define_singleton_method(:name) { link["type"] }
      raise kind, link["value"] if deeper.empty?

      begin
        raise_link.call(deeper)
      rescue StandardError
        raise kind, link["value"]
      end
    end
    raise_link.call(links)
  rescue StandardError => e
    e
  end

  Contract.cases(self, "chain", Contract::ERRORS["chains"], ->(c) { c["name"] }) do |t, c|
    error = chain(c["chain"])
    got = Fita::Errors.exception_values(error).map { |v| v.slice("type", "value") }
    t.assert_equal c["expected"], got
  end

  Contract.cases(self, "envelope", Contract::ERRORS["envelopes"], ->(c) { c["expected_length"].to_s }) do |t, c|
    _, item, body, finish = Fita::Errors.envelope(c["event"], { "name" => "t", "version" => "0" }).split("\n", -1)
    t.assert_equal "", finish
    t.assert_equal({ "type" => "event", "length" => body.bytesize }, JSON.parse(item))
    t.assert_equal c["expected_length"], body.bytesize
  end
end

# The text that goes out is always valid Unicode. Ruby keeps bytes and cuts by character: only the cases where the app
# already sent broken text, through the whole client.
class TextContractTest < ClientTest
  BROKEN = Contract::TEXT["broken"].select { |c| c["utf8"] }

  def sent(path)
    @ingest.at(path).map { |r| JSON.parse(path.start_with?("/api") ? r.body.split("\n")[2] : r.body) }
  end

  Contract.cases(self, "broken", BROKEN, ->(c) { c["name"] }) do |t, c|
    t.check(c["utf8"].pack("C*").force_encoding(Encoding::UTF_8), c["expected"])
    # the same text read from a socket, without the encoding
    t.check(c["utf8"].pack("C*"), c["expected"])
  end

  def check(text, expected)
    @ingest.close
    @ingest = FakeIngest.new.start
    c = start(service: text, release: text)
    c.info("good")
    c.info(text, { text => [text] })
    c.capture_error(RuntimeError.new(text), { text => text })
    c.identify(text, company: text)
    c.track(text, { text => text })
    c.metric(text, 1, { text => text })
    c.flush(3)
    assert_empty warnings.lines.grep(/internal error/)
    logs = @ingest.items("/v1/logs")
    assert_equal ["good", expected], logs.map { |l| l["message"] }
    assert_equal [[expected], expected], logs.last.values_at(expected, "service")
    error = sent("/api/1/envelope/").first
    assert_equal expected, error["exception"]["values"].last["value"]
    assert_equal({ expected => expected }, error["extra"])
    event = @ingest.items("/v1/events").last
    assert_equal [expected, { expected => expected }], event.values_at("name", "properties")
    metrics = sent("/v1/metrics").first["resourceMetrics"].first
    point = metrics["scopeMetrics"].first["metrics"].first
    assert_equal expected, point["name"]
    assert_equal [{ "key" => expected, "value" => { "stringValue" => expected } }],
                 point["gauge"]["dataPoints"].first["attributes"]
    assert_includes metrics["resource"]["attributes"].map { |a| a["value"]["stringValue"] }, expected
  end
end
