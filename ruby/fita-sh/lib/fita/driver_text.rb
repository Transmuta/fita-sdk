# frozen_string_literal: true

module Fita
  # What a driver writes in a text and never leaves the app (`contract/driver_text.json`): the password in a connection
  # address (`postgres://shop:password@db/shop`), and the values of the row that a database quotes in the message of its error
  # (`Key (email)=(…) already exists.`), with the statement a library repeats beside it (`StatementText`). The app repeats
  # that text in its own errors and logs, so it is looked for in every text, and no option lets it through. What says where it
  # broke stays: the user and the host of the address, the constraint, the table and the columns. `ErrorDetails.without_rows`
  # takes out more, from an error known to be Postgres's.
  #
  # Only searches that go forward, with no expression that can go back: the text comes from outside. Positions are in bytes:
  # in characters, each one would cost a whole pass over text with accents.
  module DriverText
    REDACTED = "[redacted]"

    # The search of one text, which only goes forward: a mark already found further on, or that is in no other place, isn't
    # looked for again. Without this, a text with the same beginning thousands of times would be read to the end each time.
    class Seeker
      def initialize(text)
        @text = text
        @found = {}
      end

      # Where `mark` is from `from` on, or the end of the text.
      def at(mark, from)
        known = @found[mark]
        return known if known && known >= from

        @found[mark] = @text.byteindex(mark, from) || @text.bytesize
      end
    end

    # what ends an address in a text
    OUTSIDE = /[#{StatementText::SPACES}"'`<>]/
    USER_END = %r{[#{StatementText::SPACES}"'`<>/?#@:]}
    HOST_END = %r{[#{StatementText::SPACES}"'`<>/?#@]}
    PORT = %r{\G[0-9]*+(?=\z|[/?#,;)\]\}#{StatementText::SPACES}"'`<>])}

    # a password with a space in it, which only a wrong address has: up to the `@`, near and on the same line
    WITH_SPACES = /\G[^\n"'`<>@]{1,100}(?=@)/

    # how far the columns of a key go: `Key (email)=(`
    COLUMNS = 1000
    # how far the value is from the start of a sentence with something in between: `for type integer: "`
    BETWEEN = 300
    # the same for Prisma, which writes lines of the app's code there
    CODE = 2000
    # how long what may be a word or a name is, at most
    SHORT = 300
    KEY_END = [") already exists", ") is not present in", ") is still referenced", ") conflicts with"].freeze
    ROW_END = /\)\.?(?=\z|[\n"'\\\]])/
    # the quote that closes a piece of the query: the value can have quotes of its own
    NEAR_END = /"(?=\z|[#{StatementText::SPACES}\\),.:;'\]}])/
    WORD = /\A(?:[A-Za-z_]+|[^A-Za-z0-9_'"]+)\z/
    NAME = /\A[A-Za-z0-9_.$ -]+\z/
    NOT_NAME = /[^A-Za-z0-9_.$ -]/
    # what may come after a name that has no quotes around it
    NAME_CLOSED = /\G["'\\)\]},;:…]/

    # What comes before a value, and where it ends (`finish`): a text is the last one of the line, or the end of the text; a
    # list, the first of its marks, and without one it isn't a value; a symbol is a method. After `start` may come something
    # and then `middle`, at most `within` characters further on, and the `quote` that opens the value, which an `inspect` may
    # have escaped. What is `kept` is no value: a word of SQL, the name of a column.
    Sentence = Struct.new(:start, :finish, :middle, :within, :quote, :kept, keyword_init: true)

    double = ->(start, finish = "\"", **rest) { Sentence.new(start:, finish:, quote: "\"", **rest) }
    single = ->(start, finish = "'", **rest) { Sentence.new(start:, finish:, quote: "'", **rest) }
    back = ->(start, finish = "`") { Sentence.new(start:, finish:, quote: "`") }
    bare = ->(start, finish, **rest) { Sentence.new(start:, finish:, **rest) }
    # `column "…" does not exist`: a name stays, and the value of who mixed up the quotes doesn't
    missing = ->(what) { double["#{what} ", ["\" does not exist", "\\\" does not exist"], kept: NAME] }

    # The sentences of the databases, by what all of them have.
    SENTENCES = [
      # Postgres
      ["(", [bare[")=(", :key_end], bare["Failing row contains (", :row_end]]],
      ["\"", [
        double["invalid input syntax for ", middle: ": "], double["invalid input value for ", middle: ": "],
        double["malformed array literal: "], double["malformed record literal: "], double["field value out of range: "],
        double["value ", ["\" is out of range", "\\\" is out of range"]],
        double[" at or near ", :near_end, kept: WORD],
        missing["column"],
        # SQLite
        double["near ", ["\": syntax error", "\\\": syntax error"], kept: WORD], double["unrecognized token: "]
      ]],
      # MySQL and MariaDB
      ["'", [
        single["Duplicate entry ", :repeated_end], single["Truncated incorrect ", middle: " value: "],
        single[" value: ", ["' for column", "' for function"]], single[" near ", ["' at line "]]
      ]],
      # SQL Server
      ["(", [bare["The duplicate key value is (", :sentence_end]]],
      ["'", [single["varchar value ", ["' to data type"]], single["Truncated value: "]]],
      ["(", [bare["row with column values (", ")"]]], # Oracle
      ["{", [bare["dup key: {", "}"]]], # MongoDB
      # what a library adds: Drizzle's and SQLAlchemy's parameters
      ["params: ", [bare["\nparams: ", :text_end], bare["\\nparams: ", :text_end]]],
      ["[", [bare["[parameters: ", "]"]]],
      # Go, about an address it could not read
      ["\"", [
        double["invalid port ", ["\" after host", "\\\" after host"]], double["invalid URL escape "],
        # Postgres, a value that does not fit its format
        double["invalid value ", ["\" for \"", "\\\" for \\\""]]
      ]],
      # Java's Postgres driver: a value of the wrong type, and the statement with a quote that never closes
      ["Bad value for type ", [
        bare["Bad value for type ", :end_of_line, middle: " : "], bare["Bad value for type timestamp/date/time: ", :end_of_line]
      ]],
      [" in SQL ", [bare[" started at position ", :expected_end, middle: " in SQL "]]],
      # Laravel writes the values in the statement with no quotes: the whole of it goes
      ["(", [bare[" (Connection: ", :last_of_text, middle: ", SQL: "], bare[" (SQL: ", :last_of_text]]],
      ["\"", [
        # more of Postgres
        missing["role"], missing["database"], missing["relation"],
        double["invalid value for parameter ", middle: ": "], double[" in tsquery: "],
        double["time zone ", ["\" not recognized", "\\\" not recognized"]],
        # more of SQLite
        double["no such column: ", ["\" - should this be", "\\\" - should this be"], kept: NAME]
      ]],
      ["no such column: ", [bare["no such column: ", :unless_named]]],
      ["'", [
        single["bad JSON path: "],
        # more of MySQL
        single["XPATH syntax error: "], single[" can't be set to the value of "],
        single["Unknown column ", ["' in '"], kept: NAME], single["Unknown database ", kept: NAME],
        # more of MongoDB
        single["Failed to parse ", ["' in $convert"], middle: " "], single["Error parsing date string ", ["'; "]]
      ]],
      ["\"", [double["unrecognized time zone identifier: "]]],
      ["{", [
        bare[" with non-numeric argument: {", "}"], bare[" of non-numeric type. {", ["} has the field "]],
        bare["Cannot create field ", "}", middle: " in element {"]
      ]],
      ["unknown operator: ", [bare["unknown operator: ", :unless_named]]],
      ["$", [bare["Unknown expression ", :unless_named]]], # an expression starts with it
      # Redis, and its clients
      ["'", [single["no such command: "], single["unknown command ", ["', with args beginning"]]]],
      ["`", [back["unknown command ", ["`, with args beginning"]]]],
      ["'", [single["with args beginning with: "]]],
      ["`", [back["with args beginning with: "]]],
      ["'", [
        single["unknown subcommand ", ["'. Try "]], single[" for CONFIG SET - "],
        single["Error in ACL SETUSER modifier ", ["': "]], single["user_script:", middle: " near "]
      ]],
      ["Command # ", [bare["Command # ", [") of pipeline caused error"], middle: " ("]]],
      # Prisma: the object of the call, with the values in it, up to the blank line
      ["` invocation", [
        bare["` invocation", :blank_line, middle: "{\n", within: CODE],
        bare["` invocation", :written_blank_line, middle: "{\\n", within: CODE]
      ]],
      # MongoDB repeats the filter of a query it could not plan: more than the contract asks
      ["error processing query: ns=", [bare["error processing query: ns=", :filter_end, middle: "Tree: "]]]
    ].freeze
    SIGNS = SENTENCES.map(&:first).uniq.freeze
    # What each text to look for has. Most texts have none, and cost only this search.
    ANY_SIGN = %r{[\n\\"'`(\[\{$]|://|\ -\ |Failed\ query:\ |\#\#\#\ SQL:\ |no\ such\ column:\ |unknown\ operator:\ |
                  Bad\ value\ for\ type\ |\ in\ SQL\ |error\ processing\ query:\ }x
    # What Ruby's `full_message` writes around the class of the error for a terminal, and the colours it puts in every line,
    # also in an `inspect` or a JSON. They would hide the start of a line from the searches.
    COLOURED = "[1;4m"
    COLOUR = /(?:\e|\\e|\\u001[bB])\[[0-9;]{0,20}m/
    # a line break, which an `inspect` writes as `\n`
    BREAK = /\n|\\n/

    # Postgres's lines, with the two spaces only it writes, in the languages of the server Fita's customers use
    LINE = /(?:\n|\\n)(?:(?:DETAIL|DETALHE|DETALLE|CONTEXTO?|QUERY|CONSULTA|STATEMENT|COMANDO|SENTENCIA):[ ]{2}|
              (?:LINE|LINHA|L[IÍ]NEA)[ ][0-9]{1,9}:[ ])/x
    # what may come after one: another of its lines, a library's, or the stack
    AFTER_LINE = /(?:\n|\\n)(?:[A-ZÇÃÉÍ]{4,12}(?: [0-9]{1,9})?: |\[|\(|[ \t]++(?:at |\.\.\. )|Caused by: )/
    HIDDEN_ALREADY = /\A\[redacted\]|(?:\)=\(|contains \()\[redacted\]/

    module_function

    # The text, in valid UTF-8, without the passwords and the values a driver wrote in it.
    def hide(text)
      return text unless text.match?(ANY_SIGN)

      text = text.gsub(COLOUR, "") if text.include?(COLOURED)
      out = StatementText.hide(text.include?("://") ? passwords(text) : text)
      # what a sentence hides may be the sign of the next one
      signs = SIGNS.select { |sign| out.include?(sign) }
      return lines_of(out) if signs.empty?

      SENTENCES.each do |sign, sentences|
        next unless signs.include?(sign)

        sentences.each { |sentence| out = without(sentence, out) if out.include?(sentence.start) }
      end
      lines_of(out)
    end

    def lines_of(out)
      out.match?(BREAK) ? lines(out) : out
    end

    # The text with what is between each start and end that the block gives hidden. It receives where the last one ended.
    def spans(text)
      out = nil
      done = 0
      while (from, to = yield(done))
        out = (out || +"") << text.byteslice(done, from - done) << REDACTED
        done = to
      end
      out ? out << text.byteslice(done, text.bytesize - done) : text
    end

    def find(pattern, text, from) = text.byteindex(pattern, from) || text.bytesize

    # `scheme://user:password@host`: the password, which may have `/`, `:` and `@` in it when the app didn't encode it.
    def passwords(text)
      seek = Seeker.new(text)
      at = finish = 0
      spans(text) do |done|
        at = done if at < done
        found = nil
        while !found && (address = text.byteindex("://", at))
          at = address + 3
          from = password_start(text, at) or next

          finish = find(OUTSIDE, text, from) if finish < from
          last = seek.at("@", from)
          at = last < finish ? last_at(text, last) : text.byteindex(WITH_SPACES, from) && Regexp.last_match.byteoffset(0)[1]
          found = [from, at] if at && at > from
          # no `@` until the end of the address: no other one starts in it with a password
          at ||= finish
        end
        found
      end
    end

    # Where the password of the address whose host or user starts at `at` starts, or `nil`: `[::1]` is a host, and what
    # comes after a host is its port.
    def password_start(text, at)
      colon = find(USER_END, text, at)
      return if text.getbyte(colon) != 58 || text.getbyte(at) == 91 # : and [

      colon + 1 unless text.byteindex(PORT, colon + 1)
    end

    # The last `@` before the path.
    def last_at(text, last)
      while (more = text.byteindex(HOST_END, last + 1)) && text.getbyte(more) == 64 # @
        last = more
      end
      last
    end

    # The text without the values of a sentence.
    def without(sentence, text)
      seek = Seeker.new(text)
      at = 0
      spans(text) do |done|
        at = done if at < done
        found = nil
        while !found && (opening = text.byteindex(sentence.start, at))
          at = opening + sentence.start.bytesize
          from = value_start(sentence, text, at, seek)
          to = from && value_end(sentence, text, from, seek)
          found = [from, to] if to && to > from
        end
        found
      end
    end

    # Where the value of the sentence starts, or `nil` when there is none.
    def value_start(sentence, text, at, seek)
      from = at
      if sentence.middle
        from = seek.at(sentence.middle, at) + sentence.middle.bytesize
        return if further?(text, at, from, sentence.within || BETWEEN)
      end
      return from unless sentence.quote

      from += 1 while text.getbyte(from) == 92 # \
      from + 1 if text.getbyte(from) == sentence.quote.ord
    end

    # Is `to` more than `limit` characters after `from`?
    def further?(text, from, to, limit)
      # a character has up to 4 bytes
      to - from > limit && (to - from > limit * 4 || text.byteslice(from, to - from).length > limit)
    end

    # Where the value that starts at `from` ends, or `nil` when it isn't one.
    def value_end(sentence, text, from, seek)
      to = case (finish = sentence.finish)
           when String then last_of_line(text, from, seek, finish)
           when Array then first_of(text, from, seek, finish)
           else public_send(finish, text, from, seek)
           end
      to unless to && sentence.kept && kept?(sentence.kept, text, from, to)
    end

    def kept?(pattern, text, from, to)
      # a character has up to 4 bytes
      return false if to - from > SHORT * 4

      value = text.byteslice(from, to - from)
      value.length <= SHORT && pattern.match?(value)
    end

    def first_of(text, from, seek, marks)
      to = marks.map { |mark| seek.at(mark, from) }.min
      to if to < text.bytesize
    end

    def line_end(from, seek) = [seek.at("\n", from), seek.at("\\n", from)].min

    # The last `mark` of the line of `from`, or the end of the text: a value may have a line break in it.
    def last_of_line(text, from, seek, mark)
      at = text.byterindex(mark, line_end(from, seek))
      at && at >= from ? at : text.bytesize
    end

    # In any language of the server: `Key (email)=(ana@example.com) already exists.`
    def key_end(text, from, seek)
      columns = before(text, from - 3)
      opening = columns.rindex(" (")
      return if opening.nil? || columns.index("\n", opening)

      first_of(text, from, seek, KEY_END) || last_of_line(text, from, seek, ")")
    end

    # Only what is near `finish`: from the start of the text, each key would read it all again.
    def before(text, finish)
      size = COLUMNS - 3 # the `)=(`
      # a character has up to 4 bytes
      from = [finish - (text.ascii_only? ? size : size * 4), 0].max
      from += 1 while from < finish && text.getbyte(from) & 0xC0 == 0x80
      near = text.byteslice(from, finish - from)
      near[-size, size] || near
    end

    # `Duplicate entry '…' for key`: the last one of the line, or else the first after it.
    def repeated_end(text, from, seek)
      to = last_of_line(text, from, seek, "' for key")
      to < text.bytesize ? to : seek.at("' for key", from)
    end

    # a quote right at the start is part of the value
    def near_end(text, from, _seek) = find(NEAR_END, text, text.getbyte(from) == 34 ? from + 1 : from)
    def row_end(text, from, _seek) = find(ROW_END, text, from)
    def sentence_end(_text, from, seek) = seek.at(").", from)
    def text_end(text, _from, _seek) = text.bytesize
    def end_of_line(_text, from, seek) = line_end(from, seek)
    def blank_line(_text, from, seek) = seek.at("\n\n", from)
    def filter_end(_text, from, seek) = [seek.at("\nSort: ", from), seek.at("\\nSort: ", from)].min
    def written_blank_line(_text, from, seek) = seek.at("\\n\\n", from)

    # The rest of the line, unless what is there, with no quotes around it, is a name and nothing else.
    def unless_named(text, from, seek)
      return if [34, 39, 92].include?(text.getbyte(from)) # " ' \

      to = line_end(from, seek)
      finish = [seek.at(NOT_NAME, from), to].min
      return if finish == to

      closed = text.byteindex(NAME_CLOSED, finish) && Regexp.last_match.byteoffset(0)[1]
      to unless closed && StatementText.closes?(text, closed - 1)
    end

    def expected_end(_text, from, seek) = seek.at(". Expected ", from)

    def last_of_text(text, from, _seek)
      at = text.byterindex(")")
      at && at >= from ? at : text.bytesize
    end

    # The text without what Postgres says in lines of its own. A line whose value is already gone stays: it says the
    # constraint's columns.
    def lines(text)
      seek = Seeker.new(text)
      spans(text) do |at|
        found = nil
        while !found && text.byteindex(LINE, at)
          at = Regexp.last_match.byteoffset(0)[1]
          found = [at, find(AFTER_LINE, text, at)] unless hidden_already?(text, at, line_end(at, seek))
        end
        found
      end
    end

    def hidden_already?(text, from, to)
      # only what is near, and up to a whole character
      line = text.byteslice(from, [to - from, COLUMNS * 8].min).scrub("")
      HIDDEN_ALREADY.match?(line[0, COLUMNS * 2])
    end
  end
end
