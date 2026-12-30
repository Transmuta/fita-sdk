#!/usr/bin/env bash
# The end-to-end test of the Flutter SDK on the iOS simulator (e2e/README.md, "On mobile"): the same test app and
# steps as e2e/flutter.sh, with the iOS part of fita_sh (Fita's iOS SDK, for crashes). It needs a Mac with Xcode and
# the Flutter in flutter/.tool-versions. The app's iOS folder is generated the first time (flutter create), with
# ios_runner/AppDelegate.swift in place of the template's.
#
#   e2e/flutter-ios.sh scenario   # builds and installs the app, and runs the steps
#   e2e/flutter-ios.sh crash      # a Dart error escapes unhandled, and then the iOS part crashes (NSException).
#                                 # The errors are not sent: give it a FITA_HOST nobody answers on
#   e2e/flutter-ios.sh reopen     # the app opens again and sends the two errors it kept
#   e2e/flutter-ios.sh starts     # which launches become an app.start, and which don't (the device traces have to be on
#                                 # in the Fita that answers, at 100%)
#
# The same environment as e2e/flutter.sh: FITA_PUBLIC_KEY, FITA_HOST and FITA_RELEASE. FITA_SIMULATOR chooses the
# device (default: the first iPhone available). The simulator uses the Mac's network: 127.0.0.1 is the Mac.
set -euo pipefail
cd "$(dirname "$0")/../flutter/e2e"
flutter="${FLUTTER:-flutter}"

case "${1:-}" in
	scenario | crash | reopen | starts) ;;
	*) echo "usage: e2e/flutter-ios.sh scenario|crash|reopen|starts" >&2; exit 64 ;;
esac
command -v xcrun >/dev/null || { echo "needs Xcode (xcrun)" >&2; exit 69; }
: "${FITA_PUBLIC_KEY:?FITA_PUBLIC_KEY is missing}" "${FITA_HOST:?FITA_HOST is missing}" "${FITA_RELEASE:?FITA_RELEASE is missing}"

name="${FITA_SIMULATOR:-}"
if [ -z "$name" ]; then
	name=$(xcrun simctl list devices available | sed -nE 's/^ +(iPhone[^(]*[^ (]) \([0-9A-F-]{36}\).*/\1/p' | head -1)
fi
udid=$(xcrun simctl list devices available | grep -F "    $name (" | head -1 | sed -E 's/.*\(([0-9A-F-]{36})\).*/\1/')
[ -n "$udid" ] || { echo "could not find the simulator \"$name\"" >&2; exit 69; }
xcrun simctl bootstatus "$udid" -b >/dev/null

app=build/ios/iphonesimulator/Runner.app
if [ "$1" = scenario ] || [ ! -d "$app" ]; then
	if [ ! -d ios ]; then
		"$flutter" create --platforms ios --org sh.fita --project-name fita_scenario . >/dev/null
	fi
	cp ios_runner/AppDelegate.swift ios/Runner/AppDelegate.swift
	plist=ios/Runner/Info.plist
	# the window is the AppDelegate's, with the engine that receives the step: no storyboard and no scenes
	for key in UIMainStoryboardFile UIApplicationSceneManifest NSAppTransportSecurity; do
		/usr/libexec/PlistBuddy -c "Delete :$key" "$plist" 2>/dev/null || true
	done
	/usr/libexec/PlistBuddy -c 'Add :NSAppTransportSecurity:NSAllowsLocalNetworking bool true' "$plist"
	log=$(mktemp)
	# on the simulator, Flutter only runs Debug
	if ! { "$flutter" pub get && "$flutter" build ios --simulator --debug; } >"$log" 2>&1; then
		tail -60 "$log" >&2
		exit 1
	fi
	bundle=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Info.plist")
	xcrun simctl uninstall "$udid" "$bundle" >/dev/null 2>&1 || true
	xcrun simctl install "$udid" "$app"
fi
bundle=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Info.plist")

if [ "$1" = starts ]; then
	fail=0
	out=$(mktemp)
	# opens it from zero, with what it writes in $out; it stays open
	open_app() {
		: >"$out"
		SIMCTL_CHILD_FITA_E2E_KEY="$FITA_PUBLIC_KEY" SIMCTL_CHILD_FITA_E2E_HOST="$FITA_HOST" \
			SIMCTL_CHILD_FITA_E2E_RELEASE="$FITA_RELEASE" \
			xcrun simctl launch --console-pty --terminate-running-process "$udid" "$bundle" >>"$out" 2>&1 &
	}
	# another app in front, and back
	leave_and_return() {
		: >"$out"
		xcrun simctl launch "$udid" com.apple.Preferences >/dev/null; sleep 4
		xcrun simctl launch "$udid" "$bundle" >/dev/null
	}
	starts() { sleep "$1"; tr -d '\r' <"$out" | sed -nE 's/^FITA_SPAN (app\.start [a-z]+)$/\1/p' | paste -sd, -; }
	expect() {
		if [ "$2" = "$3" ]; then echo "  ✓ $1"; else echo "  ✕ $1 (got: ${3:-none})"; fail=1; fi
	}
	open_app
	expect "the app opened from zero is one cold start" "app.start cold" "$(starts 20)"
	leave_and_return
	expect "back from the background is one warm start" "app.start warm" "$(starts 6)"
	export SIMCTL_CHILD_FITA_E2E_NATIVE=1
	open_app
	expect "a native screen, with Flutter 3 s later, has no start" "" "$(starts 20)"
	leave_and_return
	expect "and, back from the background, it has a warm one" "app.start warm" "$(starts 6)"
	unset SIMCTL_CHILD_FITA_E2E_NATIVE
	# what iOS puts in the environment of a process it starts ahead of time. The last one: from here on, simctl no longer
	# answers, whatever the app
	export SIMCTL_CHILD_ActivePrewarm=1
	open_app
	expect "a prewarmed process has no cold start" "" "$(starts 20)"
	perl -e 'alarm 40; exec @ARGV' xcrun simctl terminate "$udid" "$bundle" >/dev/null 2>&1 || true
	exit "$fail"
fi

# the step: the app writes FITA_E2E_END when it is done, and stays open (on crash, it goes down right after)
out=$(mktemp)
SIMCTL_CHILD_FITA_E2E_STEP="$1" SIMCTL_CHILD_FITA_E2E_KEY="$FITA_PUBLIC_KEY" SIMCTL_CHILD_FITA_E2E_HOST="$FITA_HOST" \
	SIMCTL_CHILD_FITA_E2E_RELEASE="$FITA_RELEASE" \
	xcrun simctl launch --console-pty --terminate-running-process "$udid" "$bundle" >"$out" 2>&1 &
launched=$!
for _ in $(seq 1 180); do
	grep -q '^FITA_E2E_END ' "$out" && break
	kill -0 "$launched" 2>/dev/null || break
	sleep 1
done
if [ "$1" = crash ]; then
	# the NSException takes the app down by itself
	for _ in $(seq 1 30); do kill -0 "$launched" 2>/dev/null || break; sleep 1; done
fi
xcrun simctl terminate "$udid" "$bundle" >/dev/null 2>&1 || true
wait "$launched" 2>/dev/null || true
tr -d '\r' <"$out" | grep -E '^FITA_E2E|Unhandled Exception|Terminating app' | sed 's/^FITA_E2E //' || true
if ! grep -q '^FITA_E2E_END ok' <(tr -d '\r' <"$out"); then
	echo "the step $1 did not end with ok; what the app wrote:" >&2
	tr -d '\r' <"$out" | tail -60 >&2
	exit 1
fi
if [ "$1" = crash ]; then
	data=$(xcrun simctl get_app_container "$udid" "$bundle" data)
	grep -qs "native crash $FITA_RELEASE" "$data"/Library/Caches/sh.fita/crash/*.json ||
		{ echo "the crash of the iOS part was not kept in $data/Library/Caches/sh.fita/crash" >&2; exit 1; }
fi
