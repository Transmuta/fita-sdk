# frozen_string_literal: true

require "test_helper"

# What two rules leave of the same text, when one takes whole pieces out of it before the other reads it.
class EditsTest < Minitest::Test
  HIDDEN = "[redacted]"
  POLICY = Fita::Redact.make_policy({ patterns: false })

  def test_no_piece_reads_the_text_once
    read = []
    out = Fita::Edits.keep_both("a ana", cut("x")) do |text|
      read << text
      "b"
    end
    assert_equal ["b", ["a ana"]], [out, read]
  end

  def test_what_each_reading_hides_is_hidden
    first = proc { |text,| text.include?("{x}") ? hiding("ana", "bia").call(text) : text }
    second = proc { |text,| text.include?("{x}") ? text : hiding("ana").call(text) }
    [
      # only the first reading sees it, before and after the piece, and with one of another size in its place
      ["a ana {x} b", cut("{x}"), hiding("ana {x} b"), "a [redacted]"],
      ["é ana {x} bia c", cut("{x}", "{long}"), first, "é [redacted] {long} [redacted] c"],
      # only the second
      ["a ana {x} b", cut("{x}"), second, "a [redacted] [redacted] b"],
      # inside the piece, and across where it starts and where it ends
      ["a {ana} b", cut("{ana}", "{?}"), hiding("ana"), "a {?} b"],
      ["a {ana} b", cut("{ana}", "{?}"), hiding("a {an"), "[redacted]{?} b"],
      ["a {ana} b c", cut("{ana}", "{?}"), hiding("na} b"), "a {?}[redacted] c"],
      ["a {ana} b c", cut("{ana}", "{?}", whole: true), hiding("na} b"), "a {?} b c"]
    ].each { |text, rule, others, expected| assert_equal expected, Fita::Edits.keep_both(text, rule, &others) }
  end

  def test_another_text_goes_whole_but_for_its_colours
    assert_equal HIDDEN, Fita::Edits.keep_both("a {x} b", cut("{x}")) { |text, _| text.upcase }
    out = Fita::Edits.keep_both("\e[1ma\e[0m {x} ana", cut("{x}")) { |text| hiding("ana").call(text.sub("\e[1m", "")) }
    assert_equal "a [redacted] [redacted]", out
  end

  def test_a_colour_inside_another_is_not_read_again_for_each
    reads = 0
    out = Fita::Edits.keep_both("{x}#{"\e" * 2000}#{"[0m" * 2000}", cut("{x}")) do
      reads += 1
      "another"
    end
    assert_equal [HIDDEN, 2], [out, reads]
  end

  def test_what_any_reading_hides_is_hidden
    readings = ->(text) { [[text, hiding("ana").call(text)], [text.sub("up", "xx"), hiding("na bi").call(text.sub("up", "xx"))]] }
    assert_equal "up [redacted]a", Fita::Edits.hide_any("up ana bia", &readings)
    assert_equal "a [redacted]", Fita::Edits.hide_any("\e[1ma\e[0m ana") { |text| [[text, hiding("ana", "\e[1m").call(text).sub("\e[0m", "")]] }
    assert_equal HIDDEN, Fita::Edits.hide_any("ana") { |text| [[text, text], [text, "bia"]] }
  end

  def test_what_a_rule_hides_is_blank
    assert_equal "é xxx b xx", Fita::Edits.blank_hidden("é ana b 41", "é [redacted] b [redacted]")
    ["a [redacted]", "a b"].each { |text| assert_equal text, Fita::Edits.blank_hidden(text, text) }
    assert_equal "a b", Fita::Edits.blank_hidden("a b", "another")
  end

  def test_a_command_log_beside_another
    query = "QUERY OK db=0.5ms SELECT a FROM t WHERE b = 'ana'"
    ["CMD x - [find shop ", 'Command started find shop {"a": "bia"} ', 'Command started a b {"a": '].each do |lead|
      ["#{lead}#{query}", "#{query} #{lead}", "#{query}\n#{lead}#{query}"].each do |text|
        refute_match(/ana|bia/, Fita::Redact.redact_text(text, POLICY), text)
      end
    end
  end

  private

  def cut(piece, instead = HIDDEN, whole: false)
    lambda do |text|
      at = text.byteindex(piece)
      at ? [Fita::Edits::Edit.new(at, at + piece.bytesize, instead, whole)] : []
    end
  end

  def hiding(*pieces) = proc { |text,| pieces.reduce(text) { |out, piece| out.gsub(piece, HIDDEN) } }
end
