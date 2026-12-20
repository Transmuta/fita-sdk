# frozen_string_literal: true

# The app that loads logger after init: Fita hooks into it when the class shows up.
require "fita"

Fita.init
require "logger"
log = Logger.new($stdout, progname: "shop", level: Logger::INFO)
log.info("order 88231 confirmed")
log.debug("below the logger's level")
Fita.close(3)
