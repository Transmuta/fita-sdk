#!/usr/bin/env bash
# The newest version of an app library that has passed the 7-day quarantine, within the POM's range (stable ones
# only), by the date Maven Central or Google's repository received the POM. CI tests the integrations against
# it, besides the minimum of the range (the one in gradle.properties).
#
#   scripts/newest.sh okhttp    # com.squareup.okhttp3:okhttp
#   scripts/newest.sh timber    # com.jakewharton.timber:timber
#   scripts/newest.sh fragment    # androidx.fragment:fragment
#   scripts/newest.sh navigation  # androidx.navigation:navigation-runtime
#   scripts/newest.sh compose     # androidx.compose.ui:ui
set -euo pipefail
case "${1:-}" in
okhttp) base=https://repo1.maven.org/maven2/com/squareup/okhttp3/okhttp; name=okhttp; major=[1-5] ;;
timber) base=https://repo1.maven.org/maven2/com/jakewharton/timber/timber; name=timber; major=[1-5] ;;
fragment) base=https://dl.google.com/dl/android/maven2/androidx/fragment/fragment; name=fragment; major=1 ;;
navigation) base=https://dl.google.com/dl/android/maven2/androidx/navigation/navigation-runtime; name=navigation-runtime; major=2 ;;
compose) base=https://dl.google.com/dl/android/maven2/androidx/compose/ui/ui-android; name=ui-android; major=1 ;;
*) echo "usage: scripts/newest.sh okhttp|timber|fragment|navigation|compose" >&2; exit 64 ;;
esac
limit=$(date -u -d '7 days ago' +%s)
for ver in $(curl -fsS --retry 6 "$base/maven-metadata.xml" | sed -nE "s/.*<version>($major\.[0-9]+\.[0-9]+)<\/version>.*/\1/p" | sort -rV); do
	when=$(curl -fsSI --retry 6 "$base/$ver/$name-$ver.pom" | tr -d '\r' | sed -n 's/^[Ll]ast-[Mm]odified: //p')
	if [ -n "$when" ] && [ "$(date -u -d "$when" +%s)" -le "$limit" ]; then
		echo "$ver"
		exit 0
	fi
done
echo "no version has passed the quarantine" >&2
exit 1
