#!/usr/bin/env bash
# The test coverage of each module, with a floor: below it, this fails. The floor is today's measurement, rounded
# down; if it really went up, raise it here too.
#
#   scripts/coverage.sh            # every module
#   scripts/coverage.sh -v         # and each function below 100%
#
# What only the tests use (internal/testingest and internal/contracterr) is left out. What runs in a child
# process (the SIGTERM that ends the app, in signal_unix.go) is tested, but Go does not count it here.
set -euo pipefail
cd "$(dirname "$0")/.."
verbose=${1:-}
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
fail=0

# measure <module> <floor>
measure() {
	local total
	if ! (cd "$1" && go test -coverpkg=./... -coverprofile="$dir/all" ./...) >"$dir/log" 2>&1; then
		cat "$dir/log"
		exit 1
	fi
	grep -vE '^fita\.sh/go/internal/(testingest|contracterr)/' "$dir/all" >"$dir/profile"
	(cd "$1" && go tool cover -func="$dir/profile") >"$dir/functions"
	if [ "$verbose" = -v ]; then awk '$1 != "total:" && $NF != "100.0%"' "$dir/functions"; fi
	total=$(awk '$1 == "total:" { sub("%", "", $NF); print $NF }' "$dir/functions")
	if awk -v total="$total" -v floor="$2" 'BEGIN { exit !(total < floor) }'; then
		echo "✕ $1: $total%, below the floor of $2%"
		fail=1
	else
		echo "$1: $total% (floor $2%)"
	fi
}

measure . 97
measure tracing 97
measure fitazap 100
measure fitazerolog 100
measure fitagin 100
measure fitaecho 91
exit "$fail"
