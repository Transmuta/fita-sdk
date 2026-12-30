# frozen_string_literal: true

module Fita
  # An object with a query and its parameters in the fields beside it (`contract/driver_text.json`, `items`): knex, Prisma's
  # event, TypeORM's error, Laravel, GORM, and the same object turned into text.
  module QueryFields
    # The fields with a query's parameters. `instance` is the row, in what Sequelize gives its logger.
    BINDS = %w[params parameters binds bind bindings args values replacements instance].freeze
    QUERIES = %w[sql query statement raw].freeze
    NUMBERED = /\A[0-9]{1,9}\z/

    space = "[#{StatementText::SPACES}]"
    # A field with a query or with its parameters, in an object turned into text: `"sql":"`, `{ params: [`, `:sql=>"`.
    FIELD = /(?:\A|[#{StatementText::SPACES},{(\[]):?(\\*["'])?(?:(#{QUERIES.join("|")})|(?:#{BINDS.join("|")}))(\\*["'])?
             #{space}{0,4}(?:=>|:)#{space}{0,20}(\\*["'`]|[\[{]|-?[0-9][A-Za-z0-9_.]*)/ix
    HAS_QUERY = /sql|query|statement|raw/i

    module_function

    def bind?(name) = BINDS.include?(name.downcase)

    # Is the field the one with the query?
    def query?(name) = QUERIES.include?(name.downcase)

    # Does the object have a query, with its parameters beside it? Sequelize's second argument has them alone, and is known by
    # its two flags.
    def in?(fields)
      return true if [true, false].include?(fields["plain"]) && [true, false].include?(fields["raw"])

      fields.any? do |name, value|
        String === value && query?(name) && starts_query?(Redact.utf8(value), misspelt: gorm?(fields))
      end
    end

    # What GORM gives a structured logger: `{"duration" => "0.387ms", "rows" => 2, "sql" => "…"}`.
    def gorm?(fields) = fields.key?("rows") && fields.key?("duration") && String === fields["sql"]

    # Is the item's message a query that waits for its parameters: `select … where "email" = ?`?
    def waits?(message)
      return false unless String === message

      text = Redact.utf8(message)
      text.match?(/[?$%:@]/) && text.match?(StatementText::PLACEHOLDER) && starts_query?(text)
    end

    # The fields with the parameters of the query in the message: numbered, or a list.
    def listed?(name, value)
      return true if name.match?(NUMBERED)
      return false unless name.casecmp?("context")

      Array === value || (Hash === value && value.keys.all? { |key| Redact.text_of(key).match?(NUMBERED) })
    end

    def starts_query?(text, misspelt: false)
      start = QueryLog.past_comments(text, DriverText::Seeker.new(text), 0)
      StatementText::Starts.new(text).at?(start) || (misspelt && QueryLog.misspelt_at?(text, start))
    end

    # An object with a query, turned into text: `{"query":"select … = ?","bindings":["ana"],"time":0.5}`. The query stays
    # without its values, and the parameters go. With no statement in it, the text is the app's.
    def hide(text, mysql, sentences = nil)
      # knex's has a rule of its own
      return text if !text.match?(/[{\[]/) || !text.match?(HAS_QUERY) || text.include?("__knexQueryUid")

      fields = read(text, sentences&.of(text))
      return text if fields.none?(&:first)

      out = +""
      done = 0
      fields.each do |query, from, to|
        # each one on its own: a quote that never closes would be looked for in the rest of the text, for each of them
        value = text.byteslice(from, to - from)
        hidden = value.match?(QueryLog::NOT_BLANK) ? StatementText::REDACTED : value
        out << text.byteslice(done, from - done) << (query ? QueryLog.piece(value, mysql: mysql) : hidden)
        done = to
      end
      out << text.byteslice(done, text.bytesize - done)
    end

    # The fields in the text: whether each one has the query, and where its value is.
    def read(text, after)
      starts = StatementText::Starts.new(text)
      fields = []
      at = 0
      while text.byteindex(FIELD, at)
        found = Regexp.last_match
        opening, at = found.byteoffset(0)
        field = field(text, found, at, starts) or next
        break if field.first && after&.any?(fields.empty? ? 0 : fields.last.last, opening)

        fields << field
        at = [at, field.last].max
      end
      fields
    end

    def field(text, found, from, starts)
      _, opening, query, closing, value = found.to_a
      return if opening != closing || StatementText.at?(text, from - 1, StatementText::REDACTED)

      quoted = value.end_with?("\"", "'", "`")
      return if query && !(quoted && starts.at?(from))
      return [!query.nil?, from, before_end(text, Redact.quoted_end(text, from, value), value.bytesize)] if quoted
      return [false, from - value.bytesize, from] unless value.match?(/[\[{]/)

      # what closes it is the text's own bracket, and not the last byte of a list that was cut
      [false, from, before_end(text, Redact.nested_end(text, from - 1), 1)]
    end

    def before_end(text, finish, size) = finish ? finish - size : text.bytesize
  end
end
