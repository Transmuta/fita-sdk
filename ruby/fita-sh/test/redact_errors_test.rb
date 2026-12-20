# frozen_string_literal: true

require_relative "test_helper"
require "date"

Redact = Fita::Redact
Errors = Fita::Errors

class RedactTest < Minitest::Test
  def clean(value, option = nil)
    Redact.redact(value, Redact.make_policy(option))
  end

  class Broken
    def to_s = raise("do not read me")
  end

  def test_never_raises_cycle_broken_to_s_proc_and_depth
    a = []
    a << a
    deep = (1..20).reduce({}) { |acc, _| { "n" => acc } }
    out = clean({ "a" => a, "b" => Broken.new, "f" => -> {}, "m" => method(:clean), "deep" => deep })
    assert_equal ["[circular]"], out["a"]
    assert_equal "<RedactTest::Broken>", out["b"]
    refute out.key?("f")
    refute out.key?("m")
    # "deep" is level 1; from 10 on, it becomes "[…]"
    assert_equal "[…]", out.dig("deep", *Array.new(9, "n"))
  end

  # A hash that loads from the database when someone reads it, and the database went down.
  class Lazy < Hash
    def first(*) = raise(IOError, "the database is down")
  end

  def test_what_cannot_be_read_takes_only_its_own_place
    out = clean({ "order" => 7, "customer" => { "name" => "Ana", "purchases" => Lazy.new }, "list" => [1, Lazy.new] })
    assert_equal({ "order" => 7, "customer" => { "name" => "Ana", "purchases" => "[unreadable]" },
                   "list" => [1, "[unreadable]"] }, out)
  end

  def test_the_same_object_in_two_places_is_not_a_cycle
    shared = { "x" => 1 }
    assert_equal({ "a" => { "x" => 1 }, "b" => { "x" => 1 } }, clean({ "a" => shared, "b" => shared }))
  end

  Point = Struct.new(:x, :senha)
  Pair = Data.define(:a, :cpf)

  def test_times_dates_symbols_structs_data_sets_and_others
    out = clean({
                  time: Time.utc(2026, 12, 15, 10, 30, 0.5r),
                  day: Date.new(2026, 12, 15),
                  symbol: :paid,
                  point: Point.new(1, "s"),
                  pair: Pair.new(a: 2, cpf: "x"),
                  set: Set[1, 2],
                  big_number: 2**70,
                  infinite: Float::INFINITY
                })
    assert_equal "2026-12-15T10:30:00.500Z", out["time"]
    assert_equal "2026-12-15", out["day"]
    assert_equal "paid", out["symbol"]
    assert_equal({ "x" => 1, "senha" => "[redacted]" }, out["point"])
    assert_equal({ "a" => 2, "cpf" => "[redacted]" }, out["pair"])
    assert_equal [1, 2], out["set"]
    assert_equal 2**70, out["big_number"]
    assert_equal "Infinity", out["infinite"]
  end

  def test_an_exception_as_a_field_goes_without_the_source_code
    error = begin
      raise ArgumentError, "bad value"
    rescue ArgumentError => e
      e
    end
    out = clean({ "error" => error })["error"]
    assert_equal "ArgumentError", out["name"]
    assert_equal "bad value", out["message"]
    assert_includes out["stack"], "redact_errors_test.rb:"
    refute_includes out["stack"], "raise ArgumentError"
  end

  def test_a_regex_field
    assert_equal({ "internal_x" => "[redacted]", "name" => "a" }, clean({ "internal_x" => 1, "name" => "a" }, [/\Ainternal_/]))
  end

  # What the contract does not bring: searching from a position on, and not only at it, costs the rest of the text per field.
  def test_thousands_of_fields_and_parameters_cost_one_pass
    { "senha= x" => "senha=[redacted] x", " token=a" => " token=[redacted]", "{senha:b}" => "{senha:[redacted]}" }.each do |given, expected|
      started = Fita::Transport.monotonic
      assert_equal expected * 3600, Redact.redact_text(given * 3600, Redact.make_policy)
      assert_operator Fita::Transport.monotonic - started, :<, 0.2
    end
  end

  def test_invalid_utf8_and_other_encodings_become_valid_utf8
    # accented text on purpose: it is what changes between encodings
    out = clean({ "latin" => "ação".encode("ISO-8859-1"), "bad" => "a\xFFb".dup.force_encoding("UTF-8") })
    assert_equal "ação", out["latin"]
    assert_equal "a�b", out["bad"]
    assert JSON.generate(out)
  end
end

class StackTest < Minitest::Test
  def oldest
    newest
  end

  def newest
    raise "deep down"
  end

  def test_frames_go_from_the_oldest_to_the_newest_without_source
    error = begin
      oldest
    rescue RuntimeError => e
      e
    end
    frames = Errors.frames(error)
    names = frames.map { |f| f["function"] }
    assert_match(/newest\z/, names[-1])
    assert_match(/oldest\z/, names[-2])
    assert_equal method(:newest).source_location[1] + 1, frames[-1]["lineno"]
    assert frames[-1]["in_app"]
    assert(frames.all? { |f| f.keys.sort == %w[abs_path filename function in_app lineno] || f["filename"].start_with?("<") })
  end

  def test_library_frames_are_not_in_app
    error = begin
      JSON.parse("{")
    rescue JSON::ParserError => e
      e
    end
    json_frames = Errors.frames(error).select { |f| f["filename"].include?("/json/") }
    refute_empty json_frames
    assert(json_frames.none? { |f| f["in_app"] })
  end

  def test_a_backtrace_set_by_hand_is_read_from_the_text
    error = RuntimeError.new("by hand")
    error.set_backtrace(["/app/b.rb:2:in 'B#new'", "/app/a.rb:1:in `old'"])
    frames = Errors.frames(error)
    assert_equal [["/app/a.rb", 1, "old"], ["/app/b.rb", 2, "B#new"]], frames.map { |f| f.values_at("filename", "lineno", "function") }
  end

  def test_the_implicit_cause_counts
    error = begin
      begin
        raise KeyError, "underneath"
      rescue KeyError
        raise ArgumentError, "on top"
      end
    rescue ArgumentError => e
      e
    end
    assert_equal [["KeyError", "underneath"], ["ArgumentError", "on top"]], Errors.exception_values(error).map { |v| v.values_at("type", "value") }
  end

  def test_a_cause_cycle_does_not_hang
    a = RuntimeError.new("a")
    b = RuntimeError.new("b")
    a.define_singleton_method(:cause) { b }
    b.define_singleton_method(:cause) { a }
    assert_equal %w[b a], Errors.exception_values(a).map { |v| v["value"] }
  end

  def test_the_envelope_counts_bytes_even_with_accents_and_emoji
    # accented text on purpose: the length is in bytes, not in characters
    env = Errors.envelope({ "event_id" => "0" * 32, "message" => "ação 😀" }, { "name" => "t", "version" => "0" })
    _, item, body, = env.split("\n")
    assert_equal body.bytesize, JSON.parse(item)["length"]
    assert_includes body, "ação 😀"
  end

  def test_a_broken_text_outside_redaction_does_not_lose_the_whole_send
    bad = "a\xFFb".dup.force_encoding("UTF-8")
    out = JSON.parse(Errors.dumps({ bad => [bad, { "n" => 1 }] }))
    assert_equal({ "a�b" => ["a�b", { "n" => 1 }] }, out)
  end

  def test_numbers_become_text_like_the_api
    f = Fita::Flags
    assert_equal "30", f.text(30.0)
    assert_equal "0.1", f.text(0.1)
    assert_equal "1e+21", f.text(1e21)
    assert_equal "1e-7", f.text(1e-7)
    assert_equal "123456.789", f.text(123_456.789)
    assert_equal "-2.5", f.text(-2.5)
    assert_equal "", f.text(Float::NAN)
    assert_equal "true", f.text(true)
    assert_equal "", f.text(nil)
  end
end
