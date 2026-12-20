# frozen_string_literal: true

# The real semantic_logger, without Rails: `Fita.init` adds Fita's appender by itself, the log keeps going where it
# went before (the screen and an ordinary `Logger`, through the `Wrapper` appender), and each line goes once to
# Fita, with the user of the thread that wrote it (semantic_logger writes on a thread of its own). SYNC=1 runs in
# synchronous mode.
#
#   bundle exec ruby semantic.rb
require "semantic_logger"
require "logger"
require "json"
require "fita"

SemanticLogger.sync! if ENV["SYNC"]
SemanticLogger.default_level = :info
SemanticLogger.add_appender(io: $stdout, formatter: :default)
SemanticLogger.add_appender(logger: Logger.new($stdout))

Fita.init(service: "semantic")

log = SemanticLogger["Billing"]
Fita.with_user("u_9") do
  log.info("charging with password s3cr3t-x", order: 7, senha: "s3cr3t-x")
end
log.tagged(shop: "downtown") { log.warn("slow", order: 9) }
log.error("failed", RuntimeError.new("gateway down"))
log.debug("below the level")
log.info(order: 8) # only the payload

SemanticLogger.flush
puts "FACTS #{JSON.generate("close" => Fita.close(5))}"
