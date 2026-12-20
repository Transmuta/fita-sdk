# frozen_string_literal: true

require_relative "contract_test"

# The metrics contract (`contract/metrics.json`), case by case, on the aggregator that `Fita.metric` and the automatic
# metrics use.
class MetricsContractTest < Minitest::Test
  METRICS = Contract.read("metrics.json")

  # The point in the contract's format, leaving out the empty buckets.
  def shape(point)
    base = { "name" => point.name, "type" => point.type, "unit" => point.unit, "labels" => point.labels }
    return base.merge("value" => point.value) unless point.type == "histogram"

    assert_equal METRICS["bounds"][point.unit] || METRICS["bounds"]["default"], point.bounds
    assert_equal point.bounds.size + 1, point.counts.size
    buckets = point.counts.each_with_index.filter_map { |n, i| [i.to_s, n] if n.positive? }.to_h
    base.merge("count" => point.count, "sum" => point.value, "buckets" => buckets)
  end

  def ordered(points)
    points.sort_by { |p| JSON.generate([p["name"], p["labels"].sort]) }
  end

  def test_the_interval_the_limits_and_the_bounds
    assert_equal METRICS["interval_seconds"], Fita::Metrics::INTERVAL
    assert_equal METRICS["limits"], Fita::Metrics::LIMITS.transform_keys(&:to_s)
    assert_equal METRICS["bounds"], Fita::Metrics::BOUNDS
  end

  Contract.cases(self, "mode", METRICS["mode"], ->(c) { JSON.generate(c) }) do |t, c|
    got = Fita::Metrics.mode(c["option"], c["env"], c["public_key"] == true) { |_message| nil }
    t.assert_equal c["expected"], got
  end

  Contract.cases(self, "aggregate", METRICS["aggregate"], ->(c) { c["name"] }) do |t, c|
    limits = (c["limits"] || {}).transform_keys(&:to_sym)
    metrics = Fita::Metrics::Aggregator.new(Fita::Redact.make_policy, limits: limits) { |_topic, _message| nil }
    sent = []
    c["calls"].each do |call|
      if call["send"] then sent << metrics.drain.map { |p| t.shape(p) }
      else metrics.record(call["name"], call["value"], call["labels"], call["type"], call["unit"])
      end
    end
    sent << metrics.drain.map { |p| t.shape(p) } if sent.size < c["expected"].size
    t.assert_equal(c["expected"].map { |points| t.ordered(points) }, sent.map { |points| t.ordered(points) })
  end

  Contract.cases(self, "request", METRICS["requests"], ->(c) { c["name"] }) do |t, c|
    r = c["request"]
    t.assert_equal c["expected"], Fita::Requests.labels(r["method"], r["route"], r["status"])
  end
end
