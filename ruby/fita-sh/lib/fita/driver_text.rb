# frozen_string_literal: true

module Fita
  # What a driver writes in a text and never leaves the app (`contract/driver_text.json`): the password in a connection
  # address (`postgres://shop:password@db/shop`), and the values of the row that a database quotes in the message of its error
  # (`Key (email)=(…) already exists.`), with the statement a library repeats beside it (`StatementText`) and the queries an ORM
  # logs (`QueryLog`). The app repeats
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

    # What comes first is what the text is: a query in the value of a sentence isn't one, nor a sentence in the value of a
    # query. So a query after a sentence waits for the sentences before it.
    class Sentences
      # how much of the text is left from the first of those queries on
      attr_reader :rest

      def initialize = @rest = 0

      # The sentences of one text, which is looked for only if there is a query: most texts have none.
      def of(text) = Before.new(text) { |to| @rest = [@rest, text.bytesize - to].max }
    end

    # Where the sentences of one text start, which only goes forward.
    class Before
      def initialize(text, &waits)
        @text = text
        @waits = waits
        @next = -1
      end

      # Does one start from `from` on and before the query at `to`? That query may be in the value the sentence repeats.
      def any?(from, to)
        return false if following(from) >= to

        @waits.call(to)
        true
      end

      private

      def following(from)
        return @next if @next >= from

        @starts ||= STARTS.select { |start| @text.include?(start) }
        @seek ||= Seeker.new(@text)
        @next = [*@starts.map { |start| @seek.at(start, from) }, from > line ? @text.bytesize : line].min
      end

      # Python's sentence has its value before it: from the start of its line.
      def line
        @line ||= begin
          at = @text.byteindex(NOT_ADDRESS)
          at ? (StatementText.last_in(@text, "\n", 0, at) || -1) + 1 : @text.bytesize
        end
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
      ["[parameters: ", [bare["[parameters: ", :parameters_end]]],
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
      # a number that does not fit, with the expression around it, in MySQL
      ["'", [single[" value is out of range in "]]],
      # what Postgres says of a JSON, without the label of its line
      ["\"", [double["Token ", ["\" is invalid", "\\\" is invalid"]]]],
      ["\"", ["end of input", "array element or \"]\"", "\",\" or \"]\"", "\":\"", "JSON value", "string", "string or \"}\"",
              "\",\" or \"}\""].map { |what| double["Expected #{what}, but found "] }],
      ["JSON data, line ", [bare["JSON data, line ", :end_of_line, middle: ": "]]],
      # asyncpg
      ["for query argument $", [bare["invalid input for query argument $", :reason, middle: ": "]]],
      # pgx, which writes any value of Go there
      ["unable to encode ", [bare["unable to encode ", :format_end]]],
      ["'", [single["invalid UUID "]]],
      ["\"", [double["invalid UUID "], double["near ", :mixed_end]]],
      # MongoDB, the query it could not run
      ["error processing query: ", [bare["error processing query: ", :filter_end, middle: "Tree: ", within: CODE]]],
      ["[", [
        # Hibernate's parameters, and what it read
        bare["binding parameter ", :last_bracket_of_text, middle: "- ["],
        bare["extracted value ", :last_bracket_of_text, middle: "-> ["],
        bare["extracted value ", :last_bracket_of_text, middle: "- ["],
        # EF Core's
        bare["[Parameters=[", :command_type_end],
        # TypeORM's and Drizzle's, when the query is in a text of its own
        bare["-- PARAMETERS: [", "]"], bare["-- params: [", "]"],
        # knex's
        bare["bindings: [", :knex_end], bare["bindings\":[", :knex_end], bare["bindings\\\":[", :knex_end]
      ]],
      # Prisma: the object of the call, with the values in it, up to the blank line
      ["` invocation", [
        bare["` invocation", :blank_line, middle: "{\n", within: CODE],
        bare["` invocation", :written_blank_line, middle: "{\\n", within: CODE]
      ]]
    ].freeze
    SIGNS = SENTENCES.map(&:first).uniq.freeze
    # Where a sentence that repeats a value starts.
    STARTS = (SENTENCES.flat_map { |_, sentences| sentences.map(&:start) } + %w[failingDocumentId consideredValue]).uniq.freeze
    # Python's words for a text that is not an address, whose value comes before them.
    NOT_ADDRESS = " does not appear to be an IPv4 or IPv6 "
    # What each text to look for has: one of these marks, or one of these words. Most texts have none, and cost only this
    # search, which is many times faster than one expression with all of them.
    ANY_MARK = /[\n\\"'`(\[{$]/
    ANY_WORD = ["://", " - ", "Failed query: ", "### SQL: ", "no such column: ", "unknown operator: ", "Bad value for type ",
                "unable to encode ", NOT_ADDRESS, " in SQL ", "error processing query: ", "JSON data, line ",
                "failingDocumentId", "consideredValue"].freeze
    # What Ruby's `full_message` writes around the class of the error for a terminal, and the colours it puts in every line,
    # also in an `inspect` or a JSON. They would hide the start of a line from the searches.
    COLOURED = "[1;4m"
    COLOUR = /(?:\e|\\e|\\u001[bB])\[[0-9;]{0,20}m/
    # a line break, which an `inspect` writes as `\n`
    BREAK = /\n|\\n/

    # Postgres's lines, with the two spaces only it writes, in the languages of the server Fita's customers use
    LINE = /(?:\n|\\n)(?:(?:DETAIL|DETALHE|DETALLE|CONTEXTO?|QUERY|CONSULTA|STATEMENT|COMANDO|SENTENCIA):[ ]{2}|
              (?:LINE|LINHA|L[IÍ]NEA)[ ](?:[0-9]{1,9}|\[redacted\]):[ ])/x
    # what may come after one: another of its lines, a library's, or the stack
    AFTER_LINE = /(?:\n|\\n)(?:[A-ZÇÃÉÍ]{4,12}(?: [0-9]{1,9})?: |\[|\(|[ \t]++(?:at |\.\.\. )|Caused by: )/
    OPENS_VALUE = /(?:\A|[^A-Za-z0-9_])b?(['"])/
    # asyncpg's sentence with those words has the value twice
    ARGUMENT = "invalid input for query argument $"
    # pgx's end of a value
    FORMATS = [" into binary format for ", " into text format for "].freeze
    # EF Core's, and what it writes when it hid the values itself
    COMMAND_TYPE = "], CommandType='"
    NO_VALUES = /\G(?:@?[A-Za-z0-9_]{1,100}='\?'(?: \([^()]{0,100}\))*(?:, )?){1,300}\]/
    # what MongoDB puts in `errInfo` when a document does not pass the collection's validation
    CONSIDERED = /(?:failingDocumentId|consideredValues?)(?:\\*+["'])?[#{StatementText::SPACES}]{0,20}(?:=>|[:=])
                  [#{StatementText::SPACES}]{0,20}/x

    # The text says that the database is MySQL or MariaDB, where what is between double quotes is a text.
    MYSQL = /error[ ]in[ ]your[ ]SQL[ ]syntax|my_?sql|mariadb|(?<!\w)error[ ][0-9]{4}[ ]\([A-Za-z0-9_]{5}\)|
             (?<!\w)SQLSTATE\[[A-Za-z0-9_]{5}\]:[ ][^\n:]{1,100}:[ ][1-9][0-9]{3}[ ]|(?<!\w)SQLSTATE\[42S[0-9]{2}\]|
             (?<!\w)ER_[A-Z]{2,30}_|(?<!\w)Unknown[ ]column[ ]'|(?<!\w)Duplicate[ ]entry[ ]'/ix
    NOT_MYSQL = /\[Microsoft\]|(?<![A-Za-z0-9_])ORA-[0-9]/
    MYSQL_SIGNS = ["sql", "mariadb", "error ", "er_", "unknown column '", "duplicate entry '"].freeze

    # most field names and many values: nothing here is written with no sign nor space
    ONE_WORD = /\A[A-Za-z0-9_.-]*+\z/
    HIDDEN_ALREADY = /\A\[redacted\]|(?:\)=\(|contains \()\[redacted\]/

    module_function

    # The text, in valid UTF-8, without the passwords and the values a driver wrote in it.
    def hide(text, known = Known::NOTHING)
      return text if text.match?(ONE_WORD)

      text = passwords(text) if text.include?("://")
      Edits.keep_both(text, CommandLog.method(:elixir_edits)) do |safe, elixir|
        Edits.keep_both(safe, CommandLog.method(:edits)) { |rest, command| Readings.hide(rest, known, elixir || command) }
      end
    end

    def signed?(text) = text.match?(ANY_MARK) || ANY_WORD.any? { |word| text.include?(word) }

    # The text without what the databases say of a value, in the sentences that start before its last `rest` bytes.
    def said(out, rest = 0)
      out = considered(out, out.bytesize - rest) if out.include?("failingDocumentId") || out.include?("consideredValue")
      out = without_address(out, rest) if out.include?(NOT_ADDRESS)
      # what a sentence hides may be the sign of the next one
      signs = SIGNS.select { |sign| out.include?(sign) }
      return out if signs.empty?

      SENTENCES.each do |sign, sentences|
        next unless signs.include?(sign)

        sentences.each { |sentence| out = without(sentence, out, out.bytesize - rest) if out.include?(sentence.start) }
      end
      out
    end

    def mysql?(text)
      # only the double quotes are read another way
      return false if !text.include?("\"") || text.match?(NOT_MYSQL)

      low = text.downcase(:ascii)
      MYSQL_SIGNS.any? { |sign| low.include?(sign) } && text.match?(MYSQL)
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

    # The text without the document MongoDB considered.
    def considered(text, limit)
      spans(text) do |at|
        found = nil
        while !found && text.byteindex(CONSIDERED, at)
          at = Regexp.last_match.byteoffset(0)[1]
          break if at > limit

          to = Redact.end_of_value(text, at)
          found = [at, to] if to > at
        end
        found
      end
    end

    # Python's `'ana' does not appear to be an IPv4 or IPv6 interface`, where the value comes before the sentence.
    def without_address(text, rest)
      at = 0
      spans(text) do |done|
        value = nil
        while !value && (finish = text.byteindex(NOT_ADDRESS, at))
          from = [done, at].max
          from = (StatementText.last_in(text, "\n", from, finish) || (from - 1)) + 1
          at = finish + NOT_ADDRESS.bytesize
          value = address_value(text, from, finish, rest)
        end
        value
      end
    end

    # The value of the line that starts at `line`, before the sentence at `finish`, or `nil`.
    def address_value(text, line, finish, rest)
      return if text.byteslice(line, finish - line).include?(ARGUMENT)

      opening = finish
      opening -= 1 while opening > line && text.getbyte(opening - 1).between?(48, 57)
      return [opening, finish] if opening < finish

      # the first quote of the line that opens a value: this one may have others inside
      base = line.positive? ? StatementText.character_before(text, line) : 0
      near = text.byteslice(base, finish - base)
      at = 0
      while near.byteindex(OPENS_VALUE, at)
        at = Regexp.last_match.byteoffset(0)[1]
        return if rest.positive? && base + at > text.bytesize - rest
        return [base + at, finish - 1] if near.getbyte(at - 1) == near.getbyte(-1) && base + at < finish - 1
      end
    end

    # The text without the values of a sentence that starts before `limit`.
    def without(sentence, text, limit)
      seek = Seeker.new(text)
      at = 0
      spans(text) do |done|
        at = done if at < done
        found = nil
        while !found && (opening = text.byteindex(sentence.start, at)) && opening < limit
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

    def filter_end(_text, from, seek)
      ["\nSort: ", "\\nSort: ", " planner returned error"].map { |mark| seek.at(mark, from) }.min
    end

    # SQLAlchemy writes them as a `repr`, whose `\n` is a value's and doesn't end the line.
    def parameters_end(text, from, seek)
      StatementText.last_in(text, "]", from, seek.at("\n", from)) || text.bytesize
    end

    # What is wrong with the value, which may repeat it.
    def reason(text, from, seek)
      line = seek.at("\n", from)
      StatementText.last_in(text, NOT_ADDRESS, from, line) || StatementText.last_in(text, " (", from, line) || text.bytesize
    end

    # A piece of the statement with a value in it, in a database that says nothing after the quote.
    def mixed_end(_text, from, seek)
      to = seek.at(NEAR_END, from)
      to if seek.at("'", from) < to
    end

    # The bracket right before what only knex writes next.
    def knex_end(text, from, seek)
      uid = seek.at("__knexQueryUid", from)
      # with none between the two, looking back for each one would read the text again
      StatementText.last_in(text, "]", from, uid) if uid < text.bytesize && seek.at("]", from) < uid
    end

    # The last ` into text format for ` of the line.
    def format_end(text, from, seek)
      line = seek.at("\n", from)
      return if FORMATS.all? { |mark| seek.at(mark, from) >= line }

      FORMATS.filter_map { |mark| StatementText.last_in(text, mark, from, line) }.max
    end

    # The last end mark of the line, because a value may have one, or the first one further on. With none the text was cut,
    # and it goes to the end, unless there is no value: `@p='?'`.
    def command_type_end(text, from, seek)
      following = seek.at(COMMAND_TYPE, from)
      if following < text.bytesize
        return [following, StatementText.last_in(text, COMMAND_TYPE, from, seek.at("\n", from)) || 0].max
      end

      text.bytesize unless text.byteindex(NO_VALUES, from)
    end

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

    def last_of_text(text, from, _seek, mark = ")")
      at = text.byterindex(mark)
      at && at >= from ? at : text.bytesize
    end

    def last_bracket_of_text(text, from, seek) = last_of_text(text, from, seek, "]")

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
