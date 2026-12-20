#!/usr/bin/env bash
# The newest stable version of a module that is already past the 7-day quarantine, by the date
# proxy.golang.org keeps. CI tests each integration on it, besides the minimum in go.mod.
#
#   scripts/newest.sh go.opentelemetry.io/otel        # v1.x
#   scripts/newest.sh github.com/labstack/echo/v5     # v5.x
set -euo pipefail
mod=${1:?usage: scripts/newest.sh <module>}
major=1
if [[ $mod =~ /v([0-9]+)$ ]]; then major=${BASH_REMATCH[1]}; fi
escaped=$(sed -E 's/([A-Z])/!\L\1/g' <<<"$mod")
limit=$(date -u -d '7 days ago' +%s)
base="https://proxy.golang.org/$escaped/@v"
for ver in $(curl -fsS --retry 6 "$base/list" | grep -E "^v$major\.[0-9]+\.[0-9]+$" | sort -rV); do
	when=$(curl -fsS --retry 6 "$base/$ver.info" | sed -E 's/.*"Time":"([^"]+)".*/\1/')
	if [ "$(date -u -d "$when" +%s)" -le "$limit" ]; then
		echo "$ver"
		exit 0
	fi
done
echo "no version of $mod is past the quarantine" >&2
exit 1
