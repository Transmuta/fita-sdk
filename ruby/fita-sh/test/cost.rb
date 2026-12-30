# frozen_string_literal: true

# How the cost of a search is measured (`contract/driver_text.json`, `cost_growth`): by how the time grows with the text, so
# that a slow machine passes and a quadratic rule does not.
module Cost
  module_function

  # The text of the pieces: `[[text, times], …]`.
  def build(pieces) = pieces.map { |text, times| text * times }.join

  # How many times longer the whole text takes than one with a `part` of its repetitions.
  def growth(pieces, rule, &run)
    whole = build(pieces)
    small = build(pieces.map { |text, times| [text, [1, times / rule["part"]].max] })
    ratio = Float::INFINITY
    rule["tries"].times do
      few = time_of(rule["tries"]) { run.call(small) }
      all = time_of(rule["tries"]) { run.call(whole) }
      raise "#{all.round} ms: the search hangs" if all >= rule["max_ms"]

      ratio = [ratio, all / few].min
      break if ratio <= rule["max_ratio"]
    end
    ratio
  end

  # The milliseconds of one run, as the best of `tries`, each with enough runs for the clock to see.
  def time_of(tries)
    Array.new(tries) do
      runs = 0
      took = 0
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      while took < 1
        yield
        runs += 1
        took = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000
      end
      took / runs
    end.min
  end
end
