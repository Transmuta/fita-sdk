# frozen_string_literal: true

# The end of the process (the normal one, the error that escapes and SIGTERM): the open period goes out, with the last
# reading of the process.
require "fita"

Fita.init
2.times { Fita.metric("orders", 1, type: :counter) }
raise TypeError, "unhandled crash" if ENV["HOW"] == "error"

if ENV["HOW"] == "signal"
  Process.kill("TERM", Process.pid)
  sleep
end
