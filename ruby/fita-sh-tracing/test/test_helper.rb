# frozen_string_literal: true

$LOAD_PATH.unshift File.expand_path("../lib", __dir__)
require "minitest/autorun"
require "json"
require "stringio"
require "fita/tracing"
require_relative "../../fita-sh/test/fake_ingest"

# the contract shared by every SDK, read from the repository's folder
CONTRACT = File.expand_path("../../../contract", __dir__)
KEY = "fita_br_sec_test1234567890"
EVERYONE = { "who" => { "kind" => "everyone" }, "percent" => 100, "split" => { "on" => 100 } }.freeze

def toggle(key, rules)
  { "key" => key, "kind" => "toggle", "variants" => [{ "key" => "off", "value" => "false" }, { "key" => "on", "value" => "true" }],
    "fallback" => "off", "on" => true, "rules" => rules, "rest" => "off" }
end

# Minitest restarts Ruby's random seed in every class, to shuffle the tests, and OpenTelemetry takes the `trace_id` from
# it: without this, two tests had traces with the same id, and the second one inherited the first one's decision.
module FreshTraceIds
  def before_setup
    Random.srand
    super
  end
end
Minitest::Test.prepend(FreshTraceIds)

# The attributes of an OTLP span as a plain hash.
def attrs(span)
  span["attributes"].to_h do |a|
    kind, value = a["value"].first
    [a["key"], kind == "intValue" ? value.to_i : value]
  end
end
