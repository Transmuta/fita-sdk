# frozen_string_literal: true

require "strscan"
require_relative "commands"

module Fita
  module Tracing
    # The query of a database span (`db.query.text`, `db.statement`) without the values written in it
    # (`contract/driver_text.json`, `queries`): the app writes some by hand, and some instrumentations put each parameter in
    # the place of its placeholder. What the query does stays: the words, the names and the placeholders.
    #
    # It goes forward over the text, once, and an end that isn't there takes everything up to the end. Positions are in bytes.
    module QueryText
      ATTRIBUTES = %w[db.query.text db.statement].freeze
      OPERATIONS = %w[db.operation.name db.operation].freeze
      # The systems by how their name starts, as in the contract.
      LIKE_MYSQL = %w[mysql mariadb bigquery gcp.bigquery neo4j].freeze
      PLAIN_BACKSLASH = %w[postgres sqlite mssql microsoft.sql_server oracle cockroachdb db2 ibm.db2 h2 hsqldb derby].freeze
      DOCUMENT = %w[elasticsearch opensearch dynamodb aws.dynamodb couchdb].freeze
      COMMAND = %w[redis valkey memcached].freeze

      # What goes out is at most this size, in characters, and what comes after it isn't read.
      MAX_OUT = Redact::MAX_STRING

      LETTER = "A-Za-z0-9_\\u{80}-\\u{10ffff}"
      IN_WORD = "#{LETTER}$@#".freeze
      WORD = /[#{IN_WORD}]+/
      PLACEHOLDER = /[$?:][0-9]+/
      PREFIX = /\A(?:[enxb]|n?q)\z/i
      TEXT_STOP = /['"\\]/
      COMMENT_MARK = %r{/\*|\*/}
      FIELD = /[#{StatementText::SPACES}]*:/
      CHARACTER = /./m
      PAIRS = { "[" => "]", "(" => ")", "<" => ">", "{" => "}" }.freeze

      # What stays as it is and only has to be passed over, many pieces at once: a word that no text comes right after, the
      # signs, and what looks like the start of something else and isn't.
      plain = lambda do |first|
        %r{(?:(?:#{first})[#{IN_WORD}]*+(?!['&])|[^#{IN_WORD}'"`/.:?-]|\.(?![0-9])|:(?![0-9])|\?[0-9]*+|-(?!-)|/(?!\*))+}
      end
      PLAIN = plain.call("[A-Za-z_@\\u{80}-\\u{10ffff}]|#(?![0-9])")
      PLAIN_MYSQL = plain.call("[A-Za-z_@\\u{80}-\\u{10ffff}]")
      PLAIN_DOCUMENT = /(?:[A-Za-z_$@#\u{80}-\u{10ffff}][#{IN_WORD}]*+|[^#{IN_WORD}'".-]|[.-](?![0-9]))+/

      COMMAND_START = /\A[#{StatementText::SPACES}]*([A-Za-z][A-Za-z0-9_.-]{0,29})(?![^#{StatementText::SPACES}])(?:[#{StatementText::SPACES}]+([A-Za-z][A-Za-z_-]{0,39}:)?)?/
      HIDDEN_COMMAND = /\A([A-Za-z][A-Za-z0-9_.-]{0,29})(?: \?)*+\z/
      IS_DOCUMENT = /\A[#{StatementText::SPACES}]*[{\[]/
      # the command of MongoDB as a text: `find users {…}`, `users.find({…})`
      FIRST_WORD = /\A[#{StatementText::SPACES}]*([^#{StatementText::SPACES}{\[]+)/

      module_function

      # The name and the attributes of a span, without the values of its query.
      def hide_span(name, attributes)
        system = (attributes["db.system.name"] || attributes["db.system"]).then { |said| said.is_a?(String) ? said.downcase : "" }
        known = known_by(system)
        queries = texts(attributes, ATTRIBUTES)
        operations = known ? texts(attributes, OPERATIONS) : {}
        return [name, attributes] if queries.empty? && operations.empty?

        operation = operations.values.first
        name = Redact.utf8(name)
        # some instrumentations name the span after the beginning of the query
        name = hide(name, system, operation:) if name.match?(/['"]/) || queries.values.any? { |query| query.start_with?(name) }
        if known
          name, *hidden = without(unknown(known, operations.values, queries.values), [name, *operations.values])
          operations = operations.keys.zip(hidden).to_h
        end
        queries = queries.transform_values { |query| hide(query, system, operation:) }
        [name, { **attributes, **operations, **queries }]
      end

      # Says whether a word is a command of the system, or is `nil` when it has none.
      def known_by(system)
        return Commands.method(:redis?) if system.start_with?(*COMMAND)

        Commands.method(:mongo?) if system.start_with?("mongodb")
      end

      def texts(attributes, keys)
        keys.select { |key| attributes[key].is_a?(String) }.to_h { |key| [key, Redact.utf8(attributes[key])] }
      end

      # The words of the operations that are no command: it is what somebody sent. In the systems like Redis, the first word
      # of the query too.
      def unknown(known, operations, queries)
        words = operations.flat_map { |text| text.split(/[#{StatementText::SPACES}]+/) }
        words += queries.filter_map { |query| query[0, MAX_OUT][/[^#{StatementText::SPACES}]+/] } if known.name == :redis?
        words.uniq.reject { |word| ["", "?"].include?(word) || known.call(word) }
      end

      # The texts with each of the words, as it is written, in capitals and in small letters, as `?` where it is a whole word.
      def without(words, texts)
        words.flat_map { |word| [word, word.upcase, word.downcase] }.uniq.reduce(texts) do |now, word|
          pattern = /(?<![#{LETTER}])#{Regexp.escape(word)}(?![#{LETTER}])/
          now.map { |text| text.gsub(pattern, "?") }
        end
      end

      # The query without the values in it. `system` is the span's `db.system.name`, or `db.system`, and `operation` what it
      # says the query does.
      def hide(query, system, max = MAX_OUT, operation: nil)
        text = Redact.utf8(query)
        name = system.downcase
        return command(text) if name.start_with?(*COMMAND)

        document = text.match?(IS_DOCUMENT)
        if name.start_with?("mongodb")
          return document ? MongoDocument.new(text, max, operation.to_s).to_s : mongo_text(text, max)
        end
        return Document.new(text, max).to_s if document || name.start_with?(*DOCUMENT)

        Sql.new(text, max, name).to_s
      end

      def command(text)
        lines = text.length <= MAX_OUT ? text.split("\n", -1) : []
        return text if lines.any? && lines.all? { |line| (found = HIDDEN_COMMAND.match(line)) && Commands.redis?(found[1]) }

        found = COMMAND_START.match(text)
        return "?" unless found && Commands.redis?(found[1])

        name = found[1]
        prefix = found[2]
        return name if prefix.nil? && !found.post_match.match?(/[^#{StatementText::SPACES}]/)

        "#{name} #{prefix unless name.casecmp?("auth")}?"
      end

      # What is not a command becomes `?`.
      def mongo_text(text, max)
        found = FIRST_WORD.match(text)
        name = found && found[1].partition("(").first.rpartition(".").last
        return Document.new(text, max).to_s if name.nil? || Commands.mongo?(name)

        "?#{Document.new(found.post_match, max)}"
      end

      # The text with each value replaced. `piece` says where the one at a position ends and, when it isn't to stay, what goes
      # in its place.
      class Reader
        def initialize(text, max)
          @text = text
          @size = text.bytesize
          @scanner = StringScanner.new(text)
          @max = max
        end

        def to_s
          out = +""
          done = at = 0
          # a character has up to 4 bytes
          while out.bytesize + at - done <= @max * 4
            at = after(plain, at)
            break if at >= @size

            finish, instead = piece(at)
            if instead
              out << @text.byteslice(done, at - done) << instead
              done = finish
            end
            at = finish
          end
          out << @text.byteslice(done, at - done)
          out.length > @max ? out[0, @max + 1] : out
        end

        private

        # The end of what `pattern` matches at `at`, or `at` when it doesn't.
        def after(pattern, at)
          return at if at >= @size

          @scanner.pos = at
          at + (@scanner.skip(pattern) || 0)
        end

        # After the first `mark` from `from` on, or the end of the text.
        def past(mark, from) = (at = @text.byteindex(mark, from)) ? at + mark.bytesize : @size

        def digit?(at) = (byte = @text.getbyte(at)) && byte.between?(48, 57)

        # Is it the byte of a letter, a digit, `_` or a character that is not ASCII at `at`?
        def letter?(at) = !at.negative? && StatementText.letter?(@text.getbyte(at))

        # After the word at `at`, or after the character when there is none.
        def word_end(at)
          finish = after(WORD, at)
          finish > at ? finish : at + 1
        end
      end

      # A query in SQL, or in a language that writes its values like it.
      class Sql < Reader
        def initialize(text, max, system)
          super(text, max)
          @mysql = system.start_with?(*LIKE_MYSQL)
          # does a backslash escape a quote in this database? `nil` when nobody said which one it is
          @escapes = if @mysql then true
                     elsif system.start_with?(*PLAIN_BACKSLASH) then false
                     end
        end

        private

        def plain = @mysql ? PLAIN_MYSQL : PLAIN

        def piece(at)
          case (byte = @text.getbyte(at))
          when 48..57 then [after(StatementText::NUMBER, at), "?"]
          when 39, 34, 96 then quoted(at, byte) # ' " `
          when 45, 35, 47 then comment(at, byte) || word(at) # - # /
          when 36, 63, 58 then placeholder(at, byte) || word(at) # $ ? :
          when 46 then number_after_dot(at)
          else word(at)
          end
        end

        def quoted(at, byte)
          return [text_end(at + 1, byte, @escapes), "?"] if byte == 39 || (byte == 34 && @mysql)

          finish = @text.byteindex(byte.chr, at + 1) or return [@size, "?"]
          name = finish == at + 1 || StatementText.name?(@text, at + 1, finish)
          [finish + 1, name ? nil : "?"]
        end

        def comment(at, byte)
          following = @text.getbyte(at + 1)
          if byte == 47 # /
            return unless following == 42 # *

            finish = comment_end(at + 2)
            closed = finish >= at + 4 && @text.byteslice(finish - 2, 2) == "*/"
            return [finish, closed ? "/*?*/" : "/*?"]
          end
          if byte == 35 # #
            return [line_end(at), "#?"] if @mysql

            # `#tmp1` is a name in SQL Server, and `#7` isn't in any
            return digit?(at + 1) ? [after(StatementText::NUMBER, at + 1), "#?"] : nil
          end
          return if following != 45 || (@mysql && after(/[^#{StatementText::SPACES}]/, at + 2) > at + 2)

          [line_end(at), @mysql ? "-- ?" : "--?"]
        end

        def placeholder(at, byte)
          return if byte == 58 && letter?(at - 1) # :

          finish = after(PLACEHOLDER, at)
          return [finish, nil] if finish > at
          return if byte != 36 # $

          tag = after(StatementText::DOLLAR_TAG, at)
          [past(@text.byteslice(at, tag - at), tag), "?"] if tag > at
        end

        def number_after_dot(at)
          return [at + 1, nil] unless digit?(at + 1)
          # `users.2fa`: the name goes on
          return [word_end(at + 1), nil] if letter?(at - 1) || (at.positive? && [34, 96, 93].include?(@text.getbyte(at - 1)))

          [after(StatementText::NUMBER, at), "?"]
        end

        # A word, or a text with a prefix: `E'…'`, `U&'…'` and Oracle's `q'[…]'`.
        def word(at)
          finish = word_end(at)
          name = finish - at <= 2 ? @text.byteslice(at, finish - at) : ""
          following = @text.getbyte(finish)
          if following == 38 && name.casecmp?("u") && @text.getbyte(finish + 1) == 39 # &'
            return [text_end(finish + 2, 39, @escapes), "?"]
          end
          return [finish, nil] unless following == 39 && PREFIX.match?(name)
          return [own_quotes_end(finish + 1), "?"] if name.downcase.end_with?("q")

          [text_end(finish + 1, 39, name.casecmp?("e") || @escapes), "?"]
        end

        def own_quotes_end(at)
          from = after(CHARACTER, at)
          opening = @text.byteslice(at, from - at)
          past("#{PAIRS.fetch(opening, opening)}'", from)
        end

        def line_end(at) = @text.byteindex("\n", at) || @size

        # After the quote that closes the text that starts at `from`.
        def text_end(from, quote, escapes)
          while (at = @text.byteindex(TEXT_STOP, from))
            from = at + 1
            following = @text.getbyte(from)
            if @text.getbyte(at) == 92 # \
              # where this text ends depends on the database, and nobody said which one it is
              return @size if escapes.nil? && following == quote

              # only over what the search would stop at: the next byte may be the first of a character
              from += 1 if following == 92 ? escapes != false : escapes && [34, 39].include?(following)
            elsif @text.getbyte(at) == quote
              return from if following != quote && StatementText.closes?(@text, at)

              from += 1 if following == quote
            end
          end
          @size
        end

        # The end of a comment, which may have others inside it.
        def comment_end(from)
          depth = 1
          while (at = @text.byteindex(COMMENT_MARK, from))
            from = at + 2
            depth += @text.getbyte(at) == 47 ? 1 : -1
            return from if depth.zero?
          end
          @size
        end
      end

      # A command as a document, in JSON or as a language writes it (MongoDB, Elasticsearch).
      class Document < Reader
        private

        def plain = PLAIN_DOCUMENT

        def piece(at)
          byte = @text.getbyte(at)
          return text(at, byte) if [34, 39].include?(byte) # " '

          finish = after(StatementText::NUMBER, byte == 45 ? at + 1 : at) # -
          finish > at + 1 || digit?(at) ? [finish, "\"?\""] : [word_end(at), nil]
        end

        def text(at, quote)
          finish, field = text_of(at, quote)
          [finish, field ? nil : "\"?\""]
        end

        # The end of the text that starts at `at` and, when it is the name of a field, that name.
        def text_of(at, quote)
          finish = at + 1
          while (finish = @text.byteindex(TEXT_STOP, finish)) && (found = @text.getbyte(finish)) != quote
            escaped = found == 92 && [34, 39, 92].include?(@text.getbyte(finish + 1))
            finish += escaped ? 2 : 1
          end
          return [@size, nil] unless finish

          field = finish > at + 1 && after(FIELD, finish + 1) > finish + 1 && StatementText.name?(@text, at + 1, finish)
          [finish + 1, field ? @text.byteslice(at + 1, finish - at - 1) : nil]
        end
      end

      # A command of MongoDB as a document: its first field is the name of the command. `operation` is what the span says it
      # does, or an empty text.
      class MongoDocument < Document
        FIRST_TEXT = /[#{StatementText::SPACES}{\[]*(?=["'])/
        COLLECTION = /[#{StatementText::SPACES}]*:[#{StatementText::SPACES}]*["']/

        def initialize(text, max, operation)
          super(text, max)
          @operation = operation
          @first = @scanner.skip(FIRST_TEXT)
        end

        private

        def text(at, quote)
          return super unless at == @first

          finish, field = text_of(at, quote)
          return [finish, "\"?\""] unless field
          return [finish, nil] unless [field, ""].include?(@operation)
          # a command that isn't one is what somebody sent
          return [finish, "\"?\""] unless @operation.empty? || Commands.mongo?(field)

          [collection_end(field, finish), nil]
        end

        # Where the name of the collection after the command ends, or `at` when there is none.
        def collection_end(field, at)
          from = after(COLLECTION, at)
          return at if from == at || !Commands.on_collection?(field)

          close = @text.byteindex(@text.byteslice(from - 1, 1), from)
          close && close > from && StatementText.name?(@text, from, close) ? close + 1 : at
        end
      end
    end
  end
end
