# frozen_string_literal: true

$LOAD_PATH.unshift File.expand_path("../lib", __dir__)
require "minitest/autorun"
require "stringio"
require "fita"
require_relative "fake_ingest"

KEY = "fita_br_sec_test1234567890"
CONTRACT = File.expand_path("../../../contract", __dir__)
EVERYONE = { "who" => { "kind" => "everyone" }, "percent" => 100, "split" => { "on" => 100 } }.freeze

def toggle(key, rules, on: true)
  {
    "key" => key,
    "kind" => "toggle",
    "variants" => [{ "key" => "off", "value" => "false" }, { "key" => "on", "value" => "true" }],
    "fallback" => "off",
    "on" => on,
    "rules" => rules,
    "rest" => "off"
  }
end

# The base for the client tests: a fake ingest, the environment without FITA_*, and the client with stderr in a StringIO.
class ClientTest < Minitest::Test
  def setup
    @saved_env = ENV.to_h.select { |k, _| k.start_with?("FITA_") || k == "GITHUB_SHA" }
    @saved_env.each_key { |k| ENV.delete(k) }
    @ingest = FakeIngest.new.start
    @stderr = StringIO.new
    @client = nil
  end

  def teardown
    @client&.close(0.5)
    @ingest.close
    ENV.keys.grep(/\AFITA_/).each { |k| ENV.delete(k) }
    @saved_env.each { |k, v| ENV[k] = v }
  end

  def start(**)
    @client = Fita::Client.new(stderr: @stderr)
    settings = { key: KEY, host: @ingest.url, logger: false, flush_on_exit: false, capture_uncaught: false,
                 service: "checkout", release: "1.0.0" }
    @client.init(**settings, **)
    @client
  end

  attr_reader :ingest

  def warnings
    @stderr.string
  end
end
