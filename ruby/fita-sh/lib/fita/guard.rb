# frozen_string_literal: true

module Fita
  # What keeps the SDK from taking the app down: every public call runs inside `run`. An error in the SDK itself
  # becomes a warning on `$stderr`, at most one per minute for each topic, and the app gets the `fallback`.
  class Guard
    # What never escapes a public call. `SystemExit`, `Interrupt` and signals go their own way.
    INTERNAL = [StandardError, ScriptError, SystemStackError].freeze
    PREFIX = "[fita]"
    INSIDE = :__fita_sh_inside
    NOTICE_EVERY = 60.0

    # `stderr` is only for the tests: without it, the `$stderr` at the time of each warning is used.
    def initialize(stderr = nil)
      @stderr = stderr
      @lock = Thread::Mutex.new
      @warned = {}
    end

    # Runs the block and returns what it returns, or the `fallback` if it fails. A call born inside another one (a
    # `before_send` that writes a log, the `to_s` of an object that calls Fita) does not run: it would go into itself
    # forever.
    def run(name, fallback)
      return fallback if Thread.current[INSIDE]

      begin
        Thread.current[INSIDE] = true
        yield
      rescue *INTERNAL => e
        defect(name, e)
        fallback
      ensure
        Thread.current[INSIDE] = nil
      end
    end

    # The warning about a defect in the SDK itself.
    def defect(name, error)
      notify("internal:#{name}", "internal error in #{name}, the app carries on: #{Errors.message_of(error)}")
    end

    # A warning, at most one per minute for each topic. It does not go through `Logger`, so it never comes back to
    # Fita as a log.
    def notify(topic, message)
      say(message) if @lock.synchronize { due?(topic) }
    rescue ThreadError
      # inside a `trap` there is no lock: the warning goes out without it, and the app does not see the error
      say(message) if due?(topic)
    end

    # Writes to `$stderr`, with no limit on how many times.
    def say(message)
      (@stderr || $stderr).write("#{PREFIX} #{message}\n")
    rescue *INTERNAL
      nil
    end

    # In the child of a `fork`, the lock may have come closed by a thread that stayed in the parent.
    def after_fork
      @lock = Thread::Mutex.new
    end

    private

    def due?(topic)
      now = Transport.monotonic
      last = @warned[topic]
      return false if last && last > now - NOTICE_EVERY

      @warned[topic] = now
      true
    end
  end
end
