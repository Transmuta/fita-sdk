# frozen_string_literal: true

require "json"

module Fita
  # A log line the app wrote as JSON (lograge, a structured logger on top of `Logger`): the object becomes a log with its
  # own level and fields. Without this the whole JSON was the message: no field could be filtered, and a
  # `"severity":"warning"` arrived as `info`. An object without a message keeps the line as the message, and still gets its
  # level and fields.
  module LogLines
    # Lines over this stay as text, unread: parsing is paid by the app.
    MAX_BYTES = 65_536
    LEVELS = {
      "debug" => %w[debug dbug trace verbose silly fine finer finest],
      "info" => %w[info information informational notice http log config],
      "warn" => %w[warn warning],
      "error" => %w[error eror err severe fatal panic dpanic crit critical alert emerg emergency]
    }.flat_map { |level, names| names.map { |name| [name, level] } }.to_h.freeze
    # The names loggers give the message, the level and the time, in order. They do not become fields.
    MESSAGE_NAMES = %w[message msg @m short_message].freeze
    LEVEL_NAMES = %w[level severity lvl levelname loglevel @l log.level].freeze
    TIME_NAMES = %w[timestamp time ts @t @timestamp].freeze
    ENVELOPE = (MESSAGE_NAMES + LEVEL_NAMES + TIME_NAMES).freeze

    module_function

    # `[message, level, fields]`, or `nil` when the line is not a JSON object (it stays as text). `level` is the one the
    # line came with, used when the object does not say its own.
    def read(line, level)
      return nil unless String === line && line.bytesize <= MAX_BYTES && line.match?(/\A\s*\{/)

      text = Redact.utf8(line).strip
      return nil unless text.end_with?("}")

      record = JSON.parse(text)
      return nil unless record.is_a?(Hash)

      message = record.values_at(*MESSAGE_NAMES).find { |value| value.is_a?(String) && !value.empty? }
      own = record.values_at(*LEVEL_NAMES).lazy.filter_map { |value| level_of(value) }.first
      [message || text, own || level, record.except(*ENVELOPE)]
    rescue *Guard::INTERNAL
      nil
    end

    # Fita's level for a logger's, by name or by pino's number; `nil` when it is not one.
    def level_of(value)
      case value
      when String then LEVELS[value.downcase]
      when Integer, Float
        if value >= 50 then "error"
        elsif value >= 40 then "warn"
        elsif value >= 30 then "info"
        else "debug"
        end
      end
    end
  end
end
