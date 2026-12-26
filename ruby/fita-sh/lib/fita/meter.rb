# frozen_string_literal: true

module Fita
  # The metrics period: gathers what the app, the requests and the process measure (`Metrics::Aggregator`) and, every
  # `interval`, puts one point per series in the queue.
  class Meter
    # how many points go in one item of the queue
    POINTS_PER_ITEM = 500

    def initialize(config, lanes, guard, interval)
      @config = config
      @lanes = lanes
      @guard = guard
      @interval = interval
      @closed = false
      begin_period
    end

    # Does the duration of requests go to Fita?
    def requests?
      @config.metrics == "all" && !@closed
    end

    # Adds one measurement to the period.
    def record(name, value, labels, type, unit)
      return if @closed

      # a call wakes the timer up again if it died: `Process.daemon` switches processes without going through the
      # `fork` hook
      start_timer unless @timer&.alive?
      @aggregator.record(name, value, labels, type, unit)
    end

    # The measurement of a request that has just started.
    def measure(method)
      return Requests::Measure.new(method) { nil } unless requests?

      aggregator = @aggregator
      Requests::Measure.new(method) do |seconds, labels|
        # a request that started before a fork belongs to another aggregator, and does not count here
        if aggregator.equal?(@aggregator)
          @guard.run("requests", nil) { record("http.server.request.duration", seconds, labels, "histogram", "s") }
        end
      end
    end

    # Closes the period: one point per series. `read_runtime` also reads the process numbers. The app's `flush` does
    # not read them: in a function that calls it on every request, they would go out each time.
    def send_period(read_runtime)
      return if @closed

      @runtime.read(@aggregator.method(:record)) if read_runtime && @runtime
      points = @aggregator.drain
      from = @period
      @period = [from, realtime].max
      return if points.empty? || @lanes.dry? { "#{points.size} metrics" }

      points.each_slice(POINTS_PER_ITEM) do |slice|
        @lanes["metrics"].push(Metrics.payload(slice, from, @period, resource, Endpoint::SDK), 1)
      end
    end

    # The last period, on `close` or at the end of the process: the process numbers go only once.
    def send_last
      first = !@last_read
      @last_read = true
      send_period(first)
    end

    # Stops the timer. The last period has already gone out through `send_last`.
    def close
      @closed = true
      @stop.set
    end

    # What had been added up belongs to the parent, which sends it; and the timer and the lock did not come along.
    def after_fork
      begin_period unless @closed
    end

    private

    def begin_period
      @aggregator = Metrics::Aggregator.new(@config.policy) { |topic, message| @guard.notify(topic, message) }
      @period = realtime
      @last_read = false
      # in a serverless function, the process freezes between calls, and its numbers mean nothing
      @runtime = @config.metrics == "all" && !Runtime.serverless? ? Runtime.new : nil
      start_timer
    end

    def start_timer
      @stop = stop = Latch.new
      @timer = Transport.background("fita-metrics-timer") do
        @guard.run("metrics", nil) { send_period(true) } until stop.wait(@interval)
      rescue *Guard::INTERNAL
        nil
      end
    rescue ThreadError
      # the process is ending: its end sends the period
      nil
    end

    def resource
      name = Runtime.serverless? ? nil : @config.server_name
      { "service.name" => @config.service, "deployment.environment.name" => @config.env,
        "service.version" => @config.release, "host.name" => name }.reject { |_, value| value.nil? || value.empty? }
    end

    def realtime = Process.clock_gettime(Process::CLOCK_REALTIME, :nanosecond)
  end
end
