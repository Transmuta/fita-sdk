# frozen_string_literal: true

# The Fita SDK for Ruby. The gem only uses the standard library (and only "default" gems, which come with Ruby
# and do not become dependencies): no runtime dependencies, and nothing runs on install.
require_relative "lib/fita/version"

Gem::Specification.new do |spec|
  spec.name = "fita-sh"
  spec.version = Fita::VERSION
  spec.summary = "The Fita SDK for Ruby: logs, errors, metrics, analytics and feature flags. No dependencies."
  spec.description = "Sends the app's logs, unhandled errors, metrics and events to Fita, and answers feature " \
                     "flags right away. Hooks into Rails, Rack, Sidekiq and GoodJob by itself, and redacts " \
                     "passwords and personal data before sending."
  spec.authors = ["Transmuta"]
  spec.homepage = "https://fita.sh/docs/sdk"
  spec.license = "MIT"
  spec.required_ruby_version = ">= 3.2"
  spec.files = Dir["lib/fita.rb", "lib/fita/*.rb"].sort + %w[LICENSE README.md]
  spec.require_paths = ["lib"]
  spec.metadata = {
    "homepage_uri" => "https://fita.sh/docs/sdk",
    "source_code_uri" => "https://github.com/Transmuta/fita-sdk",
    "rubygems_mfa_required" => "true"
  }
end
