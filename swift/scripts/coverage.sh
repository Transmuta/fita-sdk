#!/usr/bin/env bash
# Fita's tests with the coverage measured (the llvm-cov that comes with Swift), on Linux, with a floor. Left out of
# the measurement: Sources/Fita/Apple/ and what is in Apple's `#if` (the screens, the Objective-C exception, the
# `traceparent` in URLSession, the main thread's stack), which does not compile on Linux; the Mac job runs the tests
# with them. The real crash (CrashTests) dies in a child process, which never gets to write its own measurement.
# Extra `swift test` options (a build folder, for example) go in SWIFT_BUILD_FLAGS.
set -euo pipefail
cd "$(dirname "$0")/.."

floor=97

# shellcheck disable=SC2086
swift test ${SWIFT_BUILD_FLAGS:-} --enable-code-coverage
# shellcheck disable=SC2086
bin=$(swift build ${SWIFT_BUILD_FLAGS:-} --show-bin-path)
# the name of the tests' binary changes with the Swift version
tests=$(find "$bin" -maxdepth 1 -type f \( -name 'FitaTests.so' -o -name '*.xctest' \) | head -1)
[ -n "$tests" ] || { echo "could not find the tests' binary in $bin" >&2; exit 1; }

report=$(llvm-cov report "$tests" -instr-profile="$bin/codecov/default.profdata" --ignore-filename-regex='(Tests/|\.build/|/derived/)')
echo "$report"
# column 10 of TOTAL is the one for lines
lines=$(echo "$report" | awk '$1 == "TOTAL" { sub("%", "", $10); print $10 }')
[ -n "$lines" ] || { echo "the report came without the total" >&2; exit 1; }
echo "lines covered: $lines% (the floor is $floor%)"
awk -v lines="$lines" -v floor="$floor" 'BEGIN { exit !(lines >= floor) }' || { echo "below the floor" >&2; exit 1; }
