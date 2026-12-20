# frozen_string_literal: true

# Traces for the Fita SDK for Ruby, through OpenTelemetry. The gem has no dependencies of its own: only fita-sh
# and the app's OpenTelemetry (the api and the sdk), in a version range with a minimum and a maximum, connected
# only through its public API. Nothing runs on install.
require_relative "../fita-sh/lib/fita/version"

Gem::Specification.new do |spec|
  spec.name = "fita-sh-tracing"
  spec.version = Fita::VERSION
  spec.summary = "Traces for the Fita SDK for Ruby, through the app's OpenTelemetry."
  spec.description = "Connects the app's OpenTelemetry to Fita: each request becomes a trace, with its logs and " \
                     "errors, through the same queue and the same redaction as the fita-sh gem."
  spec.authors = ["Transmuta"]
  spec.homepage = "https://fita.sh/docs/sdk"
  spec.license = "MIT"
  spec.required_ruby_version = ">= 3.2"
  spec.files = Dir["lib/fita/tracing.rb", "lib/fita/tracing/*.rb", "lib/fita/sh/tracing.rb"].sort + %w[LICENSE README.md]
  spec.require_paths = ["lib"]
  spec.add_dependency "fita-sh", Fita::VERSION
  # OpenTelemetry belongs to the app: you update it in your normal flow, without waiting for a release of ours.
  # The minimum is what still runs on Ruby 3.2 (sdk 1.10) and the first one to declare logger (api 1.8), which
  # no longer comes without asking on Ruby 4. CI tests the minimum and the newest in the range that is past the
  # 7-day quarantine.
  spec.add_dependency "opentelemetry-api", ">= 1.8", "< 2"
  spec.add_dependency "opentelemetry-sdk", ">= 1.10", "< 2"
  spec.metadata = {
    "homepage_uri" => "https://fita.sh/docs/sdk",
    "source_code_uri" => "https://github.com/Transmuta/fita-sdk",
    "rubygems_mfa_required" => "true"
  }
end
