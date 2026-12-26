# frozen_string_literal: true

module Fita
  # The thread pools of concurrent-ruby (which Rails brings, and ActiveJob's `:async`, `load_async` and the futures use):
  # a task runs with the user and the context of whoever handed it over. Without this, a worker would keep the ones of the
  # request it was born in, and put that user on everybody's tasks.
  module Pools
    @clients = []

    class << self
      # Hooks the pools, if the app has loaded them. Calling it again does not hook twice.
      def attach(client)
        return unless defined?(::Concurrent::RubyExecutorService)

        @clients |= [client]
        ::Concurrent::RubyExecutorService.prepend(Hook) unless ::Concurrent::RubyExecutorService <= Hook
      rescue *Guard::INTERNAL
        nil
      end

      def detach(client)
        @clients -= [client]
      end

      # The task, to run with what is around now.
      def carry(task)
        @clients.reduce(task) { |inner, client| client.carrying(inner) }
      rescue *Guard::INTERNAL
        task
      end
    end

    # In front of `Concurrent::RubyExecutorService#post`.
    module Hook
      def post(*, &task)
        task ? super(*, &Pools.carry(task)) : super
      end
    end
  end
end
