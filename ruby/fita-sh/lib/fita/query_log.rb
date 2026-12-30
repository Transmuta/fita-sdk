# frozen_string_literal: true

module Fita
  # The queries an ORM logs, without the values in them (`contract/driver_text.json`, `query_logs`): the query stays, and its
  # parameters, written after it, go, with the values the app wrote by hand.
  #
  # What says that a text is one of them is its shape: what the ORM writes before the query, or a whole statement at the
  # beginning of the text or of a line. `User Load balancer (2ms)` and `args=(1, 2)` are the app's own words. Positions are in
  # bytes, as in `DriverText`, which calls it.
  module QueryLog
    space = "[#{StatementText::SPACES}]"
    gap = StatementText::GAP
    maybe = StatementText::MAYBE
    table = StatementText::TABLE
    aliased = StatementText::ALIASED
    ends = StatementText::ENDS
    starts = "(?<![A-Za-z0-9_])"

    # the colours of a terminal, also written out: Rails and GORM put them in the middle of the query
    COLOUR = /(?:\e|\\u001b|\\x1b|\\e|\\033)\[[0-9;]{0,20}m/i
    HAS_COLOUR = /\[[0-9;]{0,20}m/

    # What comes before a query, and nothing else.
    CERTAIN = [
      # Ecto: `QUERY OK source="users" db=0.5ms idle=12.3ms`, and the query in the next line
      "QUERY (?:OK|ERROR)(?=[^\\n]{0,300} db=[0-9])[^\\n]{0,500}?" \
      "(?:\\n|\\\\n| (?=(?i:select|insert|update|delete|with)#{space}))",
      "\\[[0-9]{1,9}(?:\\.[0-9]{1,9})?ms\\] \\[rows:-?[0-9]{0,18}\\] ", # GORM
      # Prisma, and TypeORM's debug
      "prisma:query ",
      "typeorm:query:(?:log|error|slow) ",
      "CommandTimeout='[0-9]{1,9}'\\]#{space}{0,4}", # EF Core
      # knex's debug
      "__knexQueryUid\\\\?[\"']?: ?\\\\?[\"'][A-Za-z0-9_-]{1,50}\\\\?[\"'],#{space}{0,20}\\\\?[\"']?sql\\\\?[\"']?: ?\\\\?[\"'`]"
    ].join("|")
    # Sequelize, which writes the parameters after the query with nothing around them: `…; "ana", 41`.
    SEQUELIZE = "Execut(?:ing|ed) \\((?:default|[0-9a-f-]{36})\\): "
    # Django: `(0.001) SELECT …; args=('ana',); alias=default`.
    DJANGO = "\\([0-9]{1,9}\\.[0-9]{3}\\) "
    # SQLite did not understand the statement, which comes in the next line, or in an error between backticks.
    SQLITE = "\": syntax error(?:\\n|\\\\n)|#{starts}while executing `".freeze
    # Sequel: `(0.000243s) SELECT …`, and `(0.000243s) (conn: 16) EXECUTE by_email; ["ana"]`. More than the contract asks.
    SEQUEL = "\\([0-9]{1,9}\\.[0-9]{6}s\\) (?:\\(conn: [0-9]{1,20}\\) )?"
    # What an app may write too: only before a statement.
    MAYBE_QUERY = [
      "\\([0-9]{1,9}(?:\\.[0-9]{1,9})?ms\\)#{space}{1,4}", # Rails: `User Load (0.5ms)  SELECT …`
      "#{starts}[Qq]uery(?: failed| is slow)?: ", # TypeORM and Drizzle
      # SQLite, with the statement in the next line
      "#{starts}no such (?:function|table|column|module): [^\\n\\\\]{1,300}(?:\\n|\\\\n)",
      "Hibernate: ",
      "\\[Hibernate\\] ",
      "#{starts}Slow query took [0-9]{1,18} milliseconds \\[",
      "#{starts}SlowQuery: [0-9]{1,18} milliseconds\\. SQL: '" # Hibernate 5
    ].join("|")
    LEAD = /(#{CERTAIN})|(#{SEQUELIZE})|(#{SQLITE})|(#{DJANGO})|(#{SEQUEL})|#{MAYBE_QUERY}/
    # a text with none of these has nothing for the expression above
    ANY_LEAD = /QUERY[ ]|\[rows:|:query|CommandTimeout='|__knexQueryUid|Execut|uery|Hibernate|syntax[ ]error|
                while[ ]executing[ ]`|no[ ]such[ ]|\([0-9]{1,9}(?:\.[0-9]{1,9})?m?s?\)/x
    # The whole line of Rails, with its spaces: what it says is a query, even one that is no statement. More than the
    # contract asks.
    RAILS = /\A[ ]{2}(?:[^\n(]{1,80}[ ]|ASYNC[ ][^\n(]{1,80}[ ]\([0-9.]{1,12}ms\)[ ])?
             \((?:db[ ]time[ ])?[0-9]{1,9}\.[0-9]{1,9}ms\)[ ]{2}(?=[^ \n])/x
    # Any of the words a query starts with, for a log that is known to be of one.
    VERB = /\G#{space}*(?:select|insert|replace|merge|update|delete|with|call|do|create|alter|drop|set|show|explain|pragma|
            truncate|values|exec|execute|begin)#{ends}/ix
    BLANKS = /#{space}{0,20}/
    NOT_BLANK = /[^#{StatementText::SPACES}]/

    WRITTEN_WORD = /\G#{space}{0,20}([a-z]{5,7})#{space}/i
    MISSPELT = %w[select insert update delete].freeze
    # One letter away from them too, and words of an app: `elect`, `invert 5 images`, `updated 5 users`.
    WORDS = /\A(?:elect|invert|inset|(?:select|insert|update|delete)[sdr])\z/

    # Where the query was called from, in the next line: `↳ app/models/user.rb:12`. And the stack.
    CALLER = /(?:\n|\\n)(?:#{space}{0,20}↳|#{space}{1,20}at )/
    # Sequelize's parameters.
    AFTER_QUERY = /; (?=\\*"|[0-9{\[-]|(?:null|true|false)#{ends})/
    # Django's.
    ARGS = /; args=(?=[\[({])/
    # The database's name, which ends the line in the newer ones, and may be written in a value of the older ones.
    ALIAS = "; alias="
    ALIAS_END = /\A; alias=[^#{StatementText::SPACES}'"()\[\]{},;]+[#{StatementText::SPACES}]*\z/
    # Those of a prepared statement in Sequel.
    PREPARED = /; (?=[\[{])/
    # SQLAlchemy's, in a log of their own: `[generated in 0.00012s] ('ana', 41)`.
    ENGINE = /\[(?:generated\ in|cached\ since|insertmanyvalues|no\ key|caching\ disabled|raw\ sql|
              dialect\ [^#{StatementText::SPACES}]{1,100}\ does\ not\ support\ caching)(?:\ [^\]\n]{1,200})?\]\ (?=[\[({])/x
    # The same with the logger's name to say it: an older SQLAlchemy's parameters, and the rows it read.
    ROW = /\A#{space}*(?:Row )?(?=[\[({])/
    # Only that, from the start to the end: `[app] (0.001) SELECT …` is not.
    in_row = "#{space}*(?:[\"'0-9\\[({<-]|[A-Za-z0-9_]+\\(|None|True|False|nil|null|true|false)(?m:.*)"
    WHOLE_ROW = /\A#{space}*(?:Row )?(?:\(#{in_row}\)|\[#{in_row}\]|\{#{in_row}\})#{space}*\z/
    CLOSER = { 40 => ")", 91 => "]", 123 => "}" }.freeze

    condition = "where#{gap}[^\\n]{0,300}?(?:[=<>]|#{starts}in#{maybe}\\(|#{starts}i?like#{ends}|#{starts}between#{ends}|" \
                "#{starts}is#{gap}(?:not#{gap})?null#{ends})"
    # `left join b on`
    joined = "(?:(?:left|right|full|inner|outer|cross|natural)#{gap}){0,3}join#{gap}#{table}#{aliased}#{gap}(?:on|using)#{ends}"
    # What follows the table of a `select`, in a statement and not in a sentence ("select a plan from the list").
    AFTER_TABLE = /#{gap}from#{gap}#{table}#{aliased}(?:,#{maybe}\(#{maybe}values#{maybe}\(|#{gap}(?:#{[
      condition,
      joined,
      "(?:order|group)#{gap}by#{ends}",
      "(?:limit|offset)#{gap}[0-9$?:@%]"
    ].join("|")}))/i
    # The other statements, when nothing else says that the text is one.
    WHOLE = /(?:#{[
      "(?:insert(?:#{gap}[A-Za-z0-9_]{1,20}){0,3}|#{StatementText::REPLACE})#{gap}into#{gap}#{table}" \
      "(?:#{gap}as#{gap}[A-Za-z0-9_\"]{1,60})?#{maybe}(?:\\([^()]{1,2000}\\)#{maybe})?" \
      "(?:values|select|default|overriding|set)#{ends}",
      "#{StatementText::UPDATE}#{table}#{aliased}(?:#{gap}#{joined}[^\\n]{1,300}?)?#{gap}#{StatementText::SET.source}",
      "#{StatementText::DELETE}#{table}#{aliased}#{gap}(?:#{condition}|using#{ends})",
      "merge#{gap}into#{gap}#{table}#{aliased}#{gap}using(?:#{maybe}\\(#{maybe}(?:select|values|with)#{ends}|" \
      "#{gap}#{table}#{aliased}#{gap}on#{ends}[^\\n]{1,300}?=)",
      "with#{gap}(?:recursive#{gap})?#{table}#{maybe}(?:\\([^()]{1,1000}\\)#{maybe})?as#{maybe}" \
      "(?:(?:not#{gap})?materialized#{maybe})?\\(#{maybe}(?:select|insert|update|delete|values)#{ends}",
      StatementText::DO
    ].join("|")})/i
    FROM = /#{gap}from#{gap}/i
    # The first word of a whole statement, with what may be before it: the beginning, a line, or what a logger writes
    # (`DEBUG: `, `[db] `).
    WHOLE_WORD = %r{(?:[\n:\])>|]|\\n|\*/)#{space}{0,4}(#{StatementText::FIRST_WORD.source})}i
    # The beginning apart: with it in the expression above, the search would be ten times slower.
    WHOLE_START = /\A#{space}{0,4}(#{StatementText::FIRST_WORD.source})/i
    # The same, and what a program writes between two errors, or before one that is in a list, an object or brackets.
    JOINED_WORD = %r{(?:[\n:\])>|;,(\["'`]|\\n|\*/|#{space}-|caused by)#{space}{0,4}(#{StatementText::FIRST_WORD.source})}i
    # how long what comes before the word is, at most, in bytes
    BEFORE_WORD = 24
    # the quote right before a statement, with its backslashes
    OPENING_QUOTE = /\\*["'`]\z/
    # a library's error, whose statement ends where it says
    REPEATED = ["[SQL: ", "### SQL: ", "Failed query: "].freeze

    # ` - ` and what a driver says, and not the rest of a subtraction (`a - b and`).
    BY_DASH = %r{[ ]-[ ](?![A-Za-z0-9_."$?:]+#{space}*(?:\z|[,)=<>;+*/|-]|
                 (?:and|or|from|as|then|where|order|group|limit)#{ends}))(?=[a-z])}ix

    # The mongo gem's log of a command: `MONGODB | … | shop.find | STARTED | {"find" => "users", …}`. More than the contract
    # asks.
    MONGO = "MONGODB | "
    MONGO_COMMAND = /MONGODB \| [^\n]{0,300}? \| STARTED \| (?=\{)/
    # Rails refuses a number that does not fit in its column, and repeats it. More than the contract asks.
    OUT_OF_RANGE = " is out of range for ActiveModel::Type"
    NUMBER_OUT_OF_RANGE = /-?[0-9]++(?= is out of range for ActiveModel::Type)/

    # A text that is worth reading has the word of a statement, or of what an ORM writes around one.
    MAY_BE = /select|insert|update|delete|replace|merge|(?:with|call|do|create|alter)#{space}|cast\(|\][ ][\[({]|\[rows:|
              execut|syntax[ ]error|args=|query|hibernate|[0-9]ms\)|\.[0-9]{3,6}s?\)[ ]/ix

    # The same, with nothing that costs: most texts have none of them.
    MAY_BE_WORDS = ["select", "insert", "update", "delete", "replace", "merge", "with", "call", "do", "create", "alter", "cast(",
                    "] ", "[rows:", "execut", "syntax error", "args=", "query", "hibernate", "ms)", ") "].freeze

    # The loggers that only write queries, or where the queries go, by how their name starts.
    LOGGERS = /\A(?:django\.db\.backends|sqlalchemy\.engine|org\.hibernate\.(?:sql|sql_slow|type|orm\.jdbc)|
               microsoft\.entityframeworkcore\.database\.command|activerecord|ecto|gorm|prisma|typeorm|sequelize|knex|
               drizzle|doctrine)(?:\z|[.:])/ix

    module_function

    # Is this the name of the logger of an ORM's queries?
    def logger?(name) = String === name && Redact.utf8(name).match?(LOGGERS)

    # Is `word` the other with one letter missing, added or changed, or with two neighbours swapped?
    def near?(word, other)
      return false if word == other || (word.size - other.size).abs > 1

      i = 0
      i += 1 while i < word.size && word[i] == other[i]
      return word[i..] == other[(i + 1)..] if word.size < other.size
      return word[(i + 1)..] == other[i..] if word.size > other.size

      word[(i + 1)..] == other[(i + 1)..] ||
        (word[i, 2] == other[i, 2].reverse && word[(i + 2)..] == other[(i + 2)..])
    end

    # `selct 'ana'`: a database repeats it, and the ORM logs it, only where something else says that it is a query.
    def misspelt?(word) = !word.match?(WORDS) && MISSPELT.any? { |other| near?(word, other) }

    # Is the word at `at` one of those?
    def misspelt_at?(text, at) = !text.byteindex(WRITTEN_WORD, at).nil? && misspelt?(Regexp.last_match[1].downcase)

    # Is there one of the words a query starts with at `at`?
    def verb?(text, at) = !text.byteindex(VERB, at).nil?

    # The piece of a query alone (`where`, in what Sequelize gives its logger), without its values.
    def piece(text, mysql: false)
      values = StatementText::Values.new(text, mysql: mysql)
      values.hide(0, text.bytesize)
      values.to_s
    end

    def may_be?(text)
      low = text.downcase(:ascii)
      MAY_BE_WORDS.any? { |word| low.include?(word) } && text.match?(MAY_BE)
    end

    # The log of a query without its values. `known.query` is when the logger's name says it is one. With `sentences`, it
    # stops at the first query that comes after one of them (`DriverText::Sentences`). With `only_leads`, a statement with
    # nothing before it that says it is a log is not read.
    def hide(text, known, mysql, sentences = nil, only_leads: false)
      text = text.gsub(NUMBER_OUT_OF_RANGE, StatementText::REDACTED) if text.include?(OUT_OF_RANGE)
      text = command(text) if text.include?(MONGO)
      return text unless known.query || may_be?(text)

      plain = text.match?(HAS_COLOUR) ? text.gsub(COLOUR, "") : text
      log = Log.new(plain, mysql, known.gorm)
      out = log.hide(known.query, sentences&.of(plain), only_leads)
      log.found? || (known.query && out != plain) ? out : text
    end

    # The values of every whole statement of the text, and not only of the first one: errors come one inside another, and a
    # text may have many logs. `joined` says that the text has something of a database's already: only then does a ` - ` or a
    # `; ` start another one, as in an app's own `job 7 - insert …` it does not.
    def hide_each(text, known, mysql, joined)
      return text unless may_be?(text)

      Log.new(text, mysql, known.gorm).each_statement(joined ? JOINED_WORD : WHOLE_WORD)
    end

    # A text that is only a row, or the parameters alone: `('ana', 41)`. `nil` when it is not.
    def hide_row(text) = opening(text, whole: true)

    # What the text of a query's logger has between the brackets it starts with: `[db] select …`. It goes after everything
    # else, or a statement and a driver's sentence that come later would lose what says what they are.
    def hide_opening(text) = opening(text, whole: false) || text

    # The text with what is between the brackets it starts with hidden, when no lead comes before them.
    def opening(text, whole:)
      # the brackets of what is already hidden open and close nothing
      plain = text.gsub(StatementText::REDACTED, " " * StatementText::REDACTED.bytesize)
      return if !plain.match?(ROW) || (whole && !plain.match?(WHOLE_ROW))

      row = plain.match(ROW).byteoffset(0)[1]
      lead = QueryLeads.new(text, true).at(0)
      return if lead && (!whole || lead.start <= row)

      to = StatementText.last_in(plain, CLOSER[plain.getbyte(row)], row + 1, text.bytesize) || text.bytesize
      "#{text.byteslice(0, row + 1)}#{StatementText::REDACTED}#{text.byteslice(to, text.bytesize - to)}"
    end

    # The command in the log of the mongo gem.
    def command(text)
      values = StatementText::Values.new(text)
      if text.byteindex(MONGO_COMMAND)
        from = Regexp.last_match.byteoffset(0)[1] + 1
        values.cover(from, StatementText.last_in(text, "}", from, text.bytesize) || text.bytesize)
      end
      values.to_s
    end

    # What comes after the comments at a place: Rails and sqlcommenter write some before the statement.
    def past_comments(text, seek, at)
      loop do
        text.byteindex(BLANKS, at)
        opening = Regexp.last_match.byteoffset(0)[1]
        return at unless text.byteslice(opening, 2) == "/*"

        finish = seek.at("*/", opening + 2)
        return at if finish == text.bytesize

        at = finish + 2
      end
    end

    # The start of a whole statement from `start` on, with nothing before it that says so, or the end of the text.
    def whole_statement(text, start = 0, word = WHOLE_WORD)
      scanner = StringScanner.new(text)
      from = -1
      at = [start - BEFORE_WORD, 0].max
      at -= 1 while at.positive? && text.getbyte(at) & 0xC0 == 0x80
      while (at.zero? && text.byteindex(WHOLE_START)) || text.byteindex(word, at)
        at = Regexp.last_match.byteoffset(1)[0]
        unless at < start || repeated?(text, at)
          scanner.pos = at
          return at if scanner.match?(WHOLE)

          if scanner.match?(/select/i)
            from = DriverText.find(FROM, text, at) if from < at
            scanner.pos = from
            return at if scanner.match?(AFTER_TABLE)
          end
        end
        at += 1
      end
      text.bytesize
    end

    def repeated?(text, at) = REPEATED.any? { |mark| StatementText.after?(text, at, mark) }

    # One text, and the queries found in it.
    class Log
      def initialize(text, mysql, gorm)
        @text = text
        @gorm = gorm
        @scanner = StringScanner.new(text)
        @values = StatementText::Values.new(text, mysql: mysql)
        @seek = DriverText::Seeker.new(text)
        @found = false
      end

      def found? = @found

      # `after` says whether a sentence of a driver comes before the query.
      def hide(query, after, only_leads)
        leads = QueryLeads.new(@text, query)
        # what comes first is what the text is: a lead further on may be in a value, which anybody writes
        first = leads.at(0)&.start || @text.bytesize
        led(leads, only_leads || first.zero? ? 0 : before(leads, first, query, after), after)
        @values.to_s
      end

      # Hides every whole statement, each one up to where the driver says something, to the start of a log, or to the quote it is
      # between. `word` is the first one, with what may be before it.
      def each_statement(word)
        leads = QueryLeads.new(@text, false)
        start = QueryLog.whole_statement(@text, 0, word)
        while start < @text.bytesize
          to = statement(start, quote_end(start), leads)
          start = QueryLog.whole_statement(@text, [to, start + 1].max, word)
        end
        @values.to_s
      end

      private

      # Hides the statement at `start`, and says where it was to end.
      def statement(start, quote, leads)
        at = start
        loop do
          to = [quote, leads.at(at)&.start, @seek.at(CALLER, at), @seek.at(BY_DASH, at),
                @seek.at(StatementText::SAID, at)].compact.min
          return to if to < at

          at = @values.hide(at, to, log: true, texts: @gorm, start:)
          return to if at <= to
        end
      end

      # Where the quote right before `start` closes, or the end of the text.
      def quote_end(start)
        size = [start, 12].min
        mark = @text.byteslice(start - size, size).b[OPENING_QUOTE]
        finish = mark && Redact.quoted_end(@text, start, mark.force_encoding(@text.encoding))
        finish ? finish - mark.bytesize : @text.bytesize
      end

      # The query that comes before the first lead: the logger's name says that it is one, or it is a whole statement. Says
      # where it ends.
      def before(leads, first, query, after)
        if query
          start = QueryLog.past_comments(@text, @seek, 0)
          return query(0, leads: leads) if QueryLog.verb?(@text, start) || QueryLog.misspelt_at?(@text, start)
        end
        start = QueryLog.whole_statement(@text)
        return 0 if start >= first || after&.any?(0, start)

        query(start, bare: true, leads: leads)
      end

      # The queries with what an ORM writes before them, from `at` on.
      def led(leads, at, after)
        while (lead = leads.at(at))
          return if after&.any?(at, lead.start)

          at = if lead.engine then group(lead.finish, line_end(lead.finish))
               else query(lead.finish, lead.parameters, gorm: lead.gorm)
               end
        end
      end

      # Hides the query that starts at `from`, up to where it was called from, and the `parameters` after it. What looks like
      # any of them inside a value isn't one. `bare` is when nothing before the query says that it is one: what comes after it
      # may be what the driver says. With `leads`, it is before any of them, and ends at the next one.
      def query(from, parameters = nil, bare: false, gorm: false, leads: nil)
        @found = true
        at = from
        loop do
          opens = parameters ? @seek.at(parameters, at) : @text.bytesize
          to = [@seek.at(CALLER, at), opens].min
          to = [to, @seek.at(BY_DASH, at), @seek.at(StatementText::SAID, at)].min if bare
          lead = leads&.at(at)
          to = lead.start if lead&.start&.between?(1, to)
          at = @values.hide(at, to, log: true, texts: gorm || @gorm, start: from)
          next if at > to
          return to if to == @text.bytesize || to != opens

          return after_query(after(parameters, opens), parameters)
        end
      end

      # Hides the parameters that open at `opening`, and says where they end.
      def after_query(opening, parameters)
        return @values.cover(opening, @text.bytesize) if parameters.equal?(AFTER_QUERY)

        finish = line_end(opening)
        named = StatementText.last_in(@text, ALIAS, opening + 1, finish)
        group(opening, named && @text.byteslice(named, finish - named).match?(ALIAS_END) ? named : finish)
        finish
      end

      # Hides what is in the group that opens at `opening`, up to the last bracket that closes one before `to`, since a value
      # has them too.
      def group(opening, to)
        @found = true
        finish = StatementText.last_in(@text, CLOSER[@text.getbyte(opening)], opening + 1, to) || to
        @values.cover(opening + 1, finish)
      end

      # The end of what `pattern` matches at `at`, or `at` when it doesn't.
      def after(pattern, at)
        @scanner.pos = at
        @scanner.skip(pattern)
        @scanner.pos
      end

      def line_end(at) = @text.byteindex("\n", at) || @text.bytesize
    end
  end
end
