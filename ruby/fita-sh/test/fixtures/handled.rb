# frozen_string_literal: true

# The app that handles its own error decides how it exits.
require "fita"

Fita.init

begin
  raise ArgumentError, "handled by the app"
rescue ArgumentError => e
  Fita.capture_error(e)
  warn "the app handled it its own way: #{e.message}"
  exit 1
end
