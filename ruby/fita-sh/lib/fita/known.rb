# frozen_string_literal: true

module Fita
  # What is known of a text besides what is written in it, from the item it is in: that the error is MySQL's or MariaDB's, that
  # the logger is the one of an ORM's queries, and that GORM wrote it, which puts its values between double quotes
  # (`contract/driver_text.json`, `items`).
  module Known
    Facts = Struct.new(:mysql, :query, :gorm)
    NOTHING = Facts.new(false, false, false).freeze
    QUERY = Facts.new(false, true, false).freeze

    # Trilogy is the driver of GitHub, which Rails has an adapter for
    MYSQL_CLASS = /my_?sql|mariadb|trilogy/i
    MYSQL_CODE = /\AER_[A-Z]/
    # how a stack names the file of a driver
    MYSQL_FILE = %r{[\\/](?:mysql2?|mariadb|trilogy)[\\/-]}

    module_function

    # What an item says of its texts: that the logger is an ORM's, or that the database is MySQL.
    def of(log, data)
      query = log && QueryLog.logger?(dig(data, %w[logger]))
      return Facts.new(true, query, false) if mysql_item?(data)

      query ? QUERY : NOTHING
    rescue *Guard::INTERNAL
      NOTHING
    end

    # Is the item about an error of MySQL or MariaDB? What the app wrote beside it repeats the same statement.
    def mysql_item?(data)
      return true if [[], %w[error], %w[err], %w[extra]].any? { |path| mysql_error?(dig(data, path)) }

      chain = dig(data, %w[exception values])
      Array === chain && chain.first(Redact::MAX_ITEMS).any? do |value|
        frames = dig(value, %w[stacktrace frames])
        mysql_error?(value) || (Array === frames && frames.last(Redact::MAX_ITEMS).any? { |frame| mysql_frame?(frame) })
      end
    end

    def mysql_frame?(frame)
      %w[filename module].any? { |name| said?(dig(frame, [name]), MYSQL_CLASS) }
    end

    # The error of a MySQL or MariaDB driver: its number with its state, its code, or its class.
    def mysql_error?(error)
      return false unless Hash === error

      code, errno, state = %w[code errno sqlState].map { |name| error[name] || error["error.#{name}"] }
      return true if said?(code, MYSQL_CODE) || (Integer === errno && String === state)

      error.values_at("name", "type").any? { |text| said?(text, MYSQL_CLASS) } || said?(error["stack"], MYSQL_FILE)
    end

    def said?(text, pattern) = String === text && Redact.utf8(text).match?(pattern)

    def dig(data, path)
      path.reduce(data) { |node, key| Hash === node ? node[key] : nil }
    end
  end
end
