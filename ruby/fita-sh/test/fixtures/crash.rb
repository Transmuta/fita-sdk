# frozen_string_literal: true

# The error that escapes unhandled: the process exits with 1, Ruby writes the error, and it arrives.
require "fita"

Fita.init

def charge
  raise TypeError, "unhandled crash"
end

charge
