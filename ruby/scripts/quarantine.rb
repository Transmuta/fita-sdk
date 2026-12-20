# frozen_string_literal: true

# The dependency quarantine: no version locked in a Gemfile.lock may have been published on RubyGems less than 7
# days ago. A version that new has not had time to be examined by anyone, and that is how a compromised gem gets
# in.
#
#   ruby scripts/quarantine.rb fita-sh/Gemfile.lock fita-sh-tracing/Gemfile.lock e2e/Gemfile.lock
#
# Exits with 1 and lists what is too new.
#
#   ruby scripts/quarantine.rb --newest opentelemetry-sdk ">= 1.10, < 2"
#
# Writes the newest version of the gem within the range that is past the quarantine (without pre-releases;
# yanked ones do not show up in RubyGems' list).
#
#   ruby scripts/quarantine.rb --gemfile opentelemetry-api ">= 1.8, < 2" opentelemetry-common ">= 0"
#
# The same for several gems, written as Gemfile lines (`gem "name", "version"`): this is what CI uses to test the
# top of the range, with its dependencies past the quarantine too (Bundler has no option for that). Only the
# standard library.
require "json"
require "net/http"
require "time"

DAYS = 7
CUTOFF = Time.now.utc - (DAYS * 86_400)

def versions(name)
  @versions ||= {}
  @versions[name] ||= begin
    uri = URI("https://rubygems.org/api/v1/versions/#{name}.json")
    response = Net::HTTP.get_response(uri, { "user-agent" => "fita-sdk-ci" })
    raise "could not read #{name} on RubyGems: #{response.code}" unless response.is_a?(Net::HTTPSuccess)

    JSON.parse(response.body)
  end
end

def newest(name, requirement)
  wanted = Gem::Requirement.new(*requirement.split(",").map(&:strip))
  found = versions(name)
          .reject { |v| v["prerelease"] || v["platform"] != "ruby" }
          .select { |v| Time.parse(v["created_at"]) <= CUTOFF && wanted.satisfied_by?(Gem::Version.new(v["number"])) }
          .max_by { |v| Gem::Version.new(v["number"]) }
  abort "no version of #{name} #{requirement} past the quarantine" unless found
  found["number"]
end

case ARGV.first
when "--newest"
  puts newest(ARGV[1], ARGV[2])
  exit 0
when "--gemfile"
  ARGV.drop(1).each_slice(2) { |name, requirement| puts %(gem "#{name}", "#{newest(name, requirement)}") }
  exit 0
end

problems = []
ARGV.each do |lock|
  in_gem = false
  File.foreach(lock) do |line|
    in_gem = true if line.start_with?("GEM")
    in_gem = false if line.strip.empty?
    next unless in_gem && (m = line.match(/\A {4}([A-Za-z0-9_.-]+) \(([^)]+)\)\n?\z/))

    name = m[1]
    number, platform = m[2].split("-", 2)
    found = versions(name).find { |v| v["number"] == number && v["platform"] == (platform || "ruby") }
    raise "#{name} #{m[2]} (#{lock}) is not on RubyGems" unless found

    at = Time.parse(found["created_at"])
    puts "#{lock}: #{name} #{m[2]}, published on #{at.strftime("%Y-%m-%d")}"
    problems << "#{name} #{m[2]} (#{lock})" if at > CUTOFF
  end
end

if problems.empty?
  puts "no version published less than #{DAYS} days ago."
else
  warn "published less than #{DAYS} days ago (the quarantine):"
  problems.each { |p| warn "  #{p}" }
  exit 1
end
