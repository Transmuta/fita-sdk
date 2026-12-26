# frozen_string_literal: true

module Fita
  # The app's `Logger` also goes to Fita.
  #
  # The SDK does not load `logger` (on Ruby 4 it became a "bundled" gem, and asking for it here would be a
  # dependency): if the app has already loaded it, `Logger#add` gets a module in front; if not yet, the SDK waits for
  # the class to show up (`Object.const_added`) and hooks it then. `Logger#add` is the funnel for every level
  # (`info`, `warn`…) and every subclass, including Rails' `ActiveSupport::Logger`, without asking for Rails. The
  # level the app configured on the logger applies: what it does not write, Fita does not get.
  #
  # `Rails.logger` from Rails 7.1 on is an `ActiveSupport::BroadcastLogger`, which repeats each line on several
  # loggers (the file and the screen, in development): the line goes only once.
  module LoggerHook
    BROADCAST = :__fita_sh_broadcast
    # The line that semantic_logger passes on to an ordinary `Logger` (the `Wrapper` appender), and which has already
    # gone through Fita's appender.
    SKIP = :__fita_sh_skip_logger
    LEVELS = %w[debug info warn error error error].freeze

    @clients = []
    @mutex = Thread::Mutex.new

    class << self
      # Starts sending to `client` what the app writes, or waits for `Logger` to show up.
      def attach(client)
        @mutex.synchronize { @clients << client unless @clients.include?(client) }
        if defined?(::Logger) && !Object.autoload?(:Logger)
          install
        else
          watch
        end
      end

      # Stops sending to `client`. The modules stay, and without a client they do nothing.
      def detach(client)
        @mutex.synchronize { @clients.delete(client) }
      end

      def install
        ::Logger.prepend(Add) unless ::Logger <= Add
        if defined?(::ActiveSupport::BroadcastLogger) && !(::ActiveSupport::BroadcastLogger <= Broadcast)
          ::ActiveSupport::BroadcastLogger.prepend(Broadcast)
        end
      rescue StandardError, ScriptError
        nil
      end

      # Waits for the app to load `logger`.
      def watch
        Object.singleton_class.prepend(Watch) unless Object.singleton_class <= Watch
      rescue StandardError
        nil
      end

      # The level of the line, or `nil` when it does not go to Fita (the logger does not write it, or nobody asked for
      # it).
      def severity(logger, severity)
        return nil if @clients.empty?

        sev = severity.nil? ? 5 : Integer(severity)
        return nil if logger.instance_variable_get(:@logdev).nil? || sev < logger.level

        sev
      rescue StandardError
        nil
      end

      # Sends the line to each client that is on.
      def deliver(severity, message, progname)
        return if @clients.empty? || Thread.current[SKIP]

        mark = Thread.current[BROADCAST]
        if mark
          return if mark[0]

          mark[0] = true
        end
        level = LEVELS[severity.clamp(0, 5)]
        origin = progname.is_a?(String) && !progname.empty? ? progname : nil
        # a line in JSON says its own level
        message, level, fields = LogLines.read(message, level) || [message, level, nil]
        @clients.dup.each do |client|
          client.log_line("logger", level, origin: origin) { fields ? [message, fields] : read(message) }
        end
      rescue StandardError
        nil
      end

      private

      # What the app passed to `Logger`, as `[message, fields]`.
      def read(message)
        case message
        when Exception then [Errors.message_of(message), { "error" => Errors.field(message) }]
        when Hash
          fields = message.transform_keys(&:to_s)
          [fields.delete("message"), fields]
        else [message, {}]
        end
      end
    end

    # In front of `Logger#add`: sends to Fita and goes on as the app configured.
    module Add
      def add(severity, message = nil, progname = nil, &block)
        sev = LoggerHook.severity(self, severity)
        return super if sev.nil?

        progname = @progname if progname.nil?
        if message.nil?
          if block
            message = yield
            return super(severity, nil, progname) { nil } if message.nil?
          else
            message = progname
            progname = @progname
          end
        end
        LoggerHook.deliver(sev, message, progname)
        super(severity, message, progname)
      end
    end

    # In front of `ActiveSupport::BroadcastLogger`: marks the line, so that it goes only once.
    module Broadcast
      %i[add log debug info warn error fatal unknown].each do |name|
        define_method(name) do |*args, **kw, &blk|
          outer = Thread.current[BROADCAST].nil?
          Thread.current[BROADCAST] = [false] if outer
          begin
            super(*args, **kw, &blk)
          ensure
            Thread.current[BROADCAST] = nil if outer
          end
        end
      end
    end

    # Waits for the app's `class Logger`, when it loads `logger` after `Fita.init`.
    module Watch
      def const_added(name)
        super
        LoggerHook.install if name == :Logger && equal?(::Object) && !autoload?(:Logger)
      rescue StandardError
        nil
      end
    end
  end
end
