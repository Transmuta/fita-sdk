#!/usr/bin/env bash
# The end-to-end scenario on the iOS simulator (e2e/IOS.md), for anyone with a Mac and Xcode: the same three steps as
# e2e/ios.sh (scenario, crash, reopen) and the same environment (FITA_PUBLIC_KEY, FITA_HOST, FITA_RELEASE), but with
# the real UIKit. The test app (swift/e2e, target FitaE2EApp) is built for the simulator, wrapped in an .app and
# installed with xcrun simctl. The `checkout` screen is a UIViewController the SDK catches by itself, and the error
# that escapes is a real NSException.
#
# Two more steps prove the device traces, against the stand-in for Fita (e2e/fake_fita.py), which asks for all of them:
#
#   traces    the app's start, a UIKit screen that takes 300 ms, a SwiftUI one and four requests, one of them `async`, and nothing
#             else (then swift/scripts/check-traces.py, for the times and the ids)
#   starts    which launches become a cold or a warm start, and which don't
#
# And one proves the session recording, against the same stand-in, with `replay` in its folder:
#
#   replay    screens with a secret in every kind of view, opened with two secrets (then swift/scripts/check-replay.py, which
#             compares what arrived with how the screens really looked, in swift/e2e/simulator/replay)
#
#   FITA_SIMULATOR="iPhone 17"   the device (default: the first iPhone available)
#
# The address of the test Fita can be 127.0.0.1: the simulator uses the Mac's network.
set -euo pipefail
cd "$(dirname "$0")/../swift/e2e"
export FITA_SWIFT_LOCAL=1
BUNDLE=sh.fita.e2e

case "${1:-}" in
	scenario | crash | reopen | traces | starts | replay) ;;
	*) echo "usage: e2e/ios-simulator.sh scenario|crash|reopen|traces|starts|replay" >&2; exit 64 ;;
esac
command -v xcrun >/dev/null || { echo "needs Xcode (xcrun)" >&2; exit 69; }
: "${FITA_PUBLIC_KEY:?FITA_PUBLIC_KEY is missing}" "${FITA_HOST:?FITA_HOST is missing}" "${FITA_RELEASE:?FITA_RELEASE is missing}"

# the device, booted
name="${FITA_SIMULATOR:-}"
if [ -z "$name" ]; then
	name=$(xcrun simctl list devices available | sed -nE 's/^ +(iPhone[^(]*[^ (]) \([0-9A-F-]{36}\).*/\1/p' | head -1)
fi
udid=$(xcrun simctl list devices available | grep -F "    $name (" | head -1 | sed -E 's/.*\(([0-9A-F-]{36})\).*/\1/')
[ -n "$udid" ] || { echo "could not find the simulator \"$name\" (xcrun simctl list devices available)" >&2; exit 69; }
xcrun simctl bootstatus "$udid" -b >/dev/null

# the app, built for this machine's simulator (arm64 on Apple Silicon, x86_64 on Intel)
if [ "$1" = scenario ] || [ ! -d simulator/FitaE2E.app ]; then
	triple="$(uname -m)-apple-ios15.0-simulator"
	sdk=$(xcrun --sdk iphonesimulator --show-sdk-path)
	log=$(mktemp)
	if ! swift build -c release --product FitaE2EApp --triple "$triple" --sdk "$sdk" >"$log" 2>&1; then
		cat "$log" >&2
		exit 1
	fi
	bin=$(swift build -c release --product FitaE2EApp --triple "$triple" --sdk "$sdk" --show-bin-path 2>/dev/null)
	app=simulator/FitaE2E.app
	rm -rf "$app"
	mkdir -p "$app"
	cp "$bin/FitaE2EApp" "$app/FitaE2EApp"
	cat >"$app/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleIdentifier</key><string>$BUNDLE</string>
	<key>CFBundleExecutable</key><string>FitaE2EApp</string>
	<key>CFBundleName</key><string>Fita E2E</string>
	<key>CFBundlePackageType</key><string>APPL</string>
	<key>CFBundleShortVersionString</key><string>0.1.0</string>
	<key>CFBundleVersion</key><string>1</string>
	<key>CFBundleSupportedPlatforms</key><array><string>iPhoneSimulator</string></array>
	<key>LSRequiresIPhoneOS</key><true/>
	<key>MinimumOSVersion</key><string>15.0</string>
	<key>UIDeviceFamily</key><array><integer>1</integer><integer>2</integer></array>
	<key>UILaunchScreen</key><dict/>
	<key>NSAppTransportSecurity</key><dict><key>NSAllowsLocalNetworking</key><true/></dict>
</dict>
</plist>
PLIST
	codesign --force --sign - "$app" >/dev/null 2>&1
	xcrun simctl uninstall "$udid" "$BUNDLE" >/dev/null 2>&1 || true
	xcrun simctl install "$udid" "$app"
fi

# the environment of the app (simctl removes the SIMCTL_CHILD_ prefix)
export SIMCTL_CHILD_FITA_PUBLIC_KEY="$FITA_PUBLIC_KEY" SIMCTL_CHILD_FITA_HOST="$FITA_HOST"
export SIMCTL_CHILD_FITA_RELEASE="$FITA_RELEASE" SIMCTL_CHILD_FITA_E2E_COMMAND="$1"

if [ "$1" = starts ]; then
	fail=0
	file="$(xcrun simctl get_app_container "$udid" "$BUNDLE" data)/Library/Caches/fita-starts.txt"
	# simctl may wait forever for an app that is already there: what follows says if it is
	quick() { perl -e 'alarm 40; exec @ARGV' xcrun simctl "$@" >/dev/null || echo "  (simctl $1 did not answer)" >&2; }
	open_app() { quick launch "$@" "$udid" "$BUNDLE"; }
	leave() { quick launch "$udid" com.apple.Preferences; sleep 4; }
	# the starts since the last call, in one line
	starts() { sleep "${1:-6}"; [ ! -f "$file" ] || paste -sd, - <"$file"; rm -f "$file"; }
	expect() {
		if [ "$2" = "$3" ]; then echo "  ✓ $1"; else echo "  ✕ $1 (got: ${3:-none})"; fail=1; fi
	}
	rm -f "$file"
	open_app --terminate-running-process
	expect "the app opened from zero is one cold start" "app.start cold" "$(starts 15)"
	leave; open_app
	expect "back from the background is one warm start" "app.start warm" "$(starts)"
	quick terminate "$udid" "$BUNDLE"; sleep 1
	# what iOS puts in the environment of a process it starts ahead of time
	SIMCTL_CHILD_ActivePrewarm=1 open_app
	expect "a prewarmed process has no cold start" "" "$(starts 15)"
	# back from the background it has a warm one, which only the unit tests see: from here on, simctl no longer answers,
	# whatever the app
	quick terminate "$udid" "$BUNDLE"
	exit "$fail"
fi

# the step
out=$(mktemp)
trap 'rm -f "$out"' EXIT
xcrun simctl launch --console-pty --terminate-running-process "$udid" "$BUNDLE" >"$out" 2>&1 || true
cat "$out"

if [ "$1" = crash ]; then
	# the app died by the exception, and the crash was kept on the device
	data=$(xcrun simctl get_app_container "$udid" "$BUNDLE" data)
	if [ -s "$data/Library/Caches/sh.fita/crash/exception.json" ]; then exit 0; fi
	echo "the crash was not kept in $data/Library/Caches/sh.fita/crash" >&2
	exit 1
fi
if [ "$1" = replay ]; then
	rm -rf simulator/replay
	cp -R "$(xcrun simctl get_app_container "$udid" "$BUNDLE" data)/Library/Caches/fita-replay" simulator/replay
fi
code=$(sed -nE 's/.*FITA_E2E_RESULT ([0-9]+).*/\1/p' "$out" | tail -1)
[ -n "$code" ] || { echo "the app did not say the result" >&2; exit 1; }
exit "$code"
