#!/usr/bin/env bash
# The session recording on the iOS simulator, with the test app that e2e/flutter-ios.sh leaves built and installed: run its
# `scenario` step first, on a Mac. A stand-in for Fita runs inside the app, so nothing else is needed. It is the same
# proof as `e2e/flutter.sh replay` on Android: each screen with two different secrets, and the pictures that left are the
# same, down to the point.
#
#   e2e/flutter-ios.sh scenario && flutter/scripts/replay-ios.sh
#
# FITA_KEEP is a folder for the pictures, real and sent. FITA_SIMULATOR chooses the device, as in e2e/flutter-ios.sh.
# The simulator only runs Debug and has the Mac's processor: what it weighs there says nothing of a phone.
set -euo pipefail
cd "$(dirname "$0")/../e2e"
command -v xcrun >/dev/null || { echo "needs Xcode (xcrun)" >&2; exit 69; }
app=build/ios/iphonesimulator/Runner.app
[ -d "$app" ] || { echo "the app is not built: run e2e/flutter-ios.sh scenario first" >&2; exit 66; }

name="${FITA_SIMULATOR:-}"
if [ -z "$name" ]; then
	name=$(xcrun simctl list devices available | sed -nE 's/^ +(iPhone[^(]*[^ (]) \([0-9A-F-]{36}\).*/\1/p' | head -1)
fi
udid=$(xcrun simctl list devices available | grep -F "    $name (" | head -1 | sed -E 's/.*\(([0-9A-F-]{36})\).*/\1/')
[ -n "$udid" ] || { echo "could not find the simulator \"$name\"" >&2; exit 69; }
# with the Mac's keyboard connected, the simulator does not show its own, and the scenario looks for it
xcrun simctl shutdown "$udid" >/dev/null 2>&1 || true
defaults write com.apple.iphonesimulator ConnectHardwareKeyboard -bool false
xcrun simctl bootstatus "$udid" -b >/dev/null

bundle=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Info.plist")
xcrun simctl uninstall "$udid" "$bundle" >/dev/null 2>&1 || true
xcrun simctl install "$udid" "$app"
# For minutes after it turns on, the simulator takes every core. The recording gives way to whatever else runs, so there
# would be no pictures: wait until a third of the Mac is free, three times in a row.
calm=0
for n in $(seq 1 20); do
	idle=$(top -l 2 -n 0 -s 2 | sed -nE 's/^CPU usage:.* ([0-9]+)(\.[0-9]+)?% idle.*/\1/p' | tail -1)
	if [ "${idle:-0}" -ge 33 ]; then calm=$((calm + 1)); else calm=0; fi
	[ "$n" = 1 ] && echo "just after the simulator turned on, ${idle:-?}% of the Mac is free"
	[ "$calm" -ge 3 ] && break
	sleep 2
done
top -l 2 -n 14 -o cpu -s 3 -stats pid,command,cpu,time | tail -15
echo "started with ${idle:-?}% of the Mac free, after $n looks"
out=$(mktemp)
SIMCTL_CHILD_FITA_E2E_STEP=replay SIMCTL_CHILD_FITA_E2E_KEY=fita_br_pub_test1234567890 \
	SIMCTL_CHILD_FITA_E2E_HOST=http://127.0.0.1:9 SIMCTL_CHILD_FITA_E2E_RELEASE=1 \
	xcrun simctl launch --console-pty --terminate-running-process "$udid" "$bundle" >"$out" 2>&1 &
launched=$!
for _ in $(seq 1 600); do
	grep -q '^FITA_E2E_END ' "$out" && break
	kill -0 "$launched" 2>/dev/null || break
	sleep 1
done
if [ -n "${FITA_KEEP:-}" ]; then
	mkdir -p "$FITA_KEEP"
	cp "$(xcrun simctl get_app_container "$udid" "$bundle" data)"/Documents/replay/*.png "$FITA_KEEP/" || true
fi
xcrun simctl terminate "$udid" "$bundle" >/dev/null 2>&1 || true
wait "$launched" 2>/dev/null || true
tr -d '\r' <"$out" | sed -n 's/^FITA_E2E //p'
tr -d '\r' <"$out" | grep FITA_PACE | sed 's/^/pace: /' | head -1500 || true
if ! grep -q '^FITA_E2E_END ok' <(tr -d '\r' <"$out"); then
	echo "the recording did not end with ok; what the app wrote:" >&2
	tr -d '\r' <"$out" | tail -60 >&2
	exit 1
fi
