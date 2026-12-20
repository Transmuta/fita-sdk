#!/usr/bin/env bash
# The newest version of OpenTelemetry for Java that is already past the 7-day quarantine (only stable 1.x). CI
# tests tracing with it, besides the minimum of the range (the one in gradle.properties).
set -euo pipefail
exec "$(dirname "$0")/newest.sh" io.opentelemetry opentelemetry-api 1
