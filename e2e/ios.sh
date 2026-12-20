#!/usr/bin/env bash
# The end-to-end scenario on iOS (e2e/README.md, "On mobile"), with the SDK's real core in a Swift executable
# (swift/e2e, target FitaE2E), which runs on Linux and on a Mac. The screen comes in through the screen call (there
# is no UIViewController here), and the error that escapes goes down the path the Objective-C hook uses on iOS,
# followed by the abort() with which the app dies. The same scenario on the simulator, with the real UIKit, is
# e2e/ios-simulator.sh (e2e/IOS.md).
#
# The SDK's folder on the "device" (swift/e2e/.data) is the same in the three steps: `scenario` starts from zero,
# `crash` leaves the crash kept in it and `reopen` sends it.
#
# On a Mac, `SDK_IOS_SIMULATOR=1` swaps the executable for the simulator (e2e/ios-simulator.sh).
set -euo pipefail
if [ "${SDK_IOS_SIMULATOR:-}" = 1 ]; then exec "$(dirname "$0")/ios-simulator.sh" "$@"; fi
cd "$(dirname "$0")/../swift/e2e"
export FITA_SWIFT_LOCAL=1
export FITA_E2E_DIR="$PWD/.data"

case "${1:-}" in
	scenario | crash | reopen) ;;
	*) echo "usage: e2e/ios.sh scenario|crash|reopen" >&2; exit 64 ;;
esac

command -v swift >/dev/null || { echo "needs Swift in the PATH (the version in swift/.tool-versions)" >&2; exit 69; }
log=$(mktemp)
trap 'rm -f "$log"' EXIT
if ! swift build -c release --product FitaE2E >"$log" 2>&1; then
	cat "$log" >&2
	exit 1
fi
bin="$(swift build -c release --product FitaE2E --show-bin-path 2>/dev/null)/FitaE2E"
if [ "$1" != crash ]; then exec "$bin" "$1"; fi
# crash: the app has to go down as it would without the SDK (the abort, 134), and only then did the step work;
# reopen checks that the crash was kept and was sent
set +e
"$bin" crash
code=$?
set -e
if [ "$code" -ne 134 ]; then
	echo "the app should have gone down with the abort (134), and exited with $code" >&2
	exit 1
fi
