# frozen_string_literal: true

module Fita
  # `ignore_errors`, as in Sentry: errors that never go to Fita, by their type or message. A text matches when it appears,
  # with the same case, in the message or in `Type: message`; an expression, when it finds itself in either. An empty text
  # matches nothing: it would ignore every error.
  module Ignore
    module_function

    # The app's patterns. What is neither a text nor an expression is left out, and the block receives the warning.
    def read(given)
      return [] if given.nil?

      unless given.is_a?(Array)
        yield "ignore_errors must be a list of texts or regular expressions: none is ignored."
        return []
      end
      kept = given.select { |item| item.is_a?(String) || item.is_a?(Regexp) }
      yield "ignore_errors takes texts and regular expressions: the other items are left out." if kept.size < given.size
      kept.reject { |item| item == "" }
    end

    def match?(patterns, type, message)
      return false if patterns.empty?

      texts = [message, "#{type}: #{message}"]
      patterns.any? do |pattern|
        texts.any? { |text| pattern.is_a?(Regexp) ? Redact.safe_match?(pattern, text) : text.include?(pattern) }
      end
    end
  end
end
