#!/usr/bin/env bash
# The newest stable version of swift-log that is already past the 7-day quarantine, by the date of the tag in the
# official repository, within the range FitaLogging accepts (1.x). The tag's date is the commit's, which can come
# hours before the release: so the count is 8 days, one of them as slack. Writes only the version.
set -euo pipefail
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
git clone --quiet --bare --filter=blob:none https://github.com/apple/swift-log.git "$dir/swift-log.git"
limit=$(($(date -u +%s) - 8 * 24 * 60 * 60))
git -C "$dir/swift-log.git" for-each-ref --format '%(refname:short) %(creatordate:unix)' refs/tags |
	awk -v limit="$limit" '$1 ~ /^1\.[0-9]+\.[0-9]+$/ && $2 <= limit { print $1 }' |
	sort -t. -k1,1n -k2,2n -k3,3n | tail -1
