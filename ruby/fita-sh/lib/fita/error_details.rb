# frozen_string_literal: true

module Fita
  # What an error says besides its type, message and stack: the code and the names that the system and the database drivers
  # put on it (`ECONNREFUSED`; `23505` and the constraint that was broken), and the errors inside one that gathers several.
  #
  # A closed list, and never everything on the error: a driver also puts the row's values there (Postgres's detail, the
  # `sql` and the `binds` of `ActiveRecord::StatementInvalid`), and an HTTP client, the whole request with its headers.
  module ErrorDetails
    # Fita's name, and the methods where Ruby's libraries keep it.
    NAMES = {
      "code" => %i[code],
      "errno" => %i[errno error_number error_code], # Errno::*, Mysql2::Error, Trilogy::Error
      "syscall" => %i[syscall],
      "hostname" => %i[hostname],
      "address" => %i[address],
      "port" => %i[port],
      "status" => %i[status response_status http_status http_code], # Faraday, Stripe, RestClient
      "statusCode" => %i[statusCode status_code],
      "severity" => %i[severity],
      "sqlState" => %i[sqlState sql_state],
      "schema" => %i[schema],
      "table" => %i[table],
      "column" => %i[column],
      "constraint" => %i[constraint]
    }.freeze
    # The fields of `PG::Error#result`. Never the message's detail, which has the row's values.
    POSTGRES = {
      "code" => :PG_DIAG_SQLSTATE, "severity" => :PG_DIAG_SEVERITY_NONLOCALIZED, "schema" => :PG_DIAG_SCHEMA_NAME,
      "table" => :PG_DIAG_TABLE_NAME, "column" => :PG_DIAG_COLUMN_NAME, "constraint" => :PG_DIAG_CONSTRAINT_NAME
    }.freeze
    # The rest of a Postgres message, after its own sentence: `\nDETAIL:  …`, or `\nDETALHE:  …`, in the server's language.
    POSTGRES_REST = /\A((?:PG::\w+: )?\p{Lu}+:  .*?)\n\p{Lu}[\p{Lu} ]*(?: \d+)?: .*\z/m
    MAX_TEXT = 200
    MAX_ERRORS = 10

    module_function

    # The details of the error and of what caused it, by name: the closest to the error the app saw wins.
    def of(error)
      out = {}
      seen = {}.compare_by_identity
      waiting = [error]
      while !waiting.empty? && seen.size < MAX_ERRORS
        current = waiting.shift
        next if !(Exception === current) || seen.key?(current)

        seen[current] = true
        out = own(current).merge(out)
        waiting.concat(inner(current)) << Errors.cause_of(current)
      end
      out
    end

    # The message without what Postgres adds to it, the row's values and a piece of the query. ActiveRecord copies that text
    # to its own error, so what counts is any Postgres error in the chain.
    def without_rows(message, error)
      return message unless defined?(::PG::Error) && message.include?("\n")

      MAX_ERRORS.times do
        return message if error.nil?
        break if ::PG::Error === error

        error = Errors.cause_of(error)
      end
      return message unless ::PG::Error === error

      said = Redact.utf8(error.result&.error_field(::PG::Result::PG_DIAG_MESSAGE_PRIMARY).to_s)
      at = said.empty? ? nil : message.index(said)
      at ? message[0, at + said.length] : message
    rescue *Guard::INTERNAL
      message.lines.first.to_s.chomp
    end

    # The same for a text alone, of an error somebody else already wrote (an OpenTelemetry instrumentation).
    def without_rows_text(text) = text[POSTGRES_REST, 1] || text

    # The details on this error alone.
    def own(error)
      out = {}
      NAMES.each do |name, methods|
        value = methods.lazy.filter_map { |method| plain(ask(error, method)) }.first
        out[name] = value unless value.nil?
      end
      system = SystemCallError === error && error.class.name.to_s[/\AErrno::(.+)/, 1]
      out["code"] ||= system if system
      postgres(error, out)
      out
    rescue *Guard::INTERNAL
      out
    end

    # The errors inside one that gathers several (`Concurrent::MultipleErrors`). Another library's `errors` can be a list of
    # anything (a validation's issues): only real errors count.
    def inner(error)
      list = ask(error, :errors)
      Array === list ? list.first(MAX_ERRORS).grep(Exception) : []
    rescue *Guard::INTERNAL
      []
    end

    # What the error answers to `method`, if it is a plain reader.
    def ask(error, method)
      return nil unless error.respond_to?(method)

      error.public_send(method) if error.method(method).arity.between?(-1, 0)
    rescue *Guard::INTERNAL
      nil
    end

    def plain(value)
      case value
      when String, Symbol
        text = Redact.utf8(value.to_s)
        text.empty? ? nil : text[0, MAX_TEXT]
      when Integer then value
      when Float then value.finite? ? value : nil
      end
    end

    def postgres(error, out)
      return unless defined?(::PG::Error) && defined?(::PG::Result) && ::PG::Error === error

      result = error.result
      return if result.nil?

      POSTGRES.each do |name, field|
        next unless ::PG::Result.const_defined?(field)

        value = plain(result.error_field(::PG::Result.const_get(field)))
        out[name] = value if value
      end
    end
  end
end
