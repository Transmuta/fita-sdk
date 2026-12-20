# frozen_string_literal: true

require "etc"

module Fita
  # The process metrics, with OpenTelemetry's names: CPU, memory, threads and GC. Only what the standard library already
  # measures, read once per send.
  #
  # The machine's (`system.*`) are left out: inside a container, the process sees the host's CPU and memory, and every app
  # would send the whole machine's numbers as if they were its own. Sending those is the job of the collector, which runs
  # on the machine.
  class Runtime
    # where the process is a function that freezes between calls, and each instance has its own machine name
    SERVERLESS = %w[AWS_LAMBDA_FUNCTION_NAME VERCEL K_SERVICE FUNCTIONS_WORKER_RUNTIME NETLIFY].freeze
    CPU_MAX = "/sys/fs/cgroup/cpu.max"
    STATM = "/proc/self/statm"

    class << self
      # Is the process a serverless function (Lambda, Vercel, Cloud Run…)?
      def serverless?
        SERVERLESS.any? { |name| !ENV.fetch(name, "").strip.empty? }
      end

      # How many cores the process can use: the ones the system allows, and the container's CPU limit.
      def cores(available = Etc.nprocessors, limit = read(CPU_MAX))
        quota, period = limit.to_s.split.map { |n| Integer(n, exception: false) }
        available = [1, available].max
        quota && period&.positive? ? (quota / period).clamp(1, available) : available
      end

      # Resident memory, in bytes. The standard library only provides it on Linux.
      def memory
        pages = Integer(read(STATM).to_s.split[1], exception: false)
        pages && (pages * Etc.sysconf(Etc::SC_PAGESIZE))
      rescue StandardError
        nil
      end

      def read(path)
        File.read(path)
      rescue SystemCallError
        nil
      end
    end

    # Starts measuring when created: what had already added up (CPU, GC time) does not count.
    def initialize
      @at = Transport.monotonic
      @cpu = cpu
      @gc = gc_ms
    end

    # `record.call(name, value, labels, type, unit)`, once per number.
    def read(record)
      now = Transport.monotonic
      used = cpu
      elapsed = now - @at
      if @cpu && used && elapsed.positive?
        record.call("process.cpu.utilization", ((used - @cpu) / elapsed / Runtime.cores).clamp(0.0, 1.0), nil, "gauge", "1")
      end
      @at = now
      @cpu = used
      rss = Runtime.memory
      record.call("process.memory.usage", rss, nil, "gauge", "By") if rss
      record.call("process.thread.count", Thread.list.size, nil, "gauge", "{thread}")
      before = @gc
      @gc = gc_ms
      record.call("ruby.gc.duration", (@gc - before) / 1000.0, nil, "counter", "s") if before && @gc && @gc > before
      live = GC.stat[:heap_live_slots]
      record.call("ruby.memory.live_objects", live, nil, "gauge", "{object}") if live
    end

    private

    def cpu
      Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID)
    rescue NameError, SystemCallError
      nil
    end

    # the total time of the collections, in milliseconds
    def gc_ms
      GC.stat[:time]
    end
  end
end
