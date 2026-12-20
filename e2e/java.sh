#!/usr/bin/env bash
# The end-to-end test scenario on the JVM (e2e/README.md): `scenario` or `crash`, in a customer's app
# (java/e2e) with the SDK, tracing and OpenTelemetry as dependencies, run with the real java (and not by
# Gradle, which would change the exit code). Gradle only builds the folder with the jars, through the checked
# wrapper and with dependency verification. E2E_JAVA_OPTS goes to the app's java: with it, the same scenario
# runs with the OpenTelemetry javaagent and fita-tracing as an extension
# (-javaagent:<agent> -Dotel.javaagent.extensions=java/fita-tracing/build/libs/fita-tracing-0.1.0.jar).
set -euo pipefail
cd "$(dirname "$0")/../java"
case "${1:-}" in
	scenario) main=scenario.Scenario ;;
	crash) main=scenario.Crash ;;
	*) echo "usage: e2e/java.sh scenario|crash" >&2; exit 64 ;;
esac
./gradlew --quiet --console=plain :e2e:install :fita-tracing:jar >&2
code=0
# shellcheck disable=SC2086 # the options are separate words, as on the command line
java ${E2E_JAVA_OPTS:-} -cp "e2e/build/app/*" "$main" || code=$?
exit "$code"
