# frozen_string_literal: true

require "rbconfig"

module Fita
  # The Fita SDK in Ruby (https://fita.sh/docs/sdk): logs, errors, metrics, analytics, flags and the user of the
  # request, on contract 1.
  #
  # The rules that hold for everything here:
  #
  # - **it never takes the app down.** Every public call swallows its own error, and an internal error becomes a
  #   warning on `$stderr`, at most once per minute for each topic. With Fita down, the app carries on as usual,
  #   and flags answer the `fallback` or the last rules kept;
  # - **nothing leaves without going through redaction** (`Redact`), which runs after `before_send`: not even the
  #   app's code can send a password by accident;
  # - **the key only travels over HTTPS**, and in the header, never in the URL.
  #
  # What arrives in the calls belongs to the app, and can be any object, even one that raises on `is_a?` or on
  # `nil?`: that is why the question here is `Hash === value`, which calls nothing on the object.
  #
  # The client puts together the parts, which are created in `init`: `Guard` (nothing takes the app down), `Lanes`
  # (the way to the queue), `FlagRules`, `Meter` (metrics) and `Scopes` (the current user). Whatever was hooked
  # into the app's process leaves in `@cleanups` how to unhook it.
  class Client
    # how long the end of the process waits for the data to be sent
    EXIT_WAIT = 2.0

    # The queues (`Fita::Lanes`), for the tests.
    attr_reader :lanes

    # The app's `Fita` uses a single one, `Fita.client`; `stderr` and `metrics_interval` are for the tests, which
    # create their own.
    def initialize(stderr: nil, metrics_interval: Metrics::INTERVAL)
      @guard = Guard.new(stderr)
      @metrics_interval = metrics_interval
      @scopes = Scopes.new
      @config = nil
      @closed = false
      @lanes = nil
      @flags = nil
      @meter = nil
      @semantic_hooked = false
      @cleanups = []
      ForkHook.watch(self)
    end

    # Short: the rest is queues and rules, which would fill the log of whoever writes the object by mistake.
    def inspect
      "#<Fita::Client #{started? ? "on" : "off"}>"
    end

    # ----- the public calls -----

    # Turns the SDK on. The environment variables (`FITA_KEY`, `FITA_HOST`, `FITA_SERVICE`, `FITA_ENV`,
    # `FITA_RELEASE`, `FITA_LOG_LEVEL`, `FITA_METRICS`, `FITA_ENABLED`) win over the code.
    def init(**options)
      @guard.run("init", nil) { setup(options) }
    end

    # A `debug` log, with fields (the hash, or keyword arguments).
    def debug(message, fields = nil, **extra)
      @guard.run("debug", nil) { log("debug", message, merge(fields, extra)) }
    end

    # An `info` log, with fields (the hash, or keyword arguments).
    def info(message, fields = nil, **extra)
      @guard.run("info", nil) { log("info", message, merge(fields, extra)) }
    end

    # A `warn` log, with fields (the hash, or keyword arguments).
    def warn(message, fields = nil, **extra)
      @guard.run("warn", nil) { log("warn", message, merge(fields, extra)) }
    end

    # An `error` log, with fields (the hash, or keyword arguments).
    def error(message, fields = nil, **extra)
      @guard.run("error", nil) { log("error", message, merge(fields, extra)) }
    end

    # Sends an error. Without one, sends the error being handled (inside a `rescue`). Returns the event id (the
    # same one Fita shows), or `nil`.
    def capture_error(error = nil, fields = nil, **extra)
      error = $! if NilClass === error
      return nil if NilClass === error

      @guard.run("capture_error", nil) { capture(error, merge(fields, extra), true, "generic") }
    end

    # Says who the user is. Inside `with_user` for the same user, the email and the company also apply to flags.
    def identify(id, traits = nil, email: nil, name: nil, company: nil)
      @guard.run("identify", nil) do
        given = Hash === traits ? traits.transform_keys(&:to_s) : {}
        given["email"] = email unless NilClass === email
        given["name"] = name unless NilClass === name
        given["company"] = company unless NilClass === company
        identify_person(Scopes.id_text(id), given)
      end
    end

    # A custom event. The `revenue` property, in Brazilian reais, becomes revenue.
    def track(event, properties = nil, **extra)
      @guard.run("track", nil) { track_event(event, merge(properties, extra)) }
    end

    # A number from the app: the size of the queue, the orders placed, how long a charge took. It is added up in
    # the process and goes out every minute, one point per combination of labels (the hash, or keyword
    # arguments): calling it on every request is cheap, but something that changes every time (the order id)
    # cannot be a label.
    #
    # `type`: `:gauge` (the default), the last value of the minute; `:counter`, the sum of the calls;
    # `:histogram`, how the values spread out, for the p95. `unit`, as in OpenTelemetry: `"s"`, `"ms"`, `"By"`
    # (bytes), `"1"` (from 0 to 1).
    def metric(name, value, labels = nil, type: nil, unit: nil, **extra)
      meter = @meter
      return nil if meter.nil? || @closed

      @guard.run("metric", nil) do
        meter.record(name, value, extra.empty? ? labels : merge(labels, extra), type, unit)
        nil
      end
    end

    # On/off. Answers right away, with the rules in memory; without them, the `fallback`.
    def flag(name, fallback)
      @guard.run("flag", fallback) do
        decision = decide(name.to_s)
        decision ? decision["variant"] == "on" : fallback
      end
    end

    # The variant (`variants`) or the configuration value (`config`). Without the rules, the `fallback`.
    def variant(name, fallback)
      @guard.run("variant", fallback) do
        decision = decide(name.to_s)
        if decision.nil? then fallback
        elsif decision["kind"] == "config" then decision["value"]
        else decision["variant"]
        end
      end
    end

    # `with_user(id) { ... }`: the flags, logs, errors and events inside the block carry the user `id`. Returns
    # what the block returns; an error in the block belongs to the app, and goes on to it.
    def with_user(id, &)
      return nil unless block_given?

      @scopes.with_user(id, &)
    end

    # Waits up to `timeout` seconds for the flag rules. Never raises: `true` if they arrived.
    def ready(timeout = 1.0)
      flags = @flags
      return false if flags.nil?
      return true if flags.loaded?

      c = @config
      return false if c.nil? || c.dry_run

      flags.wait([0.0, Float(timeout)].max)
    rescue *Guard::INTERNAL
      false
    end

    # Sends what is in the queue and waits up to `timeout` seconds. `true` if everything was sent.
    def flush(timeout = 2.0)
      @guard.run("flush", false) { flush_all(seconds(timeout)) }
    end

    # `flush` and turn off: after it, the calls do nothing, and flags decide with the last rules.
    def close(timeout = 2.0)
      return true if @closed

      done = @guard.run("flush", false) { flush_all(seconds(timeout), last: true) }
      @closed = true
      [@lanes, @flags, @meter].compact.each(&:close)
      @cleanups.reverse_each do |cleanup|
        cleanup.call
      rescue *Guard::INTERNAL
        nil
      end
      @cleanups = []
      @config = nil
      done
    rescue *Guard::INTERNAL
      false
    end

    # ----- for the SDK's own integrations (Rack, Railtie, Jobs, People, Logger, semantic_logger) -----

    # Is the SDK on (init worked, and close has not come yet)?
    def started?
      !@config.nil? && !@closed
    end

    # The error an integration caught: the one from `Fita::Rack` (which escaped the request) and the one Rails
    # reports (`Rails.error`). The same error goes only once, wherever it comes from.
    def capture_unhandled(error, mechanism:, handled: false, fields: nil)
      return nil unless Exception === error

      @guard.run("capture_unhandled", nil) do
        job = Jobs.current
        # a job's error that Rails saw first (the executor around the job) belongs to the job
        mechanism = job.mechanism if job && handled != true && mechanism.to_s == "rails"
        capture(error, fields, handled == true, mechanism.to_s)
      end
    end

    # Does the duration of requests go to Fita?
    def measuring_requests?
      !@closed && !@meter.nil? && @meter.requests?
    end

    # The measurement of a request that has just started (`Requests::Measure`).
    def measure(method)
      @meter.measure(method)
    end

    # Runs the request with the automatic user: the user the app loads (Warden, Rails 8's `Current`) becomes the
    # request's user. With the SDK off, or with `capture_user: false`, it just runs.
    def around_person(env, &)
      c = @config
      return yield if c.nil? || !c.capture_user || @closed

      @scopes.with_request(env, &)
    end

    # Warden told who the user is (or that they logged out, with `nil`) in the request `env`.
    def person_seen(env, id)
      @guard.run("person", nil) { @scopes.person_seen(env, id) }
    end

    # Puts the request's user on its span, if the app has loaded it.
    def touch_person
      @guard.run("person", nil) { @scopes.now }
    end

    # The current user, flags and trace, for whoever writes later, on another thread (semantic_logger). `nil`
    # with the SDK off.
    def snapshot
      return nil unless started?

      @guard.run("snapshot", nil) { contextual }
    end

    # A line the app wrote through another library (`source`: `Logger`, semantic_logger), at one of Fita's levels.
    # The block translates it into `[message, fields]`, and only runs if the level passes. `context` is the
    # `snapshot` of the thread that wrote it; without it, the current one applies.
    def log_line(source, level, origin: nil, context: nil, at: nil)
      @guard.run(source, nil) do
        next unless logs?(level)

        message, fields = yield
        log(level, message, fields, origin: origin, context: context, at: at)
      end
    end

    # Hooks the app's `Logger`, unless init said `logger: false` or it is already hooked. The Railtie calls it
    # again after the initializers, when `Rails.logger` already exists.
    def attach_logger
      return false unless started? && @config.logger

      LoggerHook.attach(self)
      true
    rescue *Guard::INTERNAL
      false
    end

    # Hooks the libraries the app has already loaded: jobs, semantic_logger and Warden. The Railtie calls it again
    # after the app's initializers.
    def hook_libraries
      return false unless started?

      Jobs.install(self) if equal?(Fita.client)
      People.install if @config.capture_user
      hook_semantic_logger if @config.logger && defined?(::SemanticLogger::Subscriber)
      true
    rescue *Guard::INTERNAL
      false
    end

    private

    # ----- turning on and off -----

    def setup(options)
      if @config || @closed
        @guard.notify("init:twice", "Fita.init was called again; the first configuration stays.")
        return
      end
      c = Options.new(options, @guard).config
      return if c.nil?

      endpoint = Endpoint.new(c, @guard)
      @lanes = Lanes.new(c, @guard, endpoint)
      @flags = FlagRules.new(c, @guard, endpoint)
      @config = c
      hook_tracing(c)
      if c.logger
        LoggerHook.attach(self)
        @cleanups << -> { LoggerHook.detach(self) }
      end
      hook_exit(c)
      ForkHook.install
      hook_libraries
      @meter = Meter.new(c, @lanes, @guard, @metrics_interval) unless c.metrics == "off"
      @flags.start unless c.dry_run
    end

    def hook_tracing(config)
      sink = Sink.new(config, @lanes, @guard)
      Bridge.sink = sink
      @cleanups << -> { Bridge.sink = nil if Bridge.sink.equal?(sink) }
    end

    def hook_semantic_logger
      require_relative "semantic_logger"
      unless @semantic_hooked
        @semantic_hooked = true
        @cleanups << -> { Fita::SemanticLogger.uninstall(self) }
      end
      Fita::SemanticLogger.install(self)
    end

    # The unhandled error and the end of the process, through `at_exit`. Inside it, `$!` is the error taking the
    # process down: it goes to Fita, and Ruby carries on as it would without the SDK (writes the error and exits
    # with 1). `SystemExit` (the app's `exit`) and signals (`Interrupt`, `SIGTERM`) are not errors: they only wait
    # for the send. A `SIGTERM` without an app handler gets here too, because Ruby turns it into a
    # `SignalException` and runs `at_exit` before ending by the signal, so the SDK does not need a handler of its
    # own.
    def hook_exit(config)
      return unless config.capture_uncaught || config.flush_on_exit

      client = self
      Kernel.at_exit do
        client.__send__(:at_process_exit, $!)
      rescue Exception # rubocop:disable Lint/RescueException -- nothing in the SDK changes how the process ends
        nil
      end
    end

    def at_process_exit(error)
      c = @config
      return if c.nil? || @closed

      crashed = c.capture_uncaught && Errors.crash?(error)
      @guard.run("uncaught", nil) { capture(error, nil, false, "at_exit") } if crashed
      @guard.run("exit", nil) { flush_all(EXIT_WAIT, last: true) } if c.flush_on_exit || crashed
    end

    # In the child of a `fork` (`ForkHook` calls it), each part brings its lock and its thread up to date.
    def after_fork
      @guard.after_fork
      [@lanes, @flags, @meter].compact.each(&:after_fork)
    rescue *Guard::INTERNAL
      nil
    end

    def seconds(timeout) = Numeric === timeout ? timeout.to_f : 2.0

    # Sends what is in the queues. `last`: the process (or the SDK) is ending.
    def flush_all(timeout, last: false)
      deadline = Transport.monotonic + [0.0, timeout].max
      begin
        last ? @meter&.send_last : @meter&.send_period(false)
      rescue *Guard::INTERNAL => e
        @guard.defect("metrics", e)
      end
      # the spans that were waiting for `Fita.init` enter the queue first
      Bridge.traced(&:flush)
      @lanes.nil? || @lanes.flush(deadline)
    end

    # ----- logs -----

    def merge(fields, extra)
      out = Hash === fields ? fields.dup : {}
      out.merge!(extra) unless extra.empty?
      out
    end

    def logs?(level)
      !@config.nil? && Options::LEVELS[level] >= @config.min_level
    end

    def log(level, message, fields, origin: nil, context: nil, at: nil)
      c = @config
      return unless logs?(level)

      data = fields.to_h { |key, value| [String === key ? key : Redact.text_of(key), value] }
      data["service"] = c.service
      data["env"] = c.env
      data["release"] = c.release if c.release
      data.merge!(context || contextual)
      data["dt"] = Redact.time_text(at || Time.now)
      data["level"] = level
      data["message"] = Redact.message_text(message, c.policy)
      data["logger"] = origin if origin
      @lanes.submit("logs", "log", data, Options::LEVELS[level]) { |clean| Errors.dumps(clean) }
    end

    # The current user, their flags and the trace.
    def contextual
      data = {}
      if (scope = @scopes.now)
        data["user_id"] = scope.id
        data.merge!(flag_fields(scope))
      end
      span = Bridge.traced(&:current)
      data["trace_id"], data["span_id"] = span if span
      data
    end

    def flag_fields(scope) = scope.flags.transform_keys { |name| "flag.#{name}" }

    # ----- errors -----

    # Sends the error and returns the event id. The same error does not go twice: the app that sends and raises
    # again, Rails that reports and lets it escape, `Fita::Rack` that sees the same error going up.
    def capture(error, fields, handled, mechanism)
      return nil if @config.nil? || Errors.reported?(error)

      Errors.mark_reported(error)
      id = Errors.event_id
      values = Errors.exception_values(error, @config.policy)
      values.last["mechanism"] = { "type" => mechanism, "handled" => handled } unless values.empty?
      event = error_event(id, values, Hash === fields ? fields : {})
      Bridge.traced { |t| t.on_error(error) }
      @lanes.submit("errors", "error", event, 3) do |clean|
        Errors.envelope(clean.merge("event_id" => id), Endpoint::SDK)
      end
      id
    end

    # The Sentry event, with the current user, flags, job and trace.
    def error_event(id, values, fields)
      c = @config
      scope = @scopes.now
      event = {
        "event_id" => id,
        "timestamp" => Time.now.to_f,
        "platform" => "ruby",
        "level" => "error",
        "environment" => c.env,
        "server_name" => c.server_name,
        "exception" => { "values" => values },
        "tags" => { "service" => c.service }.merge(scope ? flag_fields(scope) : {}),
        "extra" => fields,
        "contexts" => {
          "runtime" => { "name" => RUBY_ENGINE, "version" => RUBY_VERSION },
          "os" => { "name" => RbConfig::CONFIG["host_os"] }
        },
        "sdk" => Endpoint::SDK
      }
      event["release"] = c.release if c.release
      event["user"] = scope.user.slice("id", "email") if scope
      if (job = Jobs.current)&.name
        event["transaction"] = event["tags"]["job"] = job.name
        event["extra"] = Jobs.describe(job).merge(fields)
      end
      span = Bridge.traced(&:current)
      event["contexts"]["trace"] = { "trace_id" => span[0], "span_id" => span[1] } if span
      event
    end

    # ----- Analytics -----

    def send_event(data, priority = 2)
      c = @config
      return if c.nil?

      data = data.merge("env" => c.env, "dt" => Redact.time_text(Time.now))
      @lanes.submit("events", "event", data, priority) { |clean| Errors.dumps(clean) }
    end

    # The user in server-side analytics: the device is the user, and the visit is the server.
    def person(id)
      { "person_id" => id[0, 128], "visitor_id" => id[0, 64], "session_id" => "server" }
    end

    def identify_person(id, traits)
      return if id.empty?

      scope = @scopes.now
      traits.each { |name, value| scope.user[name] = value if String === value && !value.empty? } if scope && scope.id == id
      send_event({ "type" => "identify", "traits" => traits.slice("email", "company").compact }.merge(person(id)))
    end

    def track_event(event, properties)
      event = event.to_s if Symbol === event
      return unless String === event && !event.empty?

      scope = @scopes.now
      who = scope ? person(scope.id) : { "visitor_id" => "server", "session_id" => "server" }
      send_event({ "type" => "event", "name" => event[0, 200], "properties" => properties }.merge(who))
    end

    # ----- flags -----

    # The decision of the flag `name` for the current user, or `nil` without its rule. The variant stays with the
    # user, for their logs and errors, and goes on the span and in the exposure.
    def decide(name)
      flag = @flags && @flags[name]
      return nil if flag.nil?

      scope = @scopes.now
      decision = @flags.decide(flag, scope ? scope.flag_context : {})
      variant = decision["variant"]
      scope.flags[name] = variant if scope
      Bridge.traced { |t| t.on_flag(name, variant) }
      expose(name, variant, scope.id) if scope
      decision.merge("kind" => flag["kind"])
    end

    def expose(name, variant, id)
      return unless @flags.expose?(name, id)

      send_event({ "type" => "exposure", "flag" => name, "variant" => variant }.merge(person(id)), 1)
    end
  end
end
