# frozen_string_literal: true

require "socket"

module Fita
  # The configuration already read and validated, which the parts of the SDK use.
  Config = Struct.new(:key, :host, :service, :env, :release, :min_level, :dry_run, :before_send, :policy,
                      :flags_interval, :server_name, :sample_rate, :capture_user, :capture_uncaught, :flush_on_exit,
                      :logger, :batch, :buffer_bytes, :metrics, :burst, :ignore_errors, :breadcrumbs, :full_paths,
                      :keep_properties, :routine, :propagation_targets, keyword_init: true)

  # The options of `Fita.init` and the environment variables, which win over them, become the `Config`. What came
  # wrong becomes a warning and the default; only without a key or a safe address does the SDK stay off.
  class Options
    LEVELS = { "debug" => 0, "info" => 1, "warn" => 2, "error" => 3 }.freeze
    LEVEL_NAMES = { "warning" => "warn", "fatal" => "error" }.freeze
    REGIONS = %w[br us de].freeze
    # where each hosting provider and each CI tells which commit is live
    RELEASE_VARS = %w[
      RENDER_GIT_COMMIT RAILWAY_GIT_COMMIT_SHA HEROKU_SLUG_COMMIT SOURCE_VERSION VERCEL_GIT_COMMIT_SHA
      GITHUB_SHA CI_COMMIT_SHA K_REVISION
    ].freeze
    KNOWN = %i[
      key service env release region host log_level logger capture_uncaught capture_user flush_on_exit redact
      before_send enabled metrics buffer_bytes flags_interval batch sample_rate burst ignore_errors breadcrumbs
      keep_properties ignore_paths trace_routine ignore_static_assets trace_propagation_targets
    ].freeze

    # The batch that goes out at once: whichever comes first.
    Batch = Struct.new(:interval, :max_items, :max_bytes)
    # The maximum number of items and bytes cannot exceed the default, and the interval stays between 0.1 s and 60 s.
    DEFAULT_BATCH = Batch.new(1.0, 500, 1024 * 1024).freeze
    BUFFER_BYTES = 10 * 1024 * 1024
    FLAGS_INTERVAL = 30.0
    # from 1 s to 1 h
    FLAGS_INTERVALS = (1.0..3600.0)
    YES = %w[true 1 on yes].freeze
    NO = %w[false 0 off no].freeze

    # What an environment variable that turns something on or off says, or `nil` when the code decides.
    def self.switch(value)
      name = value.to_s.strip.downcase
      return true if YES.include?(name)

      false if NO.include?(name)
    end

    # `given` is the hash from `Fita.init`; warnings go out through `guard`.
    def initialize(given, guard)
      @given = given.transform_keys(&:to_sym)
      @guard = guard
    end

    # The `Config`, or `nil` when the SDK does not turn on (turned off by the app, no key, no safe address).
    def config
      warn_unknown
      return nil if @given[:enabled] == false || env("FITA_ENABLED")&.downcase == "false"

      key = read_key
      return nil if key.nil?

      check_region(env("FITA_REGION") || @given[:region], key)
      host = read_host(key)
      return nil if host.nil?

      environment = env("FITA_ENV") || @given[:env]&.to_s || "production"
      Config.new(
        key: key, host: host, service: service, env: environment, release: release(environment),
        server_name: server_name, dry_run: environment == "development",
        min_level: LEVELS.fetch(log_level(environment)), logger: @given[:logger] != false,
        policy: policy, before_send: before_send,
        capture_user: @given[:capture_user] != false, capture_uncaught: @given[:capture_uncaught] != false,
        flush_on_exit: @given[:flush_on_exit] != false,
        flags_interval: flags_interval, buffer_bytes: buffer_bytes, batch: batch,
        sample_rate: sample_rate, metrics: metrics(key), burst: Burst.limits(@given[:burst], &warning(:burst)),
        ignore_errors: Ignore.read(@given[:ignore_errors], &warning(:ignore_errors)),
        breadcrumbs: @given[:breadcrumbs] != false, full_paths: full_paths?, keep_properties: keep_properties,
        routine: routine, propagation_targets: propagation_targets
      )
    end

    private

    # The environment variable without leading and trailing spaces, or `nil` if empty.
    def env(name)
      value = Redact.utf8(ENV.fetch(name, "")).strip
      value.empty? ? nil : value
    end

    def warn_unknown
      unknown = @given.keys - KNOWN
      return if unknown.empty?

      @guard.notify("init:unknown", "unknown option in Fita.init, ignored: #{listed(unknown)}")
    end

    def listed(keys) = keys.map(&:to_s).sort.join(", ")

    # The warning about the option `name`, as a block.
    def warning(name)
      ->(message) { @guard.notify("init:#{name}", message) }
    end

    def before_send
      given = @given[:before_send]
      return given if given.nil? || given.respond_to?(:call)

      warning(:before_send).call("before_send must answer to call (a lambda, a method): it is not used.")
      nil
    end

    def buffer_bytes
      value = @given[:buffer_bytes]
      return BUFFER_BYTES if value.nil?
      return value if value.is_a?(Integer) && value.positive?

      warning(:buffer_bytes).call("buffer_bytes must be a whole number of bytes: using the default, #{BUFFER_BYTES}.")
      BUFFER_BYTES
    end

    # A wait of 0 would ask Fita without stopping.
    def flags_interval
      value = @given[:flags_interval]
      return FLAGS_INTERVAL if value.nil?

      seconds = value.is_a?(Numeric) ? Float(value, exception: false) : nil
      if seconds.nil? || seconds.nan?
        warning(:flags_interval).call("flags_interval must be a number of seconds: using the default, #{FLAGS_INTERVAL.to_i}.")
        return FLAGS_INTERVAL
      end
      bound = seconds.clamp(FLAGS_INTERVALS)
      warning(:flags_interval).call("flags_interval goes from 1 to 3600 seconds: using #{bound.to_i}.") if bound != seconds
      bound
    end

    # `breadcrumbs: { full_paths: true }`: the steps and the spans keep the whole path of a URL, with what can be a secret.
    def full_paths?
      given = @given[:breadcrumbs]
      return false if given.nil? || given == true || given == false
      return (given[:full_paths] || given["full_paths"]) == true if given.is_a?(Hash)

      warning(:breadcrumbs).call("breadcrumbs must be true, false or { full_paths: true }: they stay on.")
      false
    end

    def keep_properties
      names(:keep_properties, "keep_properties must be a list of property names: none is kept.")
    end

    # The option `name` as a list of texts, without the empty ones.
    def names(name, message)
      given = @given[name]
      return [] if given.nil?

      kept = given.is_a?(Array) ? given.select { |item| item.is_a?(String) || item.is_a?(Symbol) } : []
      warning(name).call(message) if !given.is_a?(Array) || kept.size < given.size
      kept.map { |item| Redact.utf8(item).strip }.reject(&:empty?)
    end

    # What becomes neither a trace nor a request metric: the default paths, plus `ignore_paths` and `FITA_IGNORE_PATHS`.
    def routine
      own = names(:ignore_paths, "ignore_paths must be a list of paths, as texts: what is not one was left out.")
      keep = Options.switch(env("FITA_TRACE_ROUTINE"))
      keep = @given[:trace_routine] == true if keep.nil?
      static = Options.switch(env("FITA_IGNORE_STATIC_ASSETS"))
      static = @given[:ignore_static_assets] != false if static.nil?
      Routine.new(Routine.paths(own + Routine.read_list(env("FITA_IGNORE_PATHS")), keep), static)
    end

    def propagation_targets
      Targets.read(env("FITA_TRACE_PROPAGATION_TARGETS") || @given[:trace_propagation_targets],
                   &warning(:trace_propagation_targets))
    end

    def read_key
      key = Keys.parse_key(env("FITA_KEY") || @given[:key])
      if key.is_a?(String)
        @guard.notify("init:key", "#{key}: the SDK stays off. Set FITA_KEY to the project's secret key.")
        return nil
      end
      if key.kind == "public"
        @guard.notify("init:public",
                      "on the server, use the secret key (fita_…_sec_…): the public key can only send events and read " \
                      "flags, so logs and errors will be rejected.")
      end
      key
    end

    # The region comes from the key (data does not move between regions): the option is only a check.
    def check_region(region, key)
      return if region.nil? || region.to_s.strip.empty?

      name = region.to_s.strip.downcase
      if !REGIONS.include?(name)
        @guard.notify("init:region", "region #{name.inspect} does not exist (br, us or de); using the key's, #{key.region}.")
      elsif name != key.region
        @guard.notify("init:region", "the key belongs to region #{key.region}, not #{name}: using the key's (data " \
                                     "stays in its region).")
      end
    end

    def read_host(key)
      raw = env("FITA_HOST") || @given[:host]
      host = raw ? Keys.safe_host(raw) : Keys.region_host(key.region)
      unless host
        @guard.notify("init:host",
                      "the host must use HTTPS (HTTP only for localhost): the key cannot cross the network " \
                      "unencrypted. The SDK stays off.")
      end
      host
    end

    # The minimum log level: `info` in `production` and `debug` elsewhere; an unknown one warns.
    def log_level(environment)
      raw = env("FITA_LOG_LEVEL") || @given[:log_level]
      default = environment == "production" ? "info" : "debug"
      return default if raw.nil? || raw.to_s.strip.empty?

      name = raw.to_s.strip.downcase
      name = LEVEL_NAMES.fetch(name, name)
      return name if LEVELS.key?(name)

      @guard.notify("init:log_level",
                    "log_level #{raw.to_s.inspect} does not exist (debug, info, warn or error); using #{default}.")
      default
    end

    def policy
      made = Redact.make_policy(@given[:redact])
      unless made.released.empty?
        @guard.notify("init:allow",
                      "redact.allow lets #{made.released.join(", ")} through: the value goes to Fita in the clear.")
      end
      made
    end

    # The service: the option or `FITA_SERVICE`, `OTEL_SERVICE_NAME`, the app's name and only then `ruby`.
    def service
      given = @given[:service].nil? ? "" : Redact.utf8(@given[:service]).strip
      env("FITA_SERVICE") || (given.empty? ? nil : given) || env("OTEL_SERVICE_NAME") || Service.discover || "ruby"
    end

    def release(environment)
      found = env("FITA_RELEASE") || (@given[:release] && Redact.utf8(@given[:release])) ||
              RELEASE_VARS.lazy.filter_map { |name| env(name) }.first
      return found if found || environment == "development"

      warning(:release).call(
        "no release: set FITA_RELEASE to this deploy's commit (or release: in Fita.init), so Fita can tell which deploy an " \
        "error started in. In Kubernetes, which reports no commit, put it in the image at build time or in the pod's env " \
        "from a label: https://fita.sh/docs/sdk#release"
      )
      nil
    end

    def server_name
      Socket.gethostname
    rescue StandardError
      ""
    end

    # The fraction of requests that become traces: `FITA_SAMPLE_RATE` wins over the code. `nil` when neither of
    # them says (then the one from `Fita::Tracing.start` applies, or 1).
    def sample_rate
      value = env("FITA_SAMPLE_RATE") || @given[:sample_rate]
      return nil if value.nil?

      rate = value.is_a?(Numeric) || value.is_a?(String) ? Float(value, exception: false) : nil
      if rate.nil? || !rate.finite?
        @guard.notify("init:sample_rate", "sample_rate #{value.inspect} is not a number between 0 and 1; using 1.")
        return 1.0
      end
      bound = rate.clamp(0.0, 1.0)
      @guard.notify("init:sample_rate", "sample_rate #{rate} is outside 0 to 1; using #{bound}.") if bound != rate
      bound
    end

    def metrics(key)
      Metrics.mode(@given[:metrics], env("FITA_METRICS"), key.kind == "public") do |message|
        @guard.notify("init:metrics", message)
      end
    end

    # The batch: `{ interval: s, max_items: n, max_bytes: n }`. Anything outside becomes the limit, with a warning.
    def batch
      given = @given[:batch]
      return DEFAULT_BATCH if given.nil?

      unless given.is_a?(Hash)
        @guard.notify("init:batch", "batch must be a Hash (interval, max_items, max_bytes); using the default.")
        return DEFAULT_BATCH
      end

      given = given.transform_keys { |k| k.to_s.to_sym }
      unknown = given.keys - Batch.members
      @guard.notify("init:batch", "batch: ignored: #{listed(unknown)}.") unless unknown.empty?
      Batch.new(
        within(given, :interval, 0.1, 60.0).to_f,
        within(given, :max_items, 1, DEFAULT_BATCH.max_items).to_i,
        within(given, :max_bytes, 1024, DEFAULT_BATCH.max_bytes).to_i
      )
    end

    # The number `name` of the batch between `low` and `high`, with a warning about what could not be used.
    def within(given, name, low, high)
      value = given[name]
      default = DEFAULT_BATCH[name]
      return default if value.nil?

      unless value.is_a?(Numeric) && value.to_f.finite?
        @guard.notify("init:batch:#{name}", "batch: #{name} is not a number, using #{default}.")
        return default
      end

      bound = value.clamp(low, high)
      if bound != value
        @guard.notify("init:batch:#{name}", "batch: #{name} #{value} is outside #{low} to #{high}, using #{bound}.")
      end
      bound
    end
  end
end
