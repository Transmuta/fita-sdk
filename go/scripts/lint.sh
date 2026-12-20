#!/usr/bin/env bash
# The static analyzer (staticcheck, with every rule) on each module. It runs through `go run` at a fixed version,
# without entering anyone's go.mod. The second pass looks only at non-test code, and finds what only a test uses.
#
#   scripts/lint.sh
set -euo pipefail
cd "$(dirname "$0")/.."
staticcheck=honnef.co/go/tools/cmd/staticcheck@v0.8.2
fail=0
for module in . tracing fitazap fitazerolog fitagin fitaecho e2e; do
	echo "staticcheck $module"
	(cd "$module" && go run "$staticcheck" -checks all ./... && go run "$staticcheck" -tests=false -checks U1000 ./...) || fail=1
done
exit "$fail"
