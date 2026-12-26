# frozen_string_literal: true

require "json"

module Fita
  # A value as JSON that can go inside the page's HTML, in a `<script>`: `<`, `>` and `&` become their `\u` escapes, so
  # nothing in a value (a flag's value is written in Fita, not in the app) can close the tag or open a comment, and U+2028
  # and U+2029, which end a line in older JavaScript, too. The same escapes as Rails' `json_escape`.
  module Html
    ESCAPES = { "<" => '\u003c', ">" => '\u003e', "&" => '\u0026', "\u2028" => '\u2028', "\u2029" => '\u2029' }.freeze
    UNSAFE = Regexp.union(ESCAPES.keys)

    module_function

    # What JSON cannot say becomes `null`; it never raises.
    def safe_json(value)
      Errors.dumps(value).gsub(UNSAFE, ESCAPES)
    rescue *Guard::INTERNAL
      "null"
    end
  end
end
