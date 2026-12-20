#!/usr/bin/env bash
# The quarantine: no dependency (not even a test one) published less than 7 days ago. It checks each module of the
# given go.sum files by the date proxy.golang.org keeps. Go picks the minimum version each go.mod asks for
# (never the newest one in the registry), so checking what is in go.sum is enough.
#
#   scripts/quarantine.sh tracing/go.sum e2e/go.sum
set -euo pipefail
limit=$(date -u -d '7 days ago' +%s)
fail=0
for sum in "$@"; do
	while read -r mod ver; do
		# the proxy wants the uppercase letters of the path as !lowercase
		escaped=$(sed -E 's/([A-Z])/!\L\1/g' <<<"$mod")
		when=$(curl -fsS --retry 6 "https://proxy.golang.org/$escaped/@v/$ver.info" | sed -E 's/.*"Time":"([^"]+)".*/\1/')
		if [ "$(date -u -d "$when" +%s)" -gt "$limit" ]; then
			echo "✕ $mod $ver was published on $when, less than 7 days ago"
			fail=1
		fi
	done < <(awk '{ sub("/go.mod$", "", $2); print $1, $2 }' "$sum" | sort -u)
done
if [ "$fail" = 0 ]; then echo "everything in the go.sum files was published at least 7 days ago."; fi
exit "$fail"
