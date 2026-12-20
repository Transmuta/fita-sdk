#!/usr/bin/env bash
# The quarantine: no dependency (not even a test one, or a build tool like the Android Gradle Plugin) published
# less than 7 days ago. It checks each component in gradle/verification-metadata.xml (everything the build
# downloads, with the hash of each file) by the date the registry received the POM: Maven Central, or Google's
# Maven for what is Android's. And the wrapper's Gradle distribution by the build date services.gradle.org keeps.
# The build only uses fixed versions, and the verification refuses any file outside the list: checking the list
# is enough.
#
#   scripts/quarantine.sh
set -euo pipefail
cd "$(dirname "$0")/.."
limit=$(date -u -d '7 days ago' +%s)
fail=0
while read -r group name version; do
	path="${group//.//}/$name/$version/$name-$version.pom"
	when=""
	for repo in https://repo1.maven.org/maven2 https://dl.google.com/dl/android/maven2; do
		when=$(curl -fsSI --retry 6 "$repo/$path" 2>/dev/null | tr -d '\r' | sed -n 's/^[Ll]ast-[Mm]odified: //p' || true)
		[ -n "$when" ] && break
	done
	if [ -z "$when" ] || [ "$(date -u -d "$when" +%s)" -gt "$limit" ]; then
		echo "✕ $group:$name:$version was published on ${when:-?}, less than 7 days ago"
		fail=1
	fi
done < <(sed -nE 's/.*<component group="([^"]+)" name="([^"]+)" version="([^"]+)".*/\1 \2 \3/p' gradle/verification-metadata.xml)
gradle=$(sed -nE 's/.*gradle-([0-9.]+)-bin\.zip.*/\1/p' gradle/wrapper/gradle-wrapper.properties)
built=$(curl -fsS --retry 6 https://services.gradle.org/versions/all | python3 -c "
import json, sys
print(next(v['buildTime'] for v in json.load(sys.stdin) if v['version'] == '$gradle'))")
if [ "$(date -u -d "${built:0:8} ${built:8:2}:${built:10:2}" +%s)" -gt "$limit" ]; then
	echo "✕ Gradle $gradle came out on $built, less than 7 days ago"
	fail=1
fi
if [ "$fail" = 0 ]; then echo "everything in verification-metadata.xml and Gradle $gradle were published at least 7 days ago."; fi
exit "$fail"
