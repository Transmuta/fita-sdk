#!/usr/bin/env bash
# The end-to-end test scenario in Ruby (e2e/README.md): `scenario` or `crash`, in a customer's app (ruby/e2e)
# with both Fita gems and the app's OpenTelemetry, as a real app would run. The gems live in a folder only for
# the end-to-end test, locked by Gemfile.lock.
set -euo pipefail
cd "$(dirname "$0")/../ruby/e2e"
export BUNDLE_GEMFILE="$PWD/Gemfile" BUNDLE_PATH="$PWD/.bundle-e2e" BUNDLE_FROZEN=true
bundle install --quiet >&2
case "${1:-}" in
	scenario) exec bundle exec ruby scenario.rb ;;
	crash) exec bundle exec ruby crash.rb ;;
	*) echo "usage: e2e/ruby.sh scenario|crash" >&2; exit 64 ;;
esac
