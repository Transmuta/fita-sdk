# frozen_string_literal: true

# A server that forks (Puma in cluster mode, Unicorn): the child brings the queue and the flags thread up to date, and
# what was in the parent's queue does not go out twice.
require "fita"

Fita.init
Fita.ready(3)
Fita.info("before the fork")
pid = fork do
  poller = Fita.client.instance_variable_get(:@flags).instance_variable_get(:@poller)
  $stdout.puts "child: flags #{poller&.alive? ? "alive" : "stopped"}"
  Fita.info("from the child")
  $stdout.puts "child: close #{Fita.close(3)}"
end
Process.wait(pid)
$stdout.puts "child exited with #{$?.exitstatus}"
Fita.info("from the parent afterwards")
$stdout.puts "parent: close #{Fita.close(3)}"
