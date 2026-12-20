# frozen_string_literal: true

require_relative "test_helper"
require "pp"
require "yaml"

# The project's key does not show up in any dump of an object reachable from the public API: `inspect` (and with it `p`,
# `pp` and the message of NoMethodError), `to_s`, YAML and Marshal.
class SecretTest < ClientTest
  PART = KEY[12..]

  # Everything a dump reaches: the instance variables, the items and the members.
  def reachable(*roots)
    seen = {}.compare_by_identity
    queue = roots
    until queue.empty?
      o = queue.pop
      next if seen.key?(o) || o.is_a?(Module) || o.is_a?(IO)

      seen[o] = true
      queue.concat(o.instance_variables.map { |name| o.instance_variable_get(name) })
      case o
      when Hash then queue.concat(o.keys, o.values)
      when Array, Struct then queue.concat(o.to_a)
      end
    end
    seen.keys
  end

  def dumps(o)
    { "inspect" => -> { o.inspect }, "to_s" => -> { o.to_s }, "pp" => -> { o.pretty_inspect },
      "yaml" => -> { YAML.dump(o) }, "marshal" => -> { Marshal.dump(o) },
      "NoMethodError" => lambda {
        begin
          o.does_not_exist
        rescue NoMethodError => e
          "#{e.message} #{e.detailed_message(highlight: false)} #{e.full_message}"
        end
      } }
  end

  def check(*roots)
    found = reachable(*roots)
    assert_operator found.size, :>, 50
    found.each do |o|
      dumps(o).each do |how, dump|
        text = begin
          dump.call
        rescue StandardError
          next # what cannot be dumped does not leak
        end
        refute_includes text.b, PART, "#{o.class}: #{how}"
      end
    end
  end

  def test_no_object_from_the_public_api_shows_it
    c = start(logger: true)
    c.info("hi")
    c.metric("queue", 1)
    check(c, Fita::Bridge.sink)
    assert c.flush(3)
    # and it still goes in the header
    assert_equal "Bearer #{KEY}", @ingest.at("/v1/logs").first.headers["authorization"]
    assert_equal "Bearer #{KEY}", @ingest.wait_for("/v1/flags/rules").first.headers["authorization"]
  end

  def test_the_secret_only_gives_itself_when_asked
    secret = Fita::Keys::Secret.new("abc")
    assert_equal ["[redacted]", "[redacted]", "abc"], [secret.to_s, secret.inspect, secret.reveal]
    assert_raises(TypeError) { Marshal.dump(secret) }
    assert_equal Fita::Keys::Secret.new("abc"), secret
  end
end
