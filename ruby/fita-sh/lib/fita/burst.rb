# frozen_string_literal: true

module Fita
  # The burst cap on logs: a loop that logs without stopping spends the plan's GB before anyone sees it. Within a window of
  # `period` seconds, at most `max` logs go out; the window starts with the first log after the previous one ended. What was
  # dropped is said once, in a log of the SDK's own, before the next window's first log or at the flush. Logs at warn and
  # above count apart, in a window of their own: a flood of info cannot bury them. `max` 0 turns it off.
  class Burst
    Limits = Data.define(:max, :period)
    DEFAULT = Limits.new(10_000, 5.0)
    OFF = Limits.new(0, 5.0)

    # One window and what it dropped.
    class Window
      def initialize(limits)
        @limits = limits
        @start = nil
        @count = 0
        @dropped = 0
      end

      def admit(now)
        summary = 0
        if @start.nil? || now >= @start + @limits.period
          summary = @dropped
          @start = now
          @count = @dropped = 0
        end
        keep = @count < @limits.max
        keep ? @count += 1 : @dropped += 1
        [keep, summary]
      end

      def drain
        dropped = @dropped
        @dropped = 0
        dropped
      end
    end

    class << self
      # The `burst` option: `false` turns it off, and one that does not serve is the default, with the warning for the block.
      def limits(given)
        return DEFAULT if given.nil?
        return OFF if given == false

        if given.is_a?(Hash)
          given = given.transform_keys(&:to_s)
          max = given.fetch("max", DEFAULT.max)
          period = given.fetch("period", DEFAULT.period)
          serves = (given.keys - %w[max period]).empty? && max.is_a?(Integer) && max >= 0 &&
                   (period.is_a?(Integer) || period.is_a?(Float)) && period.to_f.finite? && period.positive?
          return Limits.new(max, period.to_f) if serves
        end
        yield "burst must be false or { max:, period: }, a whole number of logs and the seconds: using #{DEFAULT.max} logs " \
              "per #{DEFAULT.period.to_i} s."
        DEFAULT
      end

      # The text of the SDK's own log that says what was dropped.
      def message(count) = "fita: #{count} logs dropped by the burst cap"
    end

    def initialize(limits)
      @limits = limits
      @low = Window.new(limits)
      @high = Window.new(limits)
      after_fork
    end

    # Does the log written at `now` (in seconds) go out, and how many the window before it dropped, to say first. `high`:
    # a log at warn or above.
    def admit(now, high)
      return [true, 0] if @limits.max.zero?

      synchronize { (high ? @high : @low).admit(now) }
    end

    # How many were dropped and not said yet; the window goes on, counting drops from zero.
    def drain
      synchronize { @low.drain + @high.drain }
    end

    # In the child of a `fork`, the lock may have come closed by a thread that stayed in the parent.
    def after_fork
      @lock = Thread::Mutex.new
    end

    private

    def synchronize(&)
      @lock.synchronize(&)
    rescue ThreadError
      yield # inside a `trap` there is no lock
    end
  end
end
