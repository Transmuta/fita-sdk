# frozen_string_literal: true

# With an app handler, the app decides; its exit goes through at_exit, which sends what is left.
require "fita"

Fita.init
trap("TERM") do
  puts "the app left its own way"
  exit 3
end
Fita.info("before the signal")
$stdout.puts "ready"
$stdout.flush
sleep 30
