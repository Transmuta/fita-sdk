# frozen_string_literal: true

# Rails.logger from Rails 7.1 on repeats the line on several loggers: Fita gets it once. Here, a minimal BroadcastLogger
# with the same shape (without Rails).
require "logger"

module ActiveSupport
  class BroadcastLogger
    def initialize(*loggers)
      @broadcasts = loggers
    end

    def info(*args, &block)
      @broadcasts.each { |logger| logger.info(*args, &block) }
    end
  end
end

require "fita"
Fita.init
logger = ActiveSupport::BroadcastLogger.new(Logger.new($stdout), Logger.new($stdout))
logger.info("only once")
Fita.close(3)
