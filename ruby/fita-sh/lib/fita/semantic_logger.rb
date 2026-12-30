# frozen_string_literal: true

require "semantic_logger"

module Fita
  # semantic_logger (and rails_semantic_logger) also goes to Fita, through an appender.
  #
  # `Fita.init` (and the Railtie, in Rails) adds the appender by itself when the app has already loaded semantic_logger;
  # this file only loads at that point, and the gem does not ask for semantic_logger. Otherwise, the app adds it by hand:
  #
  #   require "fita/semantic_logger"
  #   SemanticLogger.add_appender(appender: Fita::SemanticLogger::Appender.new)
  #
  # The payload and the named tags become fields of the log, the error goes in the `error` field (to become an error in
  # Fita, use `Fita.capture_error`), and the logger's name goes in `logger`. semantic_logger writes on a thread of its own:
  # the user, the flags and the trace of whoever wrote the line are captured right then, on the app's thread. The part of
  # the message that comes from a field with a sensitive name in the payload goes out hidden, like the field.
  module SemanticLogger
    LEVELS = { trace: "debug", debug: "debug", info: "info", warn: "warn", error: "error", fatal: "error" }.freeze
    CAPTURE = :fita_sh

    @lock = Thread::Mutex.new
    @appenders = []

    class << self
      # Adds the appender, if there is not one for this client yet.
      def install(client)
        appender = @lock.synchronize do
          next nil if @appenders.any? { |a| a.client.equal?(client) }

          Appender.new(client: client).tap { |a| @appenders << a }
        end
        return nil if appender.nil?

        ::SemanticLogger.add_appender(appender: appender)
        WrapperHook.install
        appender
      rescue StandardError
        nil
      end

      # Removes this client's appender.
      def uninstall(client)
        gone = @lock.synchronize do
          found = @appenders.select { |a| a.client.equal?(client) }
          @appenders -= found
          found
        end
        gone.each do |a|
          a.close
          ::SemanticLogger.remove_appender(a) if ::SemanticLogger.respond_to?(:remove_appender)
        end
      rescue StandardError
        nil
      end

      # Is any Fita appender on?
      def active?
        !@appenders.empty?
      end
    end

    # Fita's appender.
    class Appender < ::SemanticLogger::Subscriber
      attr_reader :client

      def initialize(client: Fita.client, **, &)
        @client = client
        super(**, &)
        @capture = method(:capture)
        ::SemanticLogger::Logger.subscribe(@capture)
      end

      def log(log)
        return true if log.respond_to?(:metric_only?) && log.metric_only?

        moment = captured(log)
        @client.log_line("semantic_logger", level_of(log),
                         origin: origin(log),
                         moment: moment.is_a?(Client::Moment) ? moment : Client::Moment.new({}, {}),
                         at: log.time.is_a?(Time) ? log.time : nil) { read(log) }
        true
      rescue StandardError
        true
      end

      def close
        ::SemanticLogger::Logger.unsubscribe(@capture) if @capture
        @capture = nil
      rescue StandardError
        nil
      end

      # `SemanticLogger.flush` (which semantic_logger also calls on the way out, after Fita's `at_exit`) waits for what has
      # just come in to be sent, up to 2 s.
      def flush
        @client.flush(2)
        nil
      rescue StandardError
        nil
      end

      private

      def origin(log) = (log.name if log.name.is_a?(String) && !log.name.empty?)

      def level_of(log) = LEVELS[log.level.to_s.to_sym] || "info"

      # The line as `[message, fields]`: the named tags, the tags, the payload, the duration and the error.
      def read(log)
        fields = {}
        fields.merge!(log.named_tags) if log.named_tags.is_a?(Hash)
        fields["tags"] = log.tags if log.tags.is_a?(Array) && !log.tags.empty?
        fields.merge!(log.payload) if log.payload.is_a?(Hash)
        fields["duration_ms"] = log.duration if log.duration.is_a?(Numeric)
        message = log.message
        if log.exception.is_a?(Exception)
          fields["error"] = Errors.field(log.exception)
          message = Errors.message_of(log.exception) if message.nil? || message.to_s.empty?
        end
        [message.nil? ? "" : message, fields]
      end

      # On the thread that wrote the line: the user, the flags and the trace at that moment.
      def capture(log)
        context = @client.snapshot(level_of(log), log.message.to_s, origin(log))
        return if context.nil?

        if log.respond_to?(:capture)
          log.capture(CAPTURE, context)
        elsif log.respond_to?(:set_context)
          log.set_context(CAPTURE, context)
        end
      rescue StandardError
        nil
      end

      def captured(log)
        if log.respond_to?(:captured)
          log.captured(CAPTURE)
        elsif log.respond_to?(:context) && log.context.is_a?(Hash)
          log.context[CAPTURE]
        end
      end
    end

    # semantic_logger's `Wrapper` appender writes to an ordinary `Logger`, which Fita also listens to: the line that goes
    # through it has already gone through Fita's appender, and does not go again.
    module WrapperHook
      def self.install
        wrapper = ::SemanticLogger::Appender::Wrapper
        wrapper.prepend(self) unless wrapper <= self
      rescue StandardError
        nil
      end

      def log(log)
        return super unless Fita::SemanticLogger.active?

        outer = Thread.current[LoggerHook::SKIP].nil?
        Thread.current[LoggerHook::SKIP] = true if outer
        begin
          super
        ensure
          Thread.current[LoggerHook::SKIP] = nil if outer
        end
      end
    end
  end
end
