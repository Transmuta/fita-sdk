#!/usr/bin/env bash
# Downloads the official Flutter (Google's archive) at a given version and checks it against the hash published in
# Flutter's own list of releases, which is pinned here (what counts is the hash here, not what comes from the
# network). Used by CI; on a developer's machine, Flutter comes through asdf (flutter/.tool-versions).
#
#   scripts/flutter.sh 3.50.2 <folder>     # Flutter in <folder>/flutter
set -euo pipefail

version="${1:?the Flutter version}"
into="${2:?the folder}"
case "$version" in
	# the floor (pubspec.yaml) and the newest one past the 7-day quarantine (.tool-versions)
	3.44.0) sha=e1ec95e6c550458a34de93580cb85dac24da0e9bedb9bb42811f050ac5a0c7d5 ;;
	3.50.2) sha=7a625ddf6a3370342e36e9a8b81092150f02455457ba81a17286e1ad0fd71462 ;;
	*) echo "the hash of Flutter $version is not here: check it in releases_linux.json and add it" >&2; exit 64 ;;
esac
mkdir -p "$into"
archive="$into/flutter_linux_$version-stable.tar.xz"
curl -fsSL --retry 3 -o "$archive" "https://storage.googleapis.com/flutter_infra_release/releases/stable/linux/flutter_linux_$version-stable.tar.xz"
echo "$sha  $archive" | sha256sum -c - >/dev/null
tar -xJf "$archive" -C "$into"
rm -f "$archive"
# Flutter's git complains about a different owner inside a container
git config --global --add safe.directory "$into/flutter" 2>/dev/null || true
"$into/flutter/bin/flutter" --disable-analytics >/dev/null 2>&1 || true
"$into/flutter/bin/flutter" --version
