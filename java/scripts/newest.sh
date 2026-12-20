#!/usr/bin/env bash
# The newest version of a Maven Central library that is already past the 7-day quarantine (only stable ones,
# X.Y.Z, within the major version asked for), by the date Central received the POM. CI tests each integration
# with it, besides the minimum of the range.
#
#   scripts/newest.sh <group> <artifact> <major version>     # e.g. io.ktor ktor-server-core-jvm 3
set -euo pipefail
group=$1 artifact=$2 major=$3
limit=$(date -u -d '7 days ago' +%s)
base="https://repo1.maven.org/maven2/${group//.//}/$artifact"
for ver in $(curl -fsS --retry 6 "$base/maven-metadata.xml" | sed -nE "s/.*<version>(${major}\.[0-9]+\.[0-9]+)<\/version>.*/\1/p" | sort -rV); do
	when=$(curl -fsSI --retry 6 "$base/$ver/$artifact-$ver.pom" | tr -d '\r' | sed -n 's/^[Ll]ast-[Mm]odified: //p')
	if [ -n "$when" ] && [ "$(date -u -d "$when" +%s)" -le "$limit" ]; then
		echo "$ver"
		exit 0
	fi
done
echo "no $major.x version of $group:$artifact is past the quarantine" >&2
exit 1
