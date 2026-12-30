# frozen_string_literal: true

require_relative "statement_text"

module Fita
  # The secrets of a text, before and after what reads it as a statement. What hides the values of a statement takes a number
  # out of the middle of a secret (`Bearer 8S-joRp…`, `token=8S-4932-joRp…`), and what is left no longer looks like one: it
  # would go out.
  module Secrets
    # the colour of a terminal, also written out, which a logger puts around a word
    COLOUR = /(?:\e|\\u001b|\\x1b|\\e|\\033)\[[0-9;]{0,20}m/
    # `Bearer <token>`: 8 or more token characters. Something short with only letters is a word ("Bearer authentication
    # failed"), and stays.
    BEARER = %r{(\A|[^a-z0-9]|#{COLOUR.source})(bearer(?:#{COLOUR.source})?[#{StatementText::SPACE}]++(?:#{COLOUR.source})?)
                ([a-z0-9._~+/=-]{8,}+)}ix
    WORD = /\A[a-z]{1,19}\.?\z/i
    # A JWT on its own. What comes before it cannot be from its alphabet: otherwise, a repeated "eyJ" would restart the
    # search every three letters.
    JWT = /(\A|[^A-Za-z0-9_-]|#{COLOUR.source})eyJ[A-Za-z0-9_-]++\.eyJ[A-Za-z0-9_-]++\.[A-Za-z0-9_-]*+/

    # It stands for a character of a secret: a letter for whoever reads the text, and one that no text has.
    FILL = "\u{fdd0}"
    FILLED = /\u{fdd0}++/
    # what a quote, a bracket, a comma or a space says of the text around it stays
    PIECE = /[^#{StatementText::SPACE}\r\n"'`\\$()\[\]{}<>,;|*%?]++/
    NUMBER = /\A[0-9]+(?:\.[0-9]+)?\z/
    # what is between quotes or brackets is all of it the secret's; with none, a word may be the statement's
    CLOSED = /\A\\*+["'\[{]/

    # `api_key: 8S-4932-…` and `token = 8S-4932-…`: with a space there, the value may be prose or a column
    # The name may be between the quotes of a column.
    SPACED = /(?<![A-Za-z0-9_-])([A-Za-z0-9_-]++)["`\]]?+[#{StatementText::SPACE}]*+(?:!=|<>|[:=])[#{StatementText::SPACE}]*+/
    MAY_HAVE_NAME = /[:=]|<>/
    SPACED_VALUE = /\G[^#{StatementText::SPACE}\r\n"'`\\$()\[\]{}<>,;|*%?:=@&#]++/
    # a number in it that isn't the end of a name (`t1.token`): in a statement, it is hidden
    LOOSE_NUMBER = /\A[0-9]|[^A-Za-z0-9_.][0-9]/
    # from this size on, a word with letters and digits isn't prose; before a `(`, it is the name of a function
    MIN_SECRET = 16
    OPENS = "(".ord

    module_function

    # The text without `Bearer …` and a JWT, which no option lets through.
    def hide_tokens(text)
      if text.match?(/bearer/i)
        text = text.gsub(BEARER) do |all|
          m = Regexp.last_match
          WORD.match?(m[3]) ? all : "#{m[1]}#{m[2]}#{Redact::REDACTED}"
        end
      end
      text.include?("eyJ") ? text.gsub(JWT) { "#{Regexp.last_match(1)}#{Redact::REDACTED}" } : text
    end

    # What the block leaves of a text, with each secret in it seen whole. In a span's query the mark is `?`, and what else the
    # redaction hides comes after.
    def around(text, policy, mark = Redact::REDACTED)
      whole = hide_tokens(text)
      whole = DriverText.passwords(whole) if whole.include?("://")
      out = yield whole
      return out if out == whole

      filled = fill_all(whole, policy)
      return out if filled == whole

      hidden = yield filled
      hidden = hide(hidden, policy) if mark == Redact::REDACTED
      hidden.gsub(FILLED, mark)
    end

    # The text without its secrets, by the name of the field or of the parameter, and without the documents.
    def hide(text, policy)
      named = text.match?(MAY_HAVE_NAME)
      out = named ? Redact.hide_objects(text, policy) : text
      if policy.patterns && out.match?(/[0-9]/)
        out = out.gsub(Redact::DIGIT_RUN) do |all|
          Redact.document(Regexp.last_match(1), Regexp.last_match(2), all)
        end
      end
      out = Redact.hide_params(out, policy) if out.include?("=")
      named ? hide_spaced(out, policy, method(:secret_word?)) { Redact::REDACTED } : out
    end

    # The text with every secret that has a number in it filled, so that nothing sees the number.
    def fill_all(text, policy)
      return text unless text.match?(MAY_HAVE_NAME)

      cover = method(:fill)
      out = Redact.hide_params(Redact.hide_objects(text, policy, cover), policy, cover)
      hide_spaced(out, policy, method(:read?)) { |value| FILL * value.length }
    end

    def fill(value)
      return value if value.match?(NUMBER)

      whole = value.match?(CLOSED)
      value.gsub(PIECE) do |piece|
        (whole && piece != "redacted") || piece.match?(/[0-9]/) ? FILL * piece.length : piece
      end
    end

    def secret_word?(value, following)
      value.length >= MIN_SECRET && following != OPENS && value.match?(/[0-9]/) && value.match?(/[A-Za-z]/)
    end

    # Would what hides the values of a statement take a number out of it?
    def read?(value, _following) = !value.match?(NUMBER) && value.match?(LOOSE_NUMBER)

    # The text with the values `one` accepts, among those of a secret's name and one word, covered by the block. Positions are
    # in bytes.
    def hide_spaced(text, policy, one)
      out = nil
      last = position = 0
      while text.byteindex(SPACED, position)
        found = Regexp.last_match
        # the value may be the next name
        position = found.byteoffset(0)[1]
        next unless text.byteindex(SPACED_VALUE, position)

        value = Regexp.last_match(0)
        finish = position + value.bytesize
        next unless one.call(value, text.getbyte(finish)) && policy.secret_name?(found[1])

        out = (out || +"") << text.byteslice(last, position - last) << yield(value)
        last = position = finish
      end
      out ? out << text.byteslice(last, text.bytesize - last) : text
    end
  end
end
