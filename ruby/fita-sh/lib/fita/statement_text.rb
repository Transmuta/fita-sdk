# frozen_string_literal: true

require "strscan"

module Fita
  # The values the app wrote by hand in the statement that a library repeats in its error, or in a log beside it
  # (`contract/driver_text.json`, `statements`): the statement stays, and its values become `[redacted]`. They are looked for
  # only inside it. Positions are in bytes, as in `DriverText`, which calls it.
  module StatementText
    REDACTED = "[redacted]"

    # The spaces, for a character class: the same ones in every language. Ruby's `[[:space:]]` doesn't have U+FEFF, which would
    # hide a name from the search, and has U+0085, which would end a value too early.
    SPACES = " \\t\\n\\v\\f\\r\\u{a0}\\u{1680}\\u{2000}-\\u{200a}\\u{2028}\\u{2029}\\u{202f}\\u{205f}\\u{3000}\\u{feff}"

    letter = "A-Za-z0-9_\\u{80}-\\u{10ffff}"
    # a space, or one written out, as in an `inspect`
    any = "(?:[#{SPACES}]|\\\\[nrt])"
    gap = "#{any}{1,20}"
    maybe = "#{any}{0,20}"
    ends = "(?![A-Za-z0-9_])"
    # `"public"."full name"`, users, `shop`.`users`, [users]
    table = "(?:\"[^\"\\n]{1,100}\"|`[^`\\n]{1,100}`|\\[[^\\]\\n]{1,100}\\]|[^#{SPACES}\"`(\\[]){1,300}"
    aliased = "(?:#{gap}(?:as#{gap})?[A-Za-z0-9_]{1,60})?"

    # The beginning of a statement. The first word is not enough: "select a plan" and "update the app" are not one.
    START = /#{maybe}(?:#{[
      "(?:insert(?:#{gap}[A-Za-z0-9_]{1,20}){0,3}|replace)#{gap}into#{gap}#{table}#{maybe}" \
      "(?:\\(|(?:as|values|select|with|default|set|overriding)#{ends})",
      "merge#{gap}into#{gap}#{table}#{aliased}#{gap}using#{ends}",
      "delete#{gap}from#{gap}#{table}#{aliased}#{gap}(?:where|using|order|limit|returning)#{ends}",
      "with#{gap}(?:recursive#{gap})?#{table}#{maybe}(?:\\([^()]{1,1000}\\)#{maybe})?as#{maybe}" \
      "(?:(?:not#{gap})?materialized#{maybe})?\\(",
      "call#{gap}[A-Za-z0-9_.]{1,300}\\(",
      "(?:create|alter)#{gap}(?:user|role)#{gap}[^\\n]{1,300}?(?:password|identified)#{ends}",
      "(select)(?=#{any})"
    ].join("|")})/i
    # an assignment, and the `update` that has one
    SET = /set#{gap}[^#{SPACES}=]{1,300}#{maybe}=/i
    UPDATE = /#{maybe}update#{gap}[^\n]{1,300}?#{gap}#{SET}/i
    # What a `select` starts with when it reads from no table: a literal, a function or an operation.
    SELECTED = /#{gap}(?:#{[
      "\\\\?['\"$]",
      "\\(#{maybe}(?:['\"0-9(]|select#{ends})",
      "[0-9](?>[A-Za-z0-9_.]{0,300})(?:#{maybe}(?:[,)]|::)|#{gap}(?:as#{ends}|[-+*/%]#{gap}['\"0-9]))",
      "(?>[A-Za-z0-9_.]{1,300})(?:#{maybe}(?:[,(=<>|]|!=|::)|#{gap}[+*/%~]#{gap})"
    ].join("|")})/i
    FROM = /#{any}from#{gap}["`\[(\\A-Za-z_\u{80}-\u{10ffff}]/i
    FIRST_WORD = /(?:insert|replace|merge|update|delete|with|call|create|alter|select)(?=#{any})/i

    # what a quote is part of the value before: `'O'Brien'`, which nobody escaped
    IN_VALUE = /[#{letter}]/
    VALUE_STOP = /['\\]/
    NAME = /\A[A-Za-z0-9_.$ -]{0,300}\z/
    # how long a name is, at most
    LONGEST_NAME = 300
    # with the exponent and its sign, except in a hexadecimal
    NUMBER = /0[xX][A-Za-z0-9_.]*+|\.?[0-9](?:[A-Za-z0-9_.]*[eE][+-][0-9]++|[A-Za-z0-9_.]*+)/
    DOLLAR_TAG = /\$(?:[A-Za-z_\u{80}-\u{10ffff}][#{letter}]*+)?\$/
    # The pieces of a statement: what opens a value, a placeholder, a number, and the words, whose digits stay.
    PIECE = /['"\[\]]|\\[nrt]|#{DOLLAR_TAG}|[$?:][0-9]+|\#?#{NUMBER}|
             [A-Za-z_$@\#\u{80}-\u{10ffff}][#{letter}$@\#]*+(?:\.[0-9][A-Za-z0-9_]*+)?/x

    # what comes before a statement, and what may come after it: SQLAlchemy, Drizzle, MyBatis and Ruby's sqlite3
    WRITTEN = [
      ["[SQL: ", ["]\n", "]\\n"]],
      ["Failed query: ", ["\nparams: ", "\\nparams: "]],
      ["### SQL: ", ["\n###", "\\n###"]],
      [":\n", []],
      [":\\n", []]
    ].freeze
    # the same line break in Ruby's `full_message`, which puts the class of the error before it: more than the contract asks
    FULL_MESSAGE = /: \([A-Z][A-Za-z0-9_:]{0,200}\)(?:\n|\\n)/

    DASH = " - "
    # the first line of the stack, or another one: what the driver said ends before it
    FRAME = /(?:\n|\\n)[#{SPACES}]{1,20}at /
    # a database that did not understand the statement repeats it from the word that is wrong
    QUOTED_NEAR = / near \\?['"]/
    NEAR = /(?= - )[^\n'"]{2,250} near \\?['"]([A-Za-z_]{0,100})/

    # Where the statements of one text start.
    class Starts
      def initialize(text)
        @text = text
        @scanner = StringScanner.new(text)
        @table = @set = @word = -1
      end

      # Does one start at `at`? The table of a `select` comes `before` what follows the statement.
      def at?(at, before = @text.bytesize)
        return update?(at) unless after(START, at)
        return true unless @scanner[1]

        from = @scanner.pos
        return true if after(SELECTED, from)

        @table = DriverText.find(FROM, @text, from) if @table < from
        @table < before
      end

      # The first one from `from` on, `before` what follows the statement, or `limit` when none starts until there. When the
      # database said that it is a statement (`sure`), its first word is enough.
      def first(from, limit, before, sure)
        @word = DriverText.find(FIRST_WORD, @text, from) if @word < from
        while @word < limit
          return @word if StatementText.starts_word?(@text, @word) && (sure || at?(@word, before))

          @word = DriverText.find(FIRST_WORD, @text, @word + 1)
        end
        limit
      end

      private

      def after(pattern, at)
        @scanner.pos = at
        @scanner.skip(pattern)
      end

      # With no assignment further on, there is no reason to read what follows each `update`.
      def update?(at)
        @set = DriverText.find(SET, @text, at) if @set < at
        @set < @text.bytesize && !after(UPDATE, at).nil?
      end
    end

    # The text with the values of its statements hidden, one after the other.
    class Values
      def initialize(text)
        @text = text
        @scanner = StringScanner.new(text)
        @done = 0
      end

      # Hides the values from `from` to `to`, or to the bracket that closes, and says where it stopped. The block says where
      # a value that never closes ends; without it, at the end of the text.
      def hide(from, to, bracket: false, &unclosed)
        depth = 1
        @scanner.pos = from
        while @scanner.skip_until(PIECE)
          at = @scanner.pos
          opening = at - @scanner.matched_size
          break if opening >= to

          case (byte = @text.getbyte(opening))
          when 91 then depth += 1 # [
          when 93 # ]
            depth -= 1
            return at if bracket && depth.zero?
          when 34, 39 then at = quoted(opening, unclosed) # " '
          when 46, 48..57 then at = put(opening, at) # .
          when 35, 36, 58 then at = marked(opening, at, byte, from, unclosed) # # $ :
          end
          @scanner.pos = at
        end
        [to, @done].max
      end

      def to_s = @out ? @out + @text.byteslice(@done, @text.bytesize - @done) : @text

      private

      # Hides what a piece that starts with a mark has, and says what comes after it: `$tag$`, `#7` and `:1`.
      def marked(opening, finish, byte, start, unclosed)
        case byte
        when 35 # #
          following = @text.getbyte(opening + 1)
          following == 46 || following&.between?(48, 57) ? put(opening + 1, finish) : finish
        when 58 # :
          # `a[1:3]`, and not the placeholder `:1`
          opening > start && StatementText.letter?(@text.getbyte(opening - 1)) ? number(opening + 1) : finish
        else
          closed = finish > opening + 1 && @text.getbyte(finish - 1) == 36 # $
          closed ? tagged(opening, @text.byteslice(opening, finish - opening), unclosed) : finish
        end
      end

      # Hides the value of the quote at `opening`, and says what comes after it.
      def quoted(opening, unclosed)
        from = opening + 1
        quote = @text.getbyte(opening)
        to = quote == 39 ? value_end(from) : double_end(opening)
        if to == @text.bytesize
          # the quote that ends an `inspect`, with nothing after it
          return to unless @text.byteindex(IN_VALUE, from)

          to = unclosed.call(from) if unclosed
        end
        put(from, to) if to > from && (quote == 39 || !StatementText.name?(@text, from, to))
        to += 1 if @text.getbyte(to) == 92 && @text.getbyte(to + 1) == 34 # \"
        @text.getbyte(to) == quote ? to + 1 : to
      end

      # The same for `$tag$…$tag$`, with the marks.
      def tagged(opening, tag, unclosed)
        from = opening + tag.bytesize
        close = @text.byteindex(tag, from)
        put(opening, if close then close + tag.bytesize
                     else unclosed ? unclosed.call(from) : @text.bytesize
                     end)
      end

      def number(at)
        @scanner.pos = at
        put(at, at + @scanner.skip(NUMBER))
      end

      def put(from, to)
        (@out ||= +"") << @text.byteslice(@done, from - @done) << REDACTED
        @done = to
      end

      # The end of a value between single quotes: `''` and `\'` are part of it.
      def value_end(from)
        while (at = @text.byteindex(VALUE_STOP, from))
          following = @text.getbyte(at + 1)
          if @text.getbyte(at) == 92 # \
            # only over what the search would stop at: the next byte may be the first of a character
            from = [39, 92].include?(following) ? at + 2 : at + 1
          elsif following == 39 # '
            from = at + 2
          elsif StatementText.closes?(@text, at)
            return at
          else
            from = at + 1
          end
        end
        @text.bytesize
      end

      def double_end(opening)
        escaped = opening.positive? && @text.getbyte(opening - 1) == 92
        @text.byteindex(escaped ? "\\\"" : "\"", opening + 1) || @text.bytesize
      end
    end

    module_function

    # The text without the values of the statements in it.
    def hide(text)
      WRITTEN.each { |start, ends| text = written(text, start, ends) if text.include?(start) }
      text = written(text, FULL_MESSAGE, []) if text.include?(")\n") || text.include?(")\\n")
      text = before_dash(text) if text.include?(DASH)
      text.include?("[") ? in_brackets(text) : text
    end

    # Is what is between double quotes a name, and not the value of who mixed up the quotes?
    def name?(text, from, to) = to - from <= LONGEST_NAME && NAME.match?(text.byteslice(from, to - from))

    # Is it the byte of a letter, a digit, `_` or a character that is not ASCII?
    def letter?(byte)
      !byte.nil? && (byte >= 128 || byte == 95 || byte.between?(48, 57) || byte.between?(65, 90) || byte.between?(97, 122))
    end

    # Does the quote at `at` close the value?
    def closes?(text, at) = !letter?(text.getbyte(at + 1))

    # Does what comes before `at` end with `mark`?
    def after?(text, at, mark) = at >= mark.bytesize && text.byteslice(at - mark.bytesize, mark.bytesize).b == mark.b

    # The values in the statement a library wrote in the text, one kind of library at a time.
    def written(text, start, ends)
      seek = DriverText::Seeker.new(text)
      starts = Starts.new(text)
      values = Values.new(text)
      found = text.byteindex(start)
      while found
        at = start.is_a?(String) ? found + start.bytesize : Regexp.last_match.byteoffset(0)[1]
        # after a colon, only when it is a statement, or what SQLite did not understand
        if ends.any? || starts.at?(at) || after?(text, found, "\": syntax error")
          at = values.hide(at, ends.map { |mark| seek.at(mark, at) }.min || text.bytesize)
        end
        found = text.byteindex(start, at)
      end
      values.to_s
    end

    # knex's `insert into … values ('ana') - duplicate key …`, anywhere in the text.
    def before_dash(text)
      starts = Starts.new(text)
      values = Values.new(text)
      # with none in the text, there is no reason to look for it after each dash
      near = text.match?(QUOTED_NEAR) ? -1 : text.bytesize
      at = 0
      while at < text.bytesize
        finish = DriverText.find(FRAME, text, at)
        following = finish + 1
        dash = text.byteslice(at, finish - at).byterindex(DASH)
        if dash
          dash += at
          near = DriverText.find(NEAR, text, at) if near < at
          sure = near <= dash
          start = starts.first(at, (wrong_word(text, at, near) if sure) || dash, dash, sure)
          following = [following, values.hide(start, dash) { |from| from <= dash ? dash : text.bytesize }].max if start < dash
        end
        at = following
      end
      values.to_s
    end

    # Where the word the database did not understand is first, as a whole word, or `nil`.
    def wrong_word(text, from, near)
      text.byteindex(NEAR, near)
      word = Regexp.last_match[1]
      return if word.empty?

      piece = text.byteslice(from, near - from)
      at = piece.byteindex(word)
      at = piece.byteindex(word, at + 1) until at.nil? || (starts_word?(text, from + at) &&
                                                           !letter?(piece.getbyte(at + word.bytesize)))
      from + at if at
    end

    def starts_word?(text, at)
      return true unless at.positive? && letter?(text.getbyte(at - 1))

      # the last letter of a `\n` written out
      at > 1 && text.getbyte(at - 2) == 92 && [110, 114, 116].include?(text.getbyte(at - 1))
    end

    # Spring's `SQL […]` and `bad SQL grammar […]`, and Hibernate's `[ERROR: …] [select …]`.
    def in_brackets(text)
      starts = Starts.new(text)
      values = Values.new(text)
      found = text.byteindex("[")
      while found
        at = found + 1
        at = values.hide(at, text.bytesize, bracket: true) { |from| last_bracket(text, from) } if opens?(text, found, starts)
        found = text.byteindex("[", at)
      end
      values.to_s
    end

    def opens?(text, found, starts)
      # all of them end with a space
      return false unless found.positive? && text.getbyte(found - 1) == 32
      return true if after?(text, found, "SQL grammar ")
      return !after?(text, found, "executing SQL ") if after?(text, found, "SQL ")

      after?(text, found, "] ") && starts.at?(found + 1)
    end

    # For a quote that never closes: the statement goes up to the last bracket, and what the database said stays.
    def last_bracket(text, from)
      # in a text that was cut, the bracket may be the value's
      return text.bytesize if text.end_with?("…")

      at = text.byterindex("]; ")
      at = text.byterindex("]") if at.nil? || at < from
      return text.bytesize if at.nil? || at < from

      hidden = at == from + REDACTED.bytesize - 1 && text.byteslice(from, REDACTED.bytesize) == REDACTED
      hidden ? text.bytesize : at
    end
  end
end
