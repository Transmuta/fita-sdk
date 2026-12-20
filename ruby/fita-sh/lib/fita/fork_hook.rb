# frozen_string_literal: true

module Fita
  # `fork` (Puma in cluster mode, Unicorn, Passenger, Sidekiq Enterprise): in the child, the sending thread did not
  # come along, and what was queued belongs to the parent. `Process._fork` (Ruby 3.1 on) is the path of every `fork`,
  # `Process.fork` and `IO.popen("-")`, and it is there that the child brings the queues and the flags thread up to
  # date, before running any of the app's code.
  module ForkHook
    @forked = false
    # weak: a client the app let go of can be collected
    @clients = ObjectSpace::WeakMap.new

    class << self
      # Notifies `client` (its `after_fork`) in every child of this process.
      def watch(client)
        @clients[client] = true
      end

      # Puts the hook on `fork`. Calling it again does not add a second one.
      def install
        Process.singleton_class.prepend(Hook) unless Process.singleton_class <= Hook
      rescue StandardError
        nil
      end

      # Is this process the child of a `fork`?
      def forked?
        @forked
      end

      # This process has just been born from a `fork`.
      def child!
        @forked = true
        @clients.each_key { |client| client.__send__(:after_fork) }
      rescue StandardError
        nil
      end
    end

    # In front of `Process._fork`.
    module Hook
      def _fork
        pid = super
        ForkHook.child! if pid.zero?
        pid
      end
    end
  end
end
