# frozen_string_literal: true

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
  # (the way to the queue), `FlagRules`, `Meter` (metrics), `ErrorEvents`, `Analytics`, `Heartbeats`, `Burst` (the cap on logs)
  # and `Scopes` (the current user and context). Whatever was hooked into the app's process leaves in `@cleanups` how to
  # unhook it.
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
      @errors = nil
      @analytics = nil
      @heartbeats = nil
      @burst = nil
      # `init` ran, even if it left the SDK off: from there on, silence is what the app chose or was warned about
      @asked = false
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

    # A `debug` log, with fields (the hash, or keyword arguments). An error in place of the fields goes in the field
    # `error`, with what caused it.
    def debug(message, fields = nil, **extra)
      @guard.run("debug", nil) { log("debug", message, merge(fields, extra), call: "Fita.debug") }
    end

    # An `info` log, with fields (the hash, or keyword arguments).
    def info(message, fields = nil, **extra)
      @guard.run("info", nil) { log("info", message, merge(fields, extra), call: "Fita.info") }
    end

    # A `warn` log, with fields (the hash, or keyword arguments).
    def warn(message, fields = nil, **extra)
      @guard.run("warn", nil) { log("warn", message, merge(fields, extra), call: "Fita.warn") }
    end

    # An `error` log, with fields (the hash, or keyword arguments).
    def error(message, fields = nil, **extra)
      @guard.run("error", nil) { log("error", message, merge(fields, extra), call: "Fita.error") }
    end

    # Sends an error. Without one, sends the error being handled (inside a `rescue`). Returns the event id (the
    # same one Fita shows), or `nil`.
    def capture_error(error = nil, fields = nil, **extra)
      error = $! if NilClass === error
      @guard.run("capture_error", nil) do
        early("Fita.capture_error")
        capture(error, merge(fields, extra), handled: true, mechanism: "generic")
      end
    end

    # Says who the user is: `email`, `company` and `properties` (what the flag rules read). Inside `with_user` for the
    # same user, they also apply to the flags from there on. Fita keeps the email, the company and the properties named in
    # `keep_properties`.
    def identify(id, traits = nil, **extra)
      @guard.run("identify", nil) do
        early("Fita.identify")
        @analytics.identify(Person.id_text(id), Person.read(merge(traits, extra))) if started?
      end
    end

    # A custom event. The `revenue` property, in Brazilian reais, becomes revenue.
    def track(event, properties = nil, **extra)
      @guard.run("track", nil) do
        early("Fita.track")
        @analytics.track(event, merge(properties, extra)) if started?
      end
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
      @guard.run("metric", nil) do
        early("Fita.metric")
        meter = @meter
        next if meter.nil? || @closed

        meter.record(name, value, extra.empty? ? labels : merge(labels, extra), type, unit)
        nil
      end
    end

    # On/off. Answers right away, with the rules in memory; without them, the `fallback`.
    def flag(name, fallback)
      @guard.run("flag", fallback) do
        early("Fita.flag")
        decision = decide(name.to_s)
        decision ? decision["variant"] == "on" : fallback
      end
    end

    # The variant (`variants`) or the configuration value (`config`). Without the rules, the `fallback`.
    def variant(name, fallback)
      @guard.run("variant", fallback) do
        early("Fita.variant")
        decision = decide(name.to_s)
        if decision.nil? then fallback
        elsif decision["kind"] == "config" then decision["value"]
        else decision["variant"]
        end
      end
    end

    # Every flag decided for the current user, `{ "name" => { "variant" => …, "value" => … } }`, without counting
    # exposure.
    def get_all_flags # rubocop:disable Naming/AccessorMethodName -- the name is the same in every SDK
      @guard.run("get_all_flags", {}) { decide_all(false) }
    end

    # Only the flags Fita marks for the browser, to hand to the page's SDK (`bootstrap`), with `Fita.to_html_json`.
    def get_browser_flags # rubocop:disable Naming/AccessorMethodName -- the name is the same in every SDK
      @guard.run("get_browser_flags", {}) { decide_all(true) }
    end

    # `with_user(id, email: …) { ... }`: the flags, logs, errors and events inside the block carry the user `id`; the
    # traits (`email`, `company`, `properties`, `device`) decide the flags. Returns what the block returns; an error in the
    # block belongs to the app, and goes on to it. Without an id (nobody signed in), the block just runs.
    def with_user(id, traits = nil, **extra, &)
      return nil unless block_given?

      @scopes.with_user(id, merge(traits, extra), &)
    end

    # `with_fields(order: 7) { ... }`: the logs and the errors inside the block carry the fields. Returns what the block
    # returns.
    def with_fields(fields = nil, **extra, &)
      return nil unless block_given?

      @scopes.with_fields(merge(fields, extra), &)
    end

    # `span("load the cart") { ... }`: the block as a span of the trace, with `fita-sh-tracing`; without it, the block just
    # runs. Returns what the block returns. `attributes` are texts, numbers and booleans.
    def span(name, attributes = nil, **extra, &)
      return nil unless block_given?

      name = Redact.text_of(name)
      name.empty? ? yield : Bridge.around(:span, name[0, 200], merge(attributes, extra), &)
    end

    # Says a job ran (`:ok`) or failed (`:error`), for the heartbeat with this slug in Monitors. `duration` in seconds.
    def heartbeat(slug, status = :ok, duration: nil)
      @guard.run("heartbeat", nil) do
        early("Fita.heartbeat")
        @heartbeats.send_status(slug, status, duration) if started?
        nil
      end
    end

    # `with_heartbeat("backup") { ... }`: runs the block and says how it went, with the duration. Returns what the block
    # returns, or raises its error.
    def with_heartbeat(slug)
      return nil unless block_given?

      started = Transport.monotonic
      say = ->(error) { heartbeat(slug, failure?(error) ? :error : :ok, duration: Transport.monotonic - started) }
      error = nil
      begin
        result = yield
      rescue Exception => e # rubocop:disable Lint/RescueException -- only looks: the error goes on to the app
        error = e
        raise
      ensure
        # a `return` or a `throw` out of the block also ends it, and is not a failure
        Following.work?(result) ? Following.follow(result, &say) : say.call(error)
      end
      result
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

      done = @guard.run("close", false) { flush_all(seconds(timeout), last: true) }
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
        capture(error, Hash === fields ? fields : {}, handled: handled == true, mechanism: mechanism.to_s, framework: true)
      end
    end

    # The measurement of a request that has just started (`Requests::Measure`), which counts nothing with the metrics off
    # and in the routine (`Routine`).
    def measure(env)
      method = env["REQUEST_METHOD"]
      return Requests::Measure.new(method) { nil } if @meter.nil? || @config.routine.ignored?(method, Requests.path(env))

      @meter.measure(method)
    end

    # Runs the request in a context of its own: its steps, its device and its automatic user (the one the app loads:
    # Warden, Rails 8's `Current`), unless init said `capture_user: false`. The context ends with `measure`, when the
    # response has finished going out.
    def around_request(env, measure, &)
      c = @config
      return yield if c.nil? || @closed || @scopes.context&.request&.env.equal?(env)

      @scopes.with_context(env: env, automatic: c.capture_user, ending: measure&.method(:at_end), &)
    end

    # Runs a job, or a function's invocation, in a context of its own.
    def around_context(job: false, &)
      return yield unless started?

      job ? @scopes.with_job(&) : @scopes.with_context(&)
    end

    # The task, to run on another thread with the user and the context of this one.
    def carrying(task)
      return task unless started?

      entries = @scopes.entries
      scopes = @scopes
      ->(*args) { scopes.with_entries(entries) { task.call(*args) } }
    end

    # An outgoing request the app is making: what to call with the response's status, or `nil` when it is not a step.
    def outgoing_step(method, url)
      c = @config
      trail = @scopes.context&.trail
      return nil if c.nil? || trail.nil? || Address.parse(url)&.origin == @origin

      clean = Address.clean(url, full_paths: c.full_paths)
      clean.empty? ? nil : ->(status) { trail.http(method, clean, status) }
    end

    # Warden told who the user is (or that they logged out, with `nil`) in the request `env`.
    def person_seen(env, id)
      @guard.run("person", nil) { @scopes.person_seen(env, id) }
    end

    # Puts the request's user on its span, if the app has loaded it.
    def touch_person
      @guard.run("person", nil) { @scopes.now }
    end

    # What was around a line, for whoever writes it later, on another thread (semantic_logger).
    Moment = Struct.new(:own, :fields)

    # The `Moment` of a line of the level `level` the app is writing now, which also becomes a step of the request. `nil`
    # when the line does not go to Fita.
    def snapshot(level, message, origin)
      return nil unless started?

      @guard.run("snapshot", nil) do
        next unless logs?(level)

        step(level, message, origin)
        Moment.new(contextual, @scopes.context&.fields || {})
      end
    end

    # A line the app wrote through another library (`source`: `Logger`, semantic_logger), at one of Fita's levels.
    # The block translates it into `[message, fields]`, and only runs if the level passes. `moment` is the
    # `snapshot` of the thread that wrote it; without it, the current one applies.
    def log_line(source, level, origin: nil, moment: nil, at: nil)
      @guard.run(source, nil) do
        next unless logs?(level)

        message, fields = yield
        log(level, message, fields, origin: origin, moment: moment, at: at)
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
      Pools.attach(self)
      People.install if @config.capture_user
      hook_semantic_logger if @config.logger && defined?(::SemanticLogger::Subscriber)
      true
    rescue *Guard::INTERNAL
      false
    end

    private

    # ----- turning on and off -----

    def setup(options)
      @asked = true
      if @config || @closed
        @guard.notify("init:twice", "Fita.init was called again; the first configuration stays.")
        return
      end
      c = Options.new(options, @guard).config
      return if c.nil?

      endpoint = Endpoint.new(c, @guard)
      @lanes = Lanes.new(c, @guard, endpoint)
      @flags = FlagRules.new(c, @guard, endpoint)
      @errors = ErrorEvents.new(c, @scopes, @lanes)
      @analytics = Analytics.new(c, @scopes, @lanes, @guard)
      @heartbeats = Heartbeats.new(c, @lanes, @guard)
      @burst = Burst.new(c.burst)
      @origin = Address.parse(c.host)&.origin
      @config = c
      hook_tracing(c)
      hook_steps if c.breadcrumbs
      @cleanups << -> { Pools.detach(self) }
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

    # Warns once that a call came before `init`, and what it gave Fita is lost.
    def early(what)
      return if @asked || @closed

      @asked = true
      return if ENV.fetch("FITA_ENABLED", "").strip.casecmp?("false")

      @guard.notify("early", "#{what} was used before Fita.init: until it runs, nothing is sent and flags answer the " \
                             "fallback. Call Fita.init first, when the app starts.")
    end

    def hook_steps
      OutgoingSteps.attach(self)
      @cleanups << -> { OutgoingSteps.detach(self) }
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
      @guard.run("uncaught", nil) { capture(error, {}, handled: false, mechanism: "at_exit") } if crashed
      @guard.run("exit", nil) { flush_all(EXIT_WAIT, last: true) } if c.flush_on_exit || crashed
    end

    # In the child of a `fork` (`ForkHook` calls it), each part brings its lock and its thread up to date.
    def after_fork
      @guard.after_fork
      [@lanes, @flags, @meter, @burst].compact.each(&:after_fork)
    rescue *Guard::INTERNAL
      nil
    end

    def seconds(timeout) = Numeric === timeout ? timeout.to_f : 2.0

    # Sends what is in the queues. `last`: the process (or the SDK) is ending.
    def flush_all(timeout, last: false)
      deadline = Transport.monotonic + [0.0, timeout].max
      say_dropped(@burst.drain) if started?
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

    # The fields from the hash and from the keywords. An error in place of the hash would be lost: it has no fields.
    def merge(fields, extra)
      return { "error" => Errors.field(fields) }.merge!(extra) if Exception === fields

      out = Hash === fields ? fields.dup : {}
      out.merge!(extra) unless extra.empty?
      out
    end

    def logs?(level)
      !@config.nil? && Options::LEVELS[level] >= @config.min_level
    end

    def log(level, message, fields, origin: nil, moment: nil, at: nil, call: nil)
      early(call) if call
      c = @config
      return if @closed || !logs?(level)

      message = Redact.message_text(message, c.policy)
      # semantic_logger's line has already become a step, on the thread that wrote it
      step(level, message, origin) unless moment
      keep, dropped = @burst.admit(Transport.monotonic, Options::LEVELS[level] >= Options::LEVELS["warn"])
      say_dropped(dropped)
      return unless keep

      data = moment ? moment.fields.dup : (@scopes.context&.fields || {}).dup
      fields.each { |key, value| data[String === key ? key : Redact.text_of(key)] = value }
      data.merge!(service_fields, moment ? moment.own : contextual)
      data["dt"] = Redact.time_text(at || Time.now)
      data["level"] = level
      data["message"] = message
      data["logger"] = origin if origin
      submit_log(data)
    end

    def submit_log(data)
      @lanes.submit("logs", "log", data, Options::LEVELS[data["level"]]) { |clean| Errors.dumps(clean) }
    end

    # The step of a log: its level and message, without its fields.
    def step(level, message, origin)
      @scopes.context&.trail&.log(level, message, origin, @config.policy) if @config.breadcrumbs
    end

    # The SDK's own log with what the burst cap dropped, which does not count against it.
    def say_dropped(count)
      return if count.zero?

      text = Burst.message(count)
      @guard.notify("burst", "#{text} (burst option). The ones over it do not reach Fita.")
      submit_log(service_fields.merge("dt" => Redact.time_text(Time.now), "level" => "warn", "message" => text,
                                      "fita.dropped" => count))
    end

    def service_fields
      c = @config
      { "service" => c.service, "env" => c.env, "release" => c.release }.compact
    end

    # The current user, their flags and the trace.
    def contextual
      data = {}
      if (scope = @scopes.now)
        data["user_id"] = scope.id
        data.merge!(scope.fields)
      end
      span = Bridge.traced(&:current)
      data["trace_id"], data["span_id"] = span if span
      data
    end

    # ----- errors -----

    def capture(error, fields, **how)
      @errors.capture(error, fields, **how) if started?
    end

    # Is it an error that means the job failed? The app's `exit` (with success) ends it well.
    def failure?(error)
      Exception === error && !(SystemExit === error && error.success?)
    end

    # ----- flags -----

    # The decision of the flag `name` for the current user, or `nil` without its rule. The variant stays with the
    # user, for their logs and errors, and goes on the span and in the exposure.
    def decide(name)
      flag = @flags && @flags[name]
      return nil if flag.nil?

      scope = @scopes.now
      decision, final = @flags.decide(flag, flag_context(scope))
      variant = decision["variant"]
      scope.flags[name] = variant if scope
      Bridge.traced { |t| t.on_flag(name, variant) }
      # an answer that is about to change does not count: the experiment would keep the user in the wrong variant
      @analytics.expose(name, variant, scope.id) if scope && final && started? && @flags.expose?(name, scope.id, variant)
      decision.merge("kind" => flag["kind"])
    end

    def decide_all(browser)
      @flags ? @flags.decide_all(flag_context(@scopes.now), browser) : {}
    end

    def flag_context(scope)
      device = @scopes.context&.device
      scope ? scope.flag_context(device) : Person.context_of(nil, device)
    end
  end
end
