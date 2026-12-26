# frozen_string_literal: true

module Fita
  # The duration of each request that goes through `Fita::Rack`, as `http.server.request.duration` (OpenTelemetry), with
  # no need for traces. Throughput comes from the same metric (how many durations arrived).
  #
  # **The URL never becomes a label**, only the route (`/orders/:id`): the URL carries the id of each order, would create
  # one series per request and would take to Fita whatever the user typed in it. Without a route, the label is not sent.
  #
  # The measurement lives in `env`. Whoever gets there first, the outermost layer, measures; the inner ones only report
  # the route, and the request is measured once.
  module Requests
    KEY = "fita.request"
    METHODS = %w[GET HEAD POST PUT DELETE CONNECT OPTIONS TRACE PATCH].freeze

    # The measurement of one request. `finish` counts once.
    class Measure
      attr_accessor :route, :status

      def initialize(method, &record)
        @method = method
        @record = record
        @endings = []
        @started = Transport.monotonic
      end

      # What else ends with the request.
      def at_end(ending)
        @endings << ending
      end

      # Adds up the measurement. Calling it again does not add it twice.
      def finish
        record = @record
        @record = nil
        record&.call(Transport.monotonic - @started, Requests.labels(@method, @route, @status))
        @endings.shift.call until @endings.empty?
      end

      # Ends without a measurement.
      def discard
        @record = proc {}
        finish
      end

      def open? = !@record.nil?

      # `rack.response_finished`: the server has finished sending the response
      def call(*) = finish
    end

    # The response body, for when the server does not say it has finished (`rack.response_finished`): the measurement
    # ends on `close`, which the server always calls. The rest (`each`, `to_ary`, `to_path`, `call`) is the app's body,
    # and only exists if the app's has it. `to_ary` also closes, as the Rack specification requires.
    class Body
      def initialize(body, measure)
        @body = body
        @measure = measure
      end

      def close
        @body.close if @body.respond_to?(:close)
      ensure
        @measure.finish
      end

      def respond_to_missing?(name, include_private = false)
        name != :to_str && @body.respond_to?(name, include_private)
      end

      def method_missing(name, ...)
        return super if name == :to_str || !@body.respond_to?(name)
        return @body.public_send(name, ...) unless name == :to_ary

        begin
          @body.to_ary
        ensure
          close
        end
      end
    end

    module_function

    # The labels of the measurement: the route is the template; without it, no URL is sent.
    def labels(method, route, status)
      verb = method.to_s.upcase
      out = { "http.request.method" => METHODS.include?(verb) ? verb : "_OTHER" }
      out["http.route"] = route if route.is_a?(String) && !route.empty?
      out["http.response.status_code"] = status.to_s if status.is_a?(Integer)
      out
    end

    # Runs the block (the rest of the Rack stack) and measures until the response finishes going out. The block receives
    # the measurement, or `nil` when there is none.
    def around(client, env)
      measure = start(client, env)
      return yield(nil) if measure.nil?

      response = nil
      begin
        response = yield(measure)
      rescue StandardError, ScriptError
        # the server is the one answering, and it answers 500
        measure.status = 500
        raise
      ensure
        # the error, and leaving without a response (`throw`, the thread killed by the server)
        unless response
          note(env)
          measure.finish
        end
      end
      finish_with(measure, env, response)
    end

    # The new measurement of the request, or `nil` when an outer layer is already measuring.
    def start(client, env)
      return nil unless client.started?

      current = env[KEY]
      return nil if current.is_a?(Measure) && current.open?

      env[KEY] = client.measure(env)
    rescue *Guard::INTERNAL
      nil
    end

    # Arranges with the server how to know the response has finished going out, and returns the response.
    def finish_with(measure, env, response)
      status = response[0].to_i
      if status < 100
        # the server handed the connection to the app (a WebSocket): there is no response to measure
        measure.discard
        return response
      end

      measure.status = status
      note(env)
      finished = env["rack.response_finished"]
      if finished.is_a?(Array) && !finished.frozen?
        finished << measure
        response
      elsif response[2].is_a?(Array)
        # the body is already complete, and goes on as it came: that is where the server gets content-length from
        measure.finish
        response
      else
        [response[0], response[1], Body.new(response[2], measure)]
      end
    rescue *Guard::INTERNAL
      response
    end

    # Records the route the framework found. The error page of a Rails app (`config.exceptions_app`) goes through the
    # routes again, but with a copy of `env`: the request's route is still the one from before.
    def note(env)
      measure = env[KEY]
      measure.route ||= route(env) if measure.is_a?(Measure)
    rescue *Guard::INTERNAL
      nil
    end

    # The request's address without the query, as the server got it.
    def path(env) = "#{env["SCRIPT_NAME"]}#{env["PATH_INFO"]}"

    # The route's template: Rails tells it in `env` (as text in 7.1; inside the route in 8.1), and Sinatra, as
    # `GET /orders/:id`.
    def route(env)
      found = env["action_dispatch.route_uri_pattern"]
      rails = env["action_dispatch.route"]
      found ||= rails.path.spec.to_s if rails.respond_to?(:path)
      return found.to_s.delete_suffix("(.:format)") if found

      sinatra = env["sinatra.route"]
      sinatra.is_a?(String) ? sinatra.split(" ", 2).last : nil
    end
  end
end
