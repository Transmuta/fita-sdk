#!/usr/bin/env bash
# React Native and Flutter carry the Android and iOS SDKs inside. If they go out first, the app of whoever
# installs them does not compile: this checks that the versions they ask for are already published.
#
#   scripts/publish/requires.sh react-native|flutter
set -euo pipefail

cd "$(dirname "$0")/../.."
case "$1" in
react-native)
	android="$(grep -oE 'sh\.fita:fita-android:[0-9.]+' js/packages/react-native/android/build.gradle | cut -d: -f3)"
	swift="$(grep -oE 'minimumVersion: "[0-9.]+"' js/packages/react-native/FitaReactNative.podspec | cut -d'"' -f2)"
	;;
flutter)
	android="$(grep -oE 'sh\.fita:fita-android:[0-9.]+' flutter/fita_sh/android/build.gradle.kts | cut -d: -f3)"
	swift="$(grep -oE 'fita-swift\.git", from: "[0-9.]+"' flutter/fita_sh/ios/fita_sh/Package.swift | cut -d'"' -f3)"
	;;
*)
	echo "unknown package: $1 (expected react-native or flutter)" >&2
	exit 1
	;;
esac
[ -n "$android" ] && [ -n "$swift" ] || { echo "could not find the versions $1 asks for" >&2; exit 1; }
if [ "${2:-}" = --show ]; then
	echo "fita-android $android, fita-swift $swift"
	exit
fi
curl -fsSI -o /dev/null "https://repo1.maven.org/maven2/sh/fita/fita-android/$android/fita-android-$android.pom" ||
	{ echo "::error::publish sh.fita:fita-android $android first (Maven Central)"; exit 1; }
git ls-remote --exit-code --tags https://github.com/Transmuta/fita-swift.git "refs/tags/$swift" >/dev/null ||
	{ echo "::error::publish fita-swift $swift first"; exit 1; }
if [ "$1" = react-native ]; then
	replay="$(grep -oE 'sh\.fita:fita-android-replay:[0-9.]+' js/packages/react-native-replay/android/build.gradle | cut -d: -f3)"
	curl -fsSI -o /dev/null "https://repo1.maven.org/maven2/sh/fita/fita-android-replay/$replay/fita-android-replay-$replay.pom" ||
		{ echo "::error::publish sh.fita:fita-android-replay $replay first (Maven Central)"; exit 1; }
	# both podspecs ask for the same Swift package, and CocoaPods only keeps what the first one says
	[ "$(grep -oE 'minimumVersion: "[0-9.]+"' js/packages/react-native-replay/FitaReactNativeReplay.podspec | cut -d'"' -f2)" = "$swift" ] ||
		{ echo "::error::the two podspecs ask for different versions of fita-swift"; exit 1; }
	# the recording is a product of the package only from the version after 0.1.0 on
	curl -fsS "https://raw.githubusercontent.com/Transmuta/fita-swift/$swift/Package.swift" | grep '"FitaReplay"' >/dev/null ||
		{ echo "::error::fita-swift $swift has no FitaReplay: raise minimumVersion in the two podspecs"; exit 1; }
fi
echo "published: fita-android $android and fita-swift $swift"
