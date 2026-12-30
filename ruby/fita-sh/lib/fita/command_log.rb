# frozen_string_literal: true

require "json"
require_relative "documents"
require_relative "edits"

module Fita
  # What MongoDB's own drivers log of each command, with their log at debug (`contract/command_log.json`): the whole of it in
  # `command`, and what came back in `reply`, each a document in JSON. The command and the names of the fields stay, as in a
  # span's query, and each value becomes `?`. The driver cuts a long one, and nothing there says where a value ends: a
  # document that is not whole goes whole, and so does the one of the mongo gem, which is not JSON.
  #
  # The names come from MongoDB's specification, which every driver follows. An app also has a `command` of its own: what says
  # that it is this log is `commandName` beside a `requestId` that is a number. Positions are in bytes.
  module CommandLog
    REDACTED = StatementText::REDACTED

    # what is between a name and its value: `command: '{`, `command{`, and `\\\"command\\\":\\\"{`, some levels down
    between = "[ :=>\"'`\\\\\\]]"
    # a number, and not an id that starts with one
    REQUEST = /requestid(?:#{between}{1,40}-?[0-9]{1,20}(?![A-Za-z0-9_-])|-?[0-9])/i
    # What comes right before a document: `command: '{…`, `"reply":"{\"…`, `command{…`, and `Command reply: {…`.
    FIELD = /(?:command|reply)#{between}{0,40}(?=\{)/i
    # .NET, the values alone: `… Command started insert shop {…`, and with how long it took
    name = "[^#{StatementText::SPACES}{]{1,300}"
    DOTNET = /Command (?:started|succeeded) #{name} #{name} (?:[0-9.,E+-]{1,30} )?\\{0,20}["']?/
    # the spec's sentence, which is Java's: `Command "insert" started on … The request ID is 7 and … Command: {…`
    SENTENCE = /The request ?ID is -?[0-9]/
    # Ruby: `localhost:27017 req:7 conn:1:1 sconn:9 | shop.insert | STARTED | {"insert"=>…`
    RUBY = /(?<![A-Za-z0-9_])req:[0-9]{1,20} [^|\n]{0,300}\|[^|\n]{0,300} \| STARTED \| /
    # Which of the leads the text has says what to look for.
    LEADS = [true, false].product([true, false], [true, false]).to_h do |which|
      leads = [FIELD, /#{DOTNET.source}(?=\{)/i, / \| STARTED \| (?=\{)/i].zip(which).filter_map { |lead, has| lead if has }
      [which, (Regexp.union(leads) if leads.any?)]
    end.freeze

    # Elixir's driver has a log of its own: `CMD insert "people" [documents: […]] db=0.4ms`.
    collection = "(?:\\\\{0,20}\"[^\"\\n]{0,300}\"|-|[0-9]{1,20})"
    ELIXIR = /(?:\A|[#{StatementText::SPACES}"']|\[[0-9]{1,3}m)CMD [A-Za-z]{1,40} #{collection} (?=\[)/
    ELIXIR_END = / db=[0-9][0-9.e+-]*+ms/

    # the quote that opens a document, with its backslashes
    MARK = /\\*+["'`]\z/
    # `{\"insert\"…`: whatever is around the document, its own quotes have backslashes
    ESCAPED = /\G\{[#{StatementText::SPACES}]*\\/
    BRACKET = /["{}]/
    TEXT_STOP = /["\\]/
    TEXT = /"(?:[^"\\]|\\.)*+"/m
    # How many texts there may be one inside the other: a line of JSON in a field of another.
    MAX_LEVELS = 4
    ESCAPE = /\\(?:u([0-9a-fA-F]{4})|x([0-9a-fA-F]{2})|(.))/m
    LETTERS = { "n" => "\n", "r" => "\r", "t" => "\t", "b" => "\b", "f" => "\f" }.freeze

    module_function

    # The documents of the command in the text, without their values.
    def edits(text)
      return [] unless text.include?("{")

      low = text.downcase(:ascii)
      command = low.include?("command")
      return [] unless command || low.include?("started")

      lead = LEADS[[command && (field?(text, low) || text.match?(SENTENCE)), command && text.match?(DOTNET), text.match?(RUBY)]]
      lead ? document_edits(text, lead) : []
    end

    def field?(text, low) = low.include?("commandname") && text.match?(REQUEST)

    # The name of the command whose log has these fields, or `nil` when it is another log.
    def command_of(fields)
      command = named(fields, "commandname")
      Redact.utf8(command) if (String === command || Symbol === command) && number?(named(fields, "requestid"))
    end

    # The value of the first field with that name. Most have another size, and cost only that look, in every log.
    def named(fields, name)
      fields.each { |key, value| return value if key.bytesize == name.bytesize && key.casecmp?(name) }
      nil
    end

    def number?(value)
      case value
      when Integer then true
      when Float then value.finite? && value == value.to_i
      when String then Redact.utf8(value).match?(/\A-?[0-9]+\z/)
      else false
      end
    end

    # Is the field the one with a document? .NET writes it with a capital.
    def document_field?(name) = name.casecmp?("command") || name.casecmp?("reply")

    # What goes out of that field. The event the app listens to has the document as an object, which goes whole.
    def hide_field(value, command)
      return REDACTED unless String === value

      text = Redact.utf8(value)
      (hide_document(text, command) if text.length <= Documents::MAX_OUT) || REDACTED
    end

    # The document without its values, or `nil` when it is not whole.
    def hide_document(text, command = "")
      return unless json?(text)

      out = Documents::Command.new(text, Documents::MAX_OUT, command).to_s
      # what comes after that size was not read
      out if out.length <= Documents::MAX_OUT
    end

    # The parser also takes comments, which would stay: outside the texts, a JSON has no slash.
    def json?(text)
      JSON.parse(text, allow_duplicate_key: true)
      !text.include?("/") || !text.gsub(TEXT, "").include?("/")
    rescue JSON::ParserError
      false
    end

    def document_edits(text, lead)
      edits = []
      done = 0
      while text.byteindex(lead, done)
        found = Regexp.last_match
        at = found.byteoffset(0)[1]
        mark = found[0][MARK] || ""
        done = mark.empty? ? document_end(text, at) : Redact.quoted_end(text, at, mark)&.-(mark.bytesize)
        hidden = done && done > at ? hide_escaped(text.byteslice(at, done - at), mark[-1]) : nil
        # where the values end, nobody knows
        return edits << Edits::Edit.new(at - mark.bytesize, text.bytesize, REDACTED, false) unless hidden

        edits << Edits::Edit.new(at, done, hidden, true)
      end
      edits
    end

    # Where the document that opens at `at`, with no quotes around it, ends, or `nil` when it does not.
    def document_end(text, at)
      return Redact.nested_end(text, at) if text.byteindex(ESCAPED, at)

      depth = 0
      while (found = text.byteindex(BRACKET, at))
        at = found + 1
        case text.getbyte(found)
        when 123 then depth += 1 # {
        when 125 # }
          depth -= 1
          return at if depth.zero?
        else
          at = text_end(text, at) or return
        end
      end
    end

    # After the quote that closes the text that starts at `at`, or `nil`.
    def text_end(text, at)
      while (stop = text.byteindex(TEXT_STOP, at))
        return stop + 1 if text.getbyte(stop) == 34 # "

        # only over what the search would stop at: the next byte may be the first of a character
        at = stop + ([34, 92].include?(text.getbyte(stop + 1)) ? 2 : 1)
      end
    end

    # The document as it is in a text inside another, with the backslashes of each: it goes out the same way.
    def hide_escaped(written, quote)
      quote = "\"" if written.match?(ESCAPED)
      text = written
      (0..MAX_LEVELS).each do |level|
        if (hidden = hide_document(text))
          level.times { hidden = hidden.gsub(/[\\"'`]/) { |c| ["\\", quote].include?(c) ? "\\#{c}" : c } }
          return hidden
        end
        return nil unless text.include?("\\")

        text = text.gsub(ESCAPE) { unescaped(Regexp.last_match) }
      end
      nil
    end

    def unescaped(found)
      code = (found[1] || found[2])&.hex
      return LETTERS.fetch(found[3], found[3]) unless code

      # half of a pair is no character of its own
      code.between?(0xD800, 0xDFFF) ? "\u{fffd}" : [code].pack("U")
    end

    # The arguments of the command that Elixir's driver logs.
    def elixir_edits(text)
      return [] unless text.include?("CMD ") && text.byteindex(ELIXIR)

      at = from = Regexp.last_match.byteoffset(0)[1]
      finish = text.bytesize
      while (found = text.byteindex(ELIXIR_END, at))
        finish = found
        at = Regexp.last_match.byteoffset(0)[1]
      end
      [Edits::Edit.new(from, finish, REDACTED, false)]
    end
  end
end
