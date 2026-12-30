# frozen_string_literal: true

require "strscan"
require_relative "statement_text"

module Fita
  # A document of MongoDB, or of another database like it, without the values in it: the names of the fields stay, with the
  # command and its collection. It is how a span's query (`Tracing::QueryText`) and the log of MongoDB's own drivers
  # (`CommandLog`) are read. Positions are in bytes.
  module Documents
    # What goes out is at most this size, in characters, and what comes after it isn't read (`Redact::MAX_STRING`).
    MAX_OUT = 32 * 1024

    LETTER = "A-Za-z0-9_#{StatementText::WIDE}".freeze
    IN_WORD = "#{LETTER}$@#".freeze
    WORD = /[#{IN_WORD}]+/
    TEXT_STOP = /['"\\]/
    FIELD = /[#{StatementText::SPACES}]*:/
    PLAIN = /(?:[A-Za-z_$@##{StatementText::WIDE}][#{IN_WORD}]*+|[^#{IN_WORD}'".-]|[.-](?![0-9]))+/

    # Of MongoDB, the ones whose first field has the name of the collection: `{"find":"users"}`.
    ON_COLLECTION = <<~NAMES.split.to_h { |name| [name, true] }.freeze
      aggregate collmod collstats compact count create createindexes delete distinct drop dropindexes find
      findandmodify insert listindexes mapreduce reindex update validate
    NAMES
    # The commands of MongoDB, and the names its drivers give to an operation.
    MONGO = <<~NAMES.split.to_h { |name| [name, true] }.merge(ON_COLLECTION).freeze
      aborttransaction authenticate buildinfo bulkwrite committransaction connectionstatus countdocuments
      createcollection createindex createuser currentop dbstats deletemany deleteone dropcollection
      dropdatabase dropindex endsessions estimateddocumentcount explain findone findoneanddelete
      findoneandreplace findoneandupdate getmore getparameter hello hostinfo insertmany insertone ismaster
      killcursors killop listcollections listdatabases ping remove renamecollection replaceone runcommand
      rungetmore saslcontinue saslstart save serverstatus startsession updatemany updateone usersinfo watch
    NAMES

    module_function

    # Is it a command of MongoDB? A word that isn't one is what somebody sent.
    def mongo?(word) = MONGO.key?(word.downcase)
    def on_collection?(word) = ON_COLLECTION.key?(word.downcase)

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

      # Is there a letter, a digit, `_` or a character that is neither ASCII nor a space before `at`?
      def letter_before?(at) = StatementText.letter_before?(@text, at)

      # After the word at `at`, or after the character when there is none.
      def word_end(at)
        finish = after(WORD, at)
        finish > at ? finish : at + 1
      end
    end

    # A command as a document, in JSON or as a language writes it (MongoDB, Elasticsearch).
    class Document < Reader
      private

      def plain = PLAIN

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
    class Command < Document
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
        return [finish, "\"?\""] unless @operation.empty? || Documents.mongo?(field)

        [collection_end(field, finish), nil]
      end

      # Where the name of the collection after the command ends, or `at` when there is none.
      def collection_end(field, at)
        from = after(COLLECTION, at)
        return at if from == at || !Documents.on_collection?(field)

        close = @text.byteindex(@text.byteslice(from - 1, 1), from)
        close && close > from && StatementText.name?(@text, from, close) ? close + 1 : at
      end
    end
  end
end
