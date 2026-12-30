# frozen_string_literal: true

require "strscan"

module Fita
  # The values the app wrote by hand in the statement that a library repeats in its error, or in a log beside it
  # (`contract/driver_text.json`, `statements`): the statement stays, and its values become `[redacted]`. They are looked for
  # only inside it. Positions are in bytes, as in `DriverText`, which calls it. What logs a query is in `QueryLog`.
  module StatementText
    REDACTED = "[redacted]"

    # The spaces, for a character class: the same ones in every language. Ruby's `[[:space:]]` doesn't have U+FEFF, which would
    # hide a name from the search.
    SPACES = " \\t\\n\\v\\f\\r\\u{85}\\u{a0}\\u{1680}\\u{2000}-\\u{200a}\\u{2028}\\u{2029}\\u{202f}\\u{205f}\\u{3000}\\u{feff}"
    # A space inside a line: the ones of the keyboard and the ones a text gets from a page, a document or a phone
    # (`contract/redact.json`, `spaces`).
    SPACE = " \\t\\v\\f\\u{85}\\u{a0}\\u{1680}\\u{2000}-\\u{200a}\\u{2028}\\u{2029}\\u{202f}\\u{205f}\\u{3000}\\u{feff}"

    # What is not ASCII and may be part of a word: everything but those spaces.
    WIDE = "\\u{80}-\\u{84}\\u{86}-\\u{9f}\\u{a1}-\\u{167f}\\u{1681}-\\u{1fff}\\u{200b}-\\u{2027}\\u{202a}-\\u{202e}" \
           "\\u{2030}-\\u{205e}\\u{2060}-\\u{2fff}\\u{3001}-\\u{fefe}\\u{ff00}-\\u{10ffff}"

    letter = "A-Za-z0-9_#{WIDE}"
    # a space, or one written out, as in an `inspect`
    ANY = "(?:[#{SPACES}]|\\\\[nrt])".freeze
    GAP = "#{ANY}{1,20}".freeze
    MAYBE = "#{ANY}{0,20}".freeze
    ENDS = "(?![A-Za-z0-9_])"
    # `"public"."full name"`, users, `shop`.`users`, [users]
    TABLE = "(?:\"[^\"\\n]{1,100}\"|`[^`\\n]{1,100}`|\\[[^\\]\\n]{1,100}\\]|[^#{SPACES}\"`(\\[]){1,300}".freeze
    quoted = "\"[^\"\\n]{1,60}\"|`[^`\\n]{1,60}`|\\[[^\\]\\n]{1,60}\\]"
    ALIASED = "(?:#{GAP}(?:as#{GAP})?(?:[A-Za-z0-9_]{1,60}|#{quoted}))?".freeze
    # What MySQL, SQLite and Postgres take between the first word and the table: `update or ignore t`, `delete quick from t`.
    UPDATE = "update#{GAP}(?:(?:or#{GAP}(?:abort|fail|ignore|replace|rollback)|low_priority|ignore|only)#{GAP}){0,2}".freeze
    DELETE = "delete(?:#{GAP}(?:low_priority|quick|ignore)){0,3}#{GAP}from#{GAP}(?:only#{GAP})?".freeze
    REPLACE = "replace(?:#{GAP}(?:low_priority|delayed))?".freeze
    LONGER = /(?<![A-Za-z0-9_])(?:#{[
      "merge(?=#{GAP}into#{ENDS})",
      "update(?=#{GAP}(?:(?:or|low_priority|ignore|only)#{ENDS}|[^\\n]{1,300}?(?<![A-Za-z0-9_])join#{ENDS}))",
      "delete(?=#{GAP}(?:low_priority|quick|ignore|from#{GAP}only)#{ENDS})",
      "replace(?=#{GAP}(?:low_priority|delayed)#{ENDS})",
      "insert(?=#{GAP}(?:[A-Za-z0-9_]{1,20}#{GAP}){0,3}into#{GAP}[^#{SPACES}]{1,300}#{GAP}as#{ENDS})"
    ].join("|")})/i
    # MySQL's `do`, which runs a function and gives nothing back
    DO = "do#{GAP}(?:cast|convert|sleep|get_lock|release_lock|json_[A-Za-z0-9_]{1,30})\\(".freeze

    # The beginning of a statement. The first word is not enough: "select a plan" and "update the app" are not one.
    START = /#{MAYBE}(?:#{[
      "(?:insert(?:#{GAP}[A-Za-z0-9_]{1,20}){0,3}|#{REPLACE})#{GAP}into#{GAP}#{TABLE}#{MAYBE}" \
      "(?:\\(|(?:as|values|select|with|default|set|overriding)#{ENDS})",
      "merge#{GAP}into#{GAP}#{TABLE}#{ALIASED}#{GAP}using#{ENDS}",
      "#{DELETE}#{TABLE}#{ALIASED}#{GAP}(?:where|using|order|limit|returning)#{ENDS}",
      "with#{GAP}(?:recursive#{GAP})?#{TABLE}#{MAYBE}(?:\\([^()]{1,1000}\\)#{MAYBE})?as#{MAYBE}" \
      "(?:(?:not#{GAP})?materialized#{MAYBE})?\\(",
      DO,
      "call#{GAP}[A-Za-z0-9_.]{1,300}\\(",
      "(?:create|alter)#{GAP}(?:user|role)#{GAP}[^\\n]{1,300}?(?:password|identified)#{ENDS}",
      "(select)(?=#{ANY})"
    ].join("|")})/i
    # an assignment, and the `update` that has one
    SET = /set#{GAP}[^#{SPACES}=]{1,300}#{MAYBE}=/i
    ASSIGNS = /#{MAYBE}update#{GAP}[^\n]{1,300}?#{GAP}#{SET}/i
    # What a `select` starts with when it reads from no table: a literal, a function or an operation.
    SELECTED = /#{GAP}(?:#{[
      "\\\\?['\"$]",
      "\\(#{MAYBE}(?:['\"0-9(]|select#{ENDS})",
      "[0-9](?>[A-Za-z0-9_.]{0,300})(?:#{MAYBE}(?:[,)]|::)|#{GAP}(?:as#{ENDS}|[-+*/%]#{GAP}['\"0-9]))",
      "(?>[A-Za-z0-9_.]{1,300})(?:#{MAYBE}(?:[,(=<>|]|!=|::)|#{GAP}[+*/%~]#{GAP})"
    ].join("|")})/i
    FROM = /#{ANY}from#{GAP}["`\[(\\A-Za-z_#{WIDE}]/i
    FIRST_WORD = /(?:insert|replace|merge|update|delete|with|do|call|create|alter|select)(?=#{ANY})/i

    # what a quote is part of the value before: `'O'Brien'`, which nobody escaped
    IN_VALUE = /[#{letter}]/
    WIDE_AT = /\G[#{WIDE}]/
    VALUE_STOP = { 39 => /['\\]/, 34 => /["\\]/ }.freeze
    NAME = /\A[A-Za-z0-9_.$ -]{0,300}\z/
    # how long a name is, at most
    LONGEST_NAME = 300
    # with the exponent and its sign, except in a hexadecimal
    NUMBER = /0[xX][A-Za-z0-9_.]*+|\.?[0-9](?:[A-Za-z0-9_.]*[eE][+-][0-9]++|[A-Za-z0-9_.]*+)/
    DOLLAR_TAG = /\$(?:[A-Za-z_#{WIDE}][#{letter}]*+)?\$/
    # The pieces of a statement: what opens a value, a placeholder, a number, and the words, whose digits stay.
    PIECE = /['"\[\]{]|\\[nrt]|#{DOLLAR_TAG}|[$?:][0-9]+|\#?#{NUMBER}|
             [A-Za-z_$@\##{WIDE}][#{letter}$@\#]*+(?:\.[0-9][A-Za-z0-9_]*+)?/x

    # What Go puts between the statement and the error: `insert …: Error 1062 (23000): Duplicate entry …`.
    SAID = /:[ ](?=Error[ ][0-9]{4}(?:[ ]\([A-Za-z0-9_]{5}\))?:[ ]|ERROR:[ ]|ERROR[ ][0-9]{4}[ ]|pq:[ ]|SQLSTATE\[|
             SQL[ ]logic[ ]error|near[ ]"|no[ ]such[ ](?:table|column):[ ]|
             (?:UNIQUE|NOT[ ]NULL|CHECK|FOREIGN[ ]KEY)[ ]constraint[ ]failed)/x
    # The list or the object with the parameters: ` [["email", "ana"]]`, ` ["ana", 7]`, ` {"bindings": […]}`. A name of SQL
    # Server is between brackets too, and starts with a letter: `from [users]`.
    PARAMETERS = /[#{SPACES}](?:\[(?=[#{SPACES}]{0,20}(?:\\?["'`]|[0-9\[{(<~%\#-]|(?:nil|null|none|true|false)#{ENDS}))|
                   \{(?=[#{SPACES}]{0,20}\\?["']))/ix
    # What a mobile app writes before the list, whose values may have no quotes: `… = ? args: [ana, 41]`
    LABEL = /[^A-Za-z0-9_](?:args|bindArgs|arguments|params|parameters|bindings)[#{SPACES}]{0,2}(?::|=>?)?[#{SPACES}]{0,2}\z/i
    # its size at most, in bytes, with a character before it
    LABEL_SIZE = 40
    # The mark of a parameter: `?`, `$1`, `%s`, `%(name)s`, `:name`, `@name`.
    PLACEHOLDER = /\?|\$[0-9]|%s|%\([A-Za-z0-9_]|[#{SPACES}(=,]:[a-z]|@[A-Za-z0-9_]/i
    # The name of a table, and what opens it.
    # a table between backticks may have those words before it, and none is a name between them
    UPDATED = /#{UPDATE}\\?`/i
    TABLE_AT = /(?<![A-Za-z0-9_])(?:from|into|update|join|table)#{GAP}/i
    STARTS_WITH_SPACE = /\A[#{SPACES}]/
    # how long the query took
    TOOK = /[0-9]+(?:\.[0-9]+)?(?:ms|[uµμn]?s)(?![#{letter}])/
    AFTER_ESCAPE = /(?:\A|[^A-Za-z0-9_$])escape#{ANY}{0,20}\z/i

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
    NEAR = /(?= - |: (?:Error [0-9]|ERROR|pq: |near ))[^\n'"]{1,250} near \\?['"]([A-Za-z_]{0,100})/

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
        @set < @text.bytesize && !after(ASSIGNS, at).nil?
      end
    end

    # The text with the values of its statements hidden. In `mysql`, what is between double quotes is a text, and never a name,
    # and so it is where the table's name is between backticks.
    class Values
      def initialize(text, mysql: false)
        @text = text
        @mysql = mysql
        # is what is between double quotes a text, in the statement being read?
        @texts = mysql
        @scanner = StringScanner.new(text)
        @seek = DriverText::Seeker.new(text)
        @hidden = []
      end

      # Hides the values from `from` to `to`, or to the bracket that closes, and says where it stopped. The block says where
      # a value that never closes ends; without it, at the end of the text. A `log` has the parameters written after the
      # query, and how long it took. With `texts`, the ORM writes its values between double quotes, unless its names are:
      # where the table is between them. `start` is where the statement starts, when `from` is further on.
      def hide(from, to, bracket: false, log: false, texts: false, start: from, &unclosed)
        @texts = texts?(start, to, texts) unless @mysql
        depth = 1
        last = from
        @scanner.pos = from
        while @scanner.skip_until(PIECE)
          at = @scanner.pos
          opening = at - @scanner.matched_size
          break if opening >= to

          case (byte = @text.getbyte(opening))
          when 91, 123 # [ {
            if log && parameters?(opening, start) then at = parameters(opening)
            elsif byte == 91 then depth += 1
            end
          when 93 # ]
            depth -= 1
            return at if bracket && depth.zero?
          when 34, 39 then at = quoted(opening, unclosed) # " '
          when 46, 48..57 then at = (took(opening) if log) || cover(opening, at) # .
          when 35, 36, 58 then at = marked(opening, at, byte, from, unclosed) # # $ :
          end
          @scanner.pos = last = at
        end
        [to, last].max
      end

      # Hides everything from `from` to `to`, and gives `to`.
      def cover(from, to)
        @hidden << [from, to] if to > from
        to
      end

      def to_s
        return @text if @hidden.empty?

        out = +""
        done = 0
        # one rule may hide again what another one hid, or a piece of it, and that never comes back
        @hidden.sort.each do |from, to|
          out << @text.byteslice(done, from - done) << REDACTED if from >= done
          done = to if to > done
        end
        out << @text.byteslice(done, @text.bytesize - done)
      end

      private

      def texts?(start, to, texts)
        table = @seek.at(TABLE_AT, start)
        name = StatementText.before_table(@text, table) if table < to
        name == 96 || (texts && name != 34) # ` "
      end

      # Do the parameters of the statement that starts at `start` open at `opening`?
      def parameters?(opening, start)
        return false unless opening.positive?

        @scanner.pos = StatementText.character_before(@text, opening)
        return true if @scanner.match?(PARAMETERS)
        return false unless @text.getbyte(opening) == 91 # [

        from = [start, opening - LABEL_SIZE].max
        @text.byteslice(from, opening - from).scrub("").match?(LABEL) && @seek.at(PLACEHOLDER, start) < opening
      end

      # Hides the parameters after the bracket at `opening`, up to what closes the last of them in the line, or in the text
      # for an `inspect` in more than one. Past the end of the statement too: what looks like one may be in a parameter.
      def parameters(opening)
        from = opening + 1
        line = @text.byteslice(from, 4).scrub("").match?(STARTS_WITH_SPACE) ? nil : @text.byteindex("\n", from)
        line ||= @text.bytesize
        finish = StatementText.last_in(@text, @text.getbyte(opening) == 91 ? "]" : "}", from, line) || line
        cover(from, finish)
        [finish + 1, @text.bytesize].min
      end

      # The end of the time at `at`, or `nil`.
      def took(at)
        @scanner.pos = at
        size = @scanner.match?(TOOK)
        at + size if size
      end

      # Hides what a piece that starts with a mark has, and says what comes after it: `$tag$`, `#7` and `:1`.
      def marked(opening, finish, byte, start, unclosed)
        case byte
        when 35 # #
          following = @text.getbyte(opening + 1)
          following == 46 || following&.between?(48, 57) ? cover(opening + 1, finish) : finish
        when 58 # :
          # `a[1:3]`, and not the placeholder `:1`
          opening > start && StatementText.letter_before?(@text, opening) ? number(opening + 1) : finish
        else
          closed = finish > opening + 1 && @text.getbyte(finish - 1) == 36 # $
          closed ? tagged(opening, @text.byteslice(opening, finish - opening), unclosed) : finish
        end
      end

      # Hides the value of the quote at `opening`, and says what comes after it.
      def quoted(opening, unclosed)
        from = opening + 1
        quote = @text.getbyte(opening)
        literal = quote == 39 || @texts
        escaped = quote == 34 && opening.positive? && @text.getbyte(opening - 1) == 92
        to = (escaped ? escaped_end(opening, literal) : quoted_end(from, quote, literal)) || @text.bytesize
        if to == @text.bytesize
          # the quote that ends an `inspect`, with nothing after it
          return to unless @text.byteindex(IN_VALUE, from)

          to = unclosed.call(from) if unclosed
        end
        cover(from, to) if literal || !StatementText.name?(@text, from, to)
        to += 1 while escaped && @text.getbyte(to) == 92
        @text.getbyte(to) == quote ? to + 1 : to
      end

      # The same for `$tag$…$tag$`, with the marks.
      def tagged(opening, tag, unclosed)
        from = opening + tag.bytesize
        close = @text.byteindex(tag, from)
        finish = close + tag.bytesize if close
        cover(opening, finish || unclosed&.call(from) || @text.bytesize)
      end

      def number(at)
        @scanner.pos = at
        cover(at, at + @scanner.skip(NUMBER))
      end

      # Where what is between quotes from `from` on ends, if it does.
      def quoted_end(from, quote, literal) = literal ? value_end(from, quote) : @text.byteindex("\"", from)

      # The same where the quote at `opening` has backslashes before it.
      def escaped_end(opening, literal)
        from = opening + 1
        if literal
          # in a JSON, a quote of the value has more backslashes than the one that ends it
          mark = opening
          mark -= 1 while mark.positive? && @text.getbyte(mark - 1) == 92
          to = Redact.quoted_end(@text, from, @text.byteslice(mark, from - mark))
          return to && (to - (from - mark))
        end
        to = @text.byteindex("\\\"", from)
        to -= 1 while to && to > from && @text.getbyte(to - 1) == 92
        to
      end

      # The end of a value between quotes: `''` and `\'` are part of it.
      def value_end(from, quote)
        return from + 1 if StatementText.escape_mark?(@text, from, quote)

        stop = VALUE_STOP[quote]
        while (at = @text.byteindex(stop, from))
          following = @text.getbyte(at + 1)
          if @text.getbyte(at) == 92 # \
            # only over what the search would stop at: the next byte may be the first of a character
            from = [quote, 92].include?(following) ? at + 2 : at + 1
          elsif following == quote
            from = at + 2
          elsif StatementText.closes?(@text, at)
            return at
          else
            from = at + 1
          end
        end
        @text.bytesize
      end
    end

    module_function

    # `like '%a%' escape '\'`: right after that word, the backslash is the whole value, and escapes no quote.
    def escape_mark?(text, from, quote)
      return false unless text.getbyte(from) == 92 && text.getbyte(from + 1) == quote && text.getbyte(from + 2) != quote

      size = [from - 1, 50].min
      text.byteslice(from - 1 - size, size).scrub("").match?(AFTER_ESCAPE)
    end

    # The text without the values of the statements in it. With `sentences`, each search stops at the first statement that
    # comes after one of them (`DriverText::Sentences`).
    def hide(text, mysql, sentences = nil)
      WRITTEN.each { |start, ends| text = written(text, start, ends, mysql, sentences) if text.include?(start) }
      text = written(text, FULL_MESSAGE, [], mysql, sentences) if text.include?(")\n") || text.include?(")\\n")
      text = before_error(text, mysql, sentences) if text.include?(DASH) || (text.include?(": ") && text.match?(SAID))
      text.include?(" [") ? in_brackets(text, mysql, sentences) : text
    end

    # The text with `x` in the place of the first word of a `merge` and of the statements with more words than the plain ones.
    def blank_words(text) = text.gsub(LONGER) { |word| "x" * word.size }

    # What comes before the name of the table that `TABLE_AT` found at `at`: a quote, or something else.
    def before_table(text, at)
      return 96 if text.byteindex(UPDATED, at) == at

      text.byteindex(TABLE_AT, at)
      finish = Regexp.last_match.byteoffset(0)[1]
      text.getbyte(text.getbyte(finish) == 92 ? finish + 1 : finish)
    end

    # Is the name of the query's first table between backticks?
    def backticks?(text)
      at = DriverText.find(TABLE_AT, text, 0)
      at < text.bytesize && before_table(text, at) == 96
    end

    # The last `mark` between `from` and `to`, or `nil`. It reads nothing before `from`: a mark that isn't there would be
    # looked for up to the beginning of the text, each time.
    def last_in(text, mark, from, to)
      at = text.byteslice(from, to - from).byterindex(mark) if to > from
      at && (from + at)
    end

    # Is what is between double quotes a name, and not the value of who mixed up the quotes?
    def name?(text, from, to) = to - from <= LONGEST_NAME && NAME.match?(text.byteslice(from, to - from))

    # Is there a letter, a digit, `_` or a character that is neither ASCII nor a space at `at`?
    def letter?(text, at)
      byte = text.getbyte(at)
      return false if byte.nil?
      return !text.byteindex(WIDE_AT, at).nil? if byte >= 128

      byte == 95 || byte.between?(48, 57) || byte.between?(65, 90) || byte.between?(97, 122)
    end

    # Where the character before `at` starts.
    def character_before(text, at)
      at -= 1
      at -= 1 while at.positive? && text.getbyte(at) & 0xC0 == 0x80
      at
    end

    def letter_before?(text, at) = at.positive? && letter?(text, character_before(text, at))

    # Does the quote at `at` close the value?
    def closes?(text, at) = !letter?(text, at + 1)

    # Is `mark` at `at`?
    def at?(text, at, mark) = text.byteslice(at, mark.bytesize).b == mark.b

    # Does what comes before `at` end with `mark`?
    def after?(text, at, mark) = at >= mark.bytesize && text.byteslice(at - mark.bytesize, mark.bytesize).b == mark.b

    # The values in the statement a library wrote in the text, one kind of library at a time.
    def written(text, start, ends, mysql, sentences)
      seek = DriverText::Seeker.new(text)
      starts = Starts.new(text)
      values = Values.new(text, mysql: mysql)
      after = sentences&.of(text)
      last = 0
      found = text.byteindex(start)
      while found
        at = start.is_a?(String) ? found + start.bytesize : Regexp.last_match.byteoffset(0)[1]
        break if after&.any?(last, found)

        # after a colon, only when it is a statement, or what SQLite did not understand
        if ends.any? || starts.at?(at) || after?(text, found, "\": syntax error")
          at = values.hide(at, ends.map { |mark| seek.at(mark, at) }.min || text.bytesize)
        end
        last = at
        found = text.byteindex(start, at)
      end
      values.to_s
    end

    # knex's `insert into … values ('ana') - duplicate key …`, anywhere in the text, and the same with a colon in the place of
    # the dash when what comes after it is a database's error.
    def before_error(text, mysql, sentences = nil, to_last: false)
      starts = Starts.new(text)
      values = Values.new(text, mysql: mysql)
      after = sentences&.of(text)
      # with none in the text, there is no reason to look for it after each one
      near = text.match?(QUOTED_NEAR) ? -1 : text.bytesize
      said = DriverText.find(SAID, text, 0)
      at = 0
      while at < text.bytesize
        finish = DriverText.find(FRAME, text, at)
        following = finish + 1
        dash = last_in(text, DASH, at, finish) || -1
        colon = -1
        while said < finish
          colon = said if said >= at
          said = DriverText.find(SAID, text, said + 1)
        end
        last = [dash, colon].max
        if last >= 0
          near = DriverText.find(NEAR, text, at) if near < at
          said_near = near <= last
          wrong = said_near ? wrong_word(text, at, near) : nil
          sure = said_near && text.getbyte(near) == 32
          start = starts.first(at, wrong || last, last, sure)
          stop = to_last || colon <= start ? last : colon
          break if start < stop && after&.any?(at, start)

          following = [following, values.hide(start, stop) { |from| from <= stop ? stop : text.bytesize }].max if start < stop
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
                                                           !letter?(piece, at + word.bytesize))
      from + at if at
    end

    def starts_word?(text, at)
      return true unless letter_before?(text, at)

      # the last letter of a `\n` written out
      at > 1 && text.getbyte(at - 2) == 92 && [110, 114, 116].include?(text.getbyte(at - 1))
    end

    # Spring's `SQL […]` and `bad SQL grammar […]`, and Hibernate's `[ERROR: …] [select …]`.
    def in_brackets(text, mysql, sentences)
      starts = Starts.new(text)
      values = Values.new(text, mysql: mysql)
      after = sentences&.of(text)
      last = 0
      # with the space that comes before each of them: a text full of brackets costs one search
      found = text.byteindex(" [")
      while found
        at = found + 2
        if opens?(text, found, starts)
          break if after&.any?(last, found + 1)

          at = last = values.hide(at, text.bytesize, bracket: true) { |from| last_bracket(text, from) }
        end
        found = text.byteindex(" [", at)
      end
      values.to_s
    end

    def opens?(text, found, starts)
      return true if after?(text, found, "SQL grammar")
      return !after?(text, found, "executing SQL") if after?(text, found, "SQL")

      after?(text, found, "]") && starts.at?(found + 2)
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
