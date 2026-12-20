# frozen_string_literal: true

module Fita
  # A one-time signal, which is waited for with a timeout: the flag rules arrived, the thread should stop.
  class Latch
    def initialize
      @mutex = Thread::Mutex.new
      @cond = Thread::ConditionVariable.new
      @set = false
    end

    # Gives the signal and wakes up whoever is waiting.
    def set
      @mutex.synchronize do
        @set = true
        @cond.broadcast
      end
    end

    # Has the signal come yet?
    def set?
      @set
    end

    # `true` if the signal came within the timeout.
    def wait(timeout)
      deadline = Transport.monotonic + timeout
      @mutex.synchronize do
        until @set
          left = deadline - Transport.monotonic
          return false if left <= 0

          @cond.wait(@mutex, left)
        end
        true
      end
    end
  end
end
