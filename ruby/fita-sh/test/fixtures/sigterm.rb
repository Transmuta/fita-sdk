# frozen_string_literal: true

# SIGTERM without an app handler: sends what is left and ends by the signal, as without the SDK.
require "fita"

Fita.init
Fita.info("before the signal")
$stdout.puts "ready"
$stdout.flush
sleep 30
