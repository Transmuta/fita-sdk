# frozen_string_literal: true

# The error that escapes unhandled (e2e/README.md): the process has to exit with 1, and the error has to arrive.
require "fita"

Fita.init

def process
  raise TypeError, "unhandled crash #{ENV.fetch("FITA_RELEASE", "")}"
end

process
