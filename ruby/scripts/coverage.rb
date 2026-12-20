# frozen_string_literal: true

# The line coverage of both gems, through the standard library's `Coverage`. Runs the suites of fita-sh, of
# fita-sh-tracing and of Rails, joins the measurements and exits with 1 below the floor:
#
#   ruby scripts/coverage.rb
#
# Half of the tests start the app in a separate process (the end of the process, fork, Rails), and the code that
# matters there only runs in it. That is why this same file gets into every process, through RUBYOPT: it
# measures and, at the end, leaves the measurement in the COVERAGE_DIR folder. Whatever leaves through `exit!`
# does not get to leave one.
require "coverage"
require "json"

# The floor: the last measurement, rounded down. It goes up when coverage goes up, and never down.
FLOOR = 95

ROOT = File.expand_path("..", __dir__)
# without version.rb, which the gemspec loads before the measurement starts
SOURCES = Dir[File.join(ROOT, "{fita-sh,fita-sh-tracing}/lib/**/*.rb")].reject { |path| path.end_with?("/version.rb") }.freeze

if (dir = ENV.fetch("COVERAGE_DIR", nil))
  Coverage.start(lines: true)
  # the first at_exit registered is the last one to run: the SDK's is measured too
  at_exit do
    lines = Coverage.result(stop: false, clear: false).slice(*SOURCES).transform_values { |found| found[:lines] }
    File.write(File.join(dir, "#{Process.pid}.json"), JSON.generate(lines))
  end
  return
end

require "tmpdir"

SUITES = { "fita-sh" => "test/run.rb", "fita-sh-tracing" => "test/run.rb", "rails" => "test/railtie_test.rb" }.freeze

# The sum of the measurements of all processes, line by line (`nil` is a line without code).
def merge(dir)
  Dir[File.join(dir, "*.json")].each_with_object({}) do |path, total|
    JSON.parse(File.read(path)).each do |source, lines|
      total[source] = (total[source] || lines.map { |n| n && 0 }).zip(lines).map { |a, b| a && (a + b.to_i) }
    end
  end
end

# Writes one line per file, with the lines nobody ran, and returns the percentage of the total.
def report(total)
  # a file that no test loaded counts entirely as not covered
  (SOURCES - total.keys).each { |source| total[source] = Coverage.line_stub(source) }
  total.sort.each do |source, lines|
    missed = lines.each_index.select { |i| lines[i]&.zero? }.map { |i| i + 1 }
    code = lines.compact.size
    puts format("%6.1f%%  %s  %s", 100.0 * (code - missed.size) / code, source.delete_prefix("#{ROOT}/"), missed.join(" "))
  end
  code = total.values.flatten.compact
  100.0 * code.count(&:positive?) / code.size
end

Dir.mktmpdir do |dir|
  env = { "COVERAGE_DIR" => dir, "RUBYOPT" => "-r#{File.expand_path(__FILE__)}" }
  SUITES.each do |gem, suite|
    system(env, "bundle", "exec", "ruby", "-Itest", suite, chdir: File.join(ROOT, gem)) || abort("the #{gem} suite failed")
  end
  percent = report(merge(dir))
  puts format("coverage: %.2f%% of the lines (the floor is %d%%)", percent, FLOOR)
  abort "coverage fell below the floor" if percent < FLOOR
end
