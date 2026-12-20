# frozen_string_literal: true

# Minimal Sidekiq and GoodJob, with the same shape as the real ones (which run in ruby/jobs, with Redis and Postgres):
# `Fita.init` hooks into them by itself. And the worker that forks per job and leaves with `exit!`, which skips `at_exit`.
module Sidekiq
  # the server middleware chain and the error_handlers, the way Sidekiq's configuration gives them
  module Config
    class << self
      def error_handlers = (@error_handlers ||= [])
      def middleware = (@middleware ||= [])
      def add(kind) = middleware << kind
      def server_middleware = yield(self)
    end
  end

  def self.configure_server = yield(Config)

  # A job in the worker: the middleware around it, and the error_handlers with whatever escapes it.
  def self.work(hash, &)
    Config.middleware.first.new.call(Object.new, hash, hash["queue"], &)
  rescue StandardError => e
    Config.error_handlers.each { |handler| handler.call(e, { job: hash }, nil) }
  end
end

module GoodJob
  def self._on_thread_error(error) = $stdout.puts("the app's on_thread_error: #{error.message}")
end

require "fita"
Fita.init
Fita.client.hook_libraries # the Railtie calls it again, and nothing is hooked twice

Sidekiq.work({ "class" => "AddWorker", "jid" => "s-1", "queue" => "default" }) { Fita.info("added") }
Sidekiq.work({ "class" => "ChargeWorker", "jid" => "s-2", "queue" => "payments" }) { raise IOError, "gateway down" }
Sidekiq.work({ "class" => "JobWrapper", "wrapped" => "NotifyJob", "jid" => "s-3" }) { raise KeyError, "missing key" }
# what fails outside the middleware (a job class that does not exist) is only seen by the error_handler
handler, = Sidekiq::Config.error_handlers
handler.call(NameError.new("GoneWorker"), { job: { "class" => "GoneWorker", "jid" => "s-4", "queue" => "default" } })
handler.call(ArgumentError.new("no job at all"))
GoodJob._on_thread_error(RuntimeError.new("GoodJob's thread"))

if Process.respond_to?(:fork)
  pid = fork do
    Sidekiq.work({ "class" => "ChildWorker", "jid" => "s-5" }) { Fita.info("from the child") }
    exit!(0)
  end
  Process.wait(pid)
end
Fita.close(3)
