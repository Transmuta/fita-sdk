# frozen_string_literal: true

module Fita
  # The SDK's metrics (`contract/metrics.json`): `Fita.metric` and the automatic ones add up here, in the process, and
  # every minute one point per series goes out, instead of one per call.
  #
  # **The sum goes as a delta** (what happened in the period), not as a total since the process started: with several
  # processes of the same service on the same machine (Puma in cluster mode), each one's totals would clash in the same
  # series, and a short-lived process would die before its second point.
  #
  # **The series limit is per process.** A label that changes on every request (the order id) would create one series
  # per call, which weighs on Fita and on the bill: past the limit, the count adds up in a single series, with
  # `otel.metric.overflow`, and the SDK warns about which metric it is.
  module Metrics
    INTERVAL = 60.0
    TYPES = %w[gauge counter histogram].freeze
    OVERFLOW = { "otel.metric.overflow" => "true" }.freeze
    LIMITS = {
      names: 1000, series_per_metric: 500, series: 2000, forget_hours: 24, labels: 20, name_length: 200,
      label_name_length: 100, label_value_length: 200
    }.freeze
    # The buckets, by unit: the same in every language, because Fita adds the series up bucket by bucket.
    BOUNDS = {
      "s" => [0.005, 0.01, 0.025, 0.05, 0.075, 0.1, 0.25, 0.5, 0.75, 1, 2.5, 5, 7.5, 10].freeze,
      "By" => [1024, 4096, 16_384, 65_536, 262_144, 1_048_576, 4_194_304, 16_777_216, 67_108_864, 268_435_456,
               1_073_741_824].freeze,
      "default" => [0, 5, 10, 25, 50, 75, 100, 250, 500, 750, 1000, 2500, 5000, 7500, 10_000].freeze
    }.freeze
    MODES = { "all" => "all", "true" => "all", "off" => "off", "false" => "off", "app" => "app" }.freeze
    # how many different calls the redaction shortcut remembers within a period
    MAX_SEEN = 5000

    Metric = Struct.new(:type, :unit, :series)
    # A point: one series in the period. In a histogram, `value` is the sum.
    # rubocop:disable-next Lint/StructNewOverride -- `count` is OTLP's name, and nobody counts the members
    Point = Struct.new(:metric, :name, :labels, :key, :unit, :value, :count, :counts, :bounds) do
      def type = metric.type
    end

    module_function

    # What is on (`all`, `app` or `off`): `FITA_METRICS` wins over the option, and the public key does not send metrics.
    # The block gets the warning about a value that does not exist.
    def mode(option, from_env, public_key)
      return "off" if public_key

      [from_env, option].each do |value|
        next if value.nil? || value == ""

        found = MODES[value.to_s.strip.downcase]
        return found if found

        yield "metrics #{value.inspect} does not exist: use all, app (only the ones from Fita.metric) or off."
      end
      "all"
    end

    # The finite number of the call, or `nil`. `BigDecimal` (money) is a number too.
    def number(value)
      return nil unless Numeric === value && value.real?

      n = value.to_f
      n.finite? ? n : nil
    end

    # Can the value be a label? Lists, objects and `nil` cannot.
    def label?(value)
      case value
      when String, Symbol, Integer, Float, true, false then true
      else false
      end
    end

    # The label as text.
    def label_text(value)
      # 3.0 and 3 are the same series, as in the languages that have a single number type
      return value.to_i.to_s if value.is_a?(Float) && value.abs < 1e15 && value == value.to_i

      value.to_s
    end

    # The sums of the period. Safe to call from several threads at once. The block gets the warnings
    # (`topic, message`).
    class Aggregator
      def initialize(policy, limits: {}, now: -> { Transport.monotonic }, &warn)
        @policy = policy
        @limits = LIMITS.merge(limits)
        @now = now
        @warn = warn
        @mutex = Thread::Mutex.new
        @metrics = {}
        @known = 0
        @known_since = now.call
        # the current period: the series that had a call, and the shortcut for the calls already redacted
        @current = {}
        @seen = {}
      end

      # How many series are waiting to be sent.
      def size = @current.size

      # Adds one call to the period. Only Fita's own work runs under the lock: warnings go out after it.
      def record(name, value, labels = nil, type = nil, unit = nil)
        name = name.to_s if Symbol === name
        return unless String === name

        # `strip` raises on text with a stray byte
        name = Redact.utf8(name)
        return if name.strip.empty?

        n = Metrics.number(value)
        if n.nil?
          @warn.call("metric:value", "metric \"#{name[0, 60]}\" came without a number, and was not sent.")
          return
        end
        raw = Hash === labels ? labels : {}
        type = type.to_s unless NilClass === type
        shortcut = shortcut_of(name, raw)
        warnings = nil
        @mutex.synchronize { warnings = add(name, n, raw, shortcut, type, unit) }
        warnings&.each { |topic, message| @warn.call(topic, message) }
      end

      # The points of the period, one per series, and the period starts over.
      def drain
        points = @mutex.synchronize do
          current = @current
          @current = {}
          @seen = {}
          if @now.call - @known_since >= @limits[:forget_hours] * 3600
            @known_since = @now.call
            @known = 0
            @metrics.each_value { |metric| metric.series.clear }
          end
          current.values
        end
        points.each { |point| point.unit = point.metric.unit }
        # a sum that overflowed is not a point: in JSON, it would bring down the whole request
        points.select { |point| point.value.finite? }
      end

      private

      # The call as it came, so a repeated one is not redacted again; one that brings another type of value gets no
      # shortcut.
      def shortcut_of(name, raw)
        return name if raw.empty?

        key = [name]
        raw.each do |label, value|
          return nil unless Metrics.label?(value) && (String === label || Symbol === label)

          key << label << value
        end
        key
      end

      # Adds the call, and returns its warnings (which go out outside the lock).
      def add(name, value, raw, shortcut, type, unit)
        warnings = []
        point = shortcut && @seen.fetch(shortcut, MISSING)
        if point.nil? || point.equal?(MISSING)
          return if shortcut && point.nil?

          point = find(name, raw, type, warnings)
          @seen[shortcut] = point if shortcut && @seen.size < MAX_SEEN
          return warnings if point.nil?
        end
        metric = point.metric
        if type && type != metric.type && TYPES.include?(type)
          warnings << ["metric:type:#{point.name}",
                       "metric \"#{point.name}\" is a #{metric.type}, and a call asked for #{type}: using #{metric.type}."]
        end
        metric.unit = unit.to_s[0, 63] if metric.unit.empty? && (String === unit || Symbol === unit)
        if metric.type != "gauge" && value.negative?
          warnings << ["metric:negative:#{point.name}",
                       "metric \"#{point.name}\" (#{metric.type}) does not accept negative values: the call was not sent."]
          return warnings
        end
        case metric.type
        when "gauge" then point.value = value
        when "counter" then point.value += value
        else observe(point, value)
        end
        @current[point.key] = point
        warnings
      end

      MISSING = Object.new.freeze
      private_constant :MISSING

      def observe(point, value)
        if point.counts.empty?
          point.bounds = BOUNDS[point.metric.unit] || BOUNDS["default"]
          point.counts = Array.new(point.bounds.size + 1, 0)
        end
        # the upper bound belongs to the bucket
        point.counts[point.bounds.bsearch_index { |bound| value <= bound } || point.bounds.size] += 1
        point.count += 1
        point.value += value
      end

      # The series of a call, already redacted and within the limits, or `nil`.
      def find(raw_name, raw, type, warnings)
        name = Redact.redact_text(raw_name.strip, @policy)[0, @limits[:name_length]]
        metric = @metrics[name]
        if metric.nil?
          if @metrics.size >= @limits[:names]
            warnings << ["metric:names",
                         "more than #{@limits[:names]} metric names in this process: \"#{name[0, 60]}\" was not sent. " \
                         "What changes on every call cannot go in the name."]
            return nil
          end
          metric = @metrics[name] = Metric.new(TYPES.include?(type) ? type : "gauge", "", {})
        end
        labels = clean(raw)
        key = [name, labels]
        if !labels.empty? && !metric.series.key?(key)
          if metric.series.size >= @limits[:series_per_metric] || @known >= @limits[:series]
            fate = metric.type == "gauge" ? "new ones are not sent" : "new ones add up in a single series"
            warnings << ["metric:series:#{name}",
                         "metric \"#{name}\" went over the limit of label combinations in this process: #{fate}. " \
                         "Remove the label that changes on every request."]
            return nil if metric.type == "gauge"

            labels = OVERFLOW
            key = [name, labels]
          else
            metric.series[key] = true
            @known += 1
          end
        end
        @current[key] || Point.new(metric, name, labels, key, "", 0.0, 0, [], [])
      end

      def clean(raw)
        return {} if raw.empty?

        # lists and objects are not labels, not even redacted; and numbers become text before redaction: a CPF given as
        # a number disappears just like one given as text
        scalars = raw.filter_map { |label, value| [label, Metrics.label_text(value)] if Metrics.label?(value) }.to_h
        given = Redact.redact(scalars, @policy)
        pairs = given.reject { |label, _| label.empty? }.map do |label, value|
          [label[0, @limits[:label_name_length]], value[0, @limits[:label_value_length]]]
        end
        pairs.sort.first(@limits[:labels]).to_h.freeze
      end
    end

    # The labels in OTLP's format.
    def attributes(labels)
      labels.map { |key, value| { "key" => key, "value" => { "stringValue" => value } } }
    end

    # The points as OTLP in JSON (the `metrics` of a `scopeMetrics`), grouped by name, with sums as deltas.
    def otlp(points, start_ns, end_ns)
      period = { "startTimeUnixNano" => start_ns.to_s, "timeUnixNano" => end_ns.to_s }
      points.group_by(&:name).map do |name, group|
        first = group.first
        entry = { "name" => name }
        entry["unit"] = first.unit unless first.unit.empty?
        case first.type
        when "histogram"
          entry["histogram"] = {
            "aggregationTemporality" => 1,
            "dataPoints" => group.map do |p|
              { "attributes" => attributes(p.labels), **period, "count" => p.count, "sum" => p.value,
                "bucketCounts" => p.counts, "explicitBounds" => p.bounds }
            end
          }
        when "counter"
          entry["sum"] = {
            "aggregationTemporality" => 1, "isMonotonic" => true,
            "dataPoints" => group.map { |p| { "attributes" => attributes(p.labels), **period, "asDouble" => p.value } }
          }
        else
          entry["gauge"] = {
            "dataPoints" => group.map do |p|
              { "attributes" => attributes(p.labels), "timeUnixNano" => end_ns.to_s, "asDouble" => p.value }
            end
          }
        end
        entry
      end
    end

    # One queue item: a `resourceMetrics` in JSON.
    def payload(points, start_ns, end_ns, resource, sdk)
      Errors.dumps({ "resource" => { "attributes" => attributes(resource) },
                     "scopeMetrics" => [{ "scope" => sdk, "metrics" => otlp(points, start_ns, end_ns) }] })
    end
  end
end
