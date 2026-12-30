#!/usr/bin/env bash
# The end-to-end test of @fita-sh/react-native on the iOS simulator (e2e/README.md, "On mobile"): the same test app
# and steps as e2e/react-native.sh, built in Release with the iOS SDK from the swift/ folder (FITA_SWIFT_PATH) and
# the package from js/. It needs a Mac with Xcode and CocoaPods, Node and pnpm.
#
#   e2e/react-native-ios.sh scenario   # builds and installs the app, and runs the steps
#   e2e/react-native-ios.sh crash      # a JavaScript error escapes: the app closes and the error is kept. Fita
#                                      # has to be out of reach (the address goes inside the app): with
#                                      # e2e/fake_fita.py, a file named offline in its folder
#   e2e/react-native-ios.sh reopen     # the app opens again and sends the kept error
#   e2e/react-native-ios.sh launches   # opens the app twenty times, some of them after a crash, and each one has to answer:
#                                      # for the one that doesn't, what every thread of it was doing
#   e2e/react-native-ios.sh starts     # which launches become an app.start, and which don't (the device traces have
#                                      # to be on, sending all of them: e2e/fake_fita.py answers that)
#   e2e/react-native-ios.sh replay     # the session recording: every screen with two secrets and two answers, and the
#                                      # pictures that leave have to be the same (js/e2e/react-native-replay.mjs, which
#                                      # needs Chrome). FITA_SENT is the folder of the e2e/fake_fita.py that is running,
#                                      # and FITA_PICTURES says where the pictures go
#
# The same environment as e2e/react-native.sh: FITA_PUBLIC_KEY, FITA_HOST (http://127.0.0.1:<port>: the simulator
# uses the Mac's network) and FITA_RELEASE, which go into the app when it is built. USE_FRAMEWORKS=dynamic builds
# the app the other way React Native allows (frameworks), as some apps do. The fake shop, which answers
# with the traceparent it got and keeps the result of each step, listens eight ports above. FITA_SIMULATOR
# chooses the device.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
app="$root/js/packages/react-native/e2e"
bundle=sh.fita.scenario.rn

case "${1:-}" in
	scenario | crash | reopen | launches | starts | replay) ;;
	*) echo "usage: e2e/react-native-ios.sh scenario|crash|reopen|launches|starts|replay" >&2; exit 64 ;;
esac
command -v xcrun >/dev/null || { echo "needs Xcode (xcrun)" >&2; exit 69; }
: "${FITA_PUBLIC_KEY:?FITA_PUBLIC_KEY is missing}" "${FITA_HOST:?FITA_HOST is missing}" "${FITA_RELEASE:?FITA_RELEASE is missing}"
port="$(printf '%s' "$FITA_HOST" | sed -nE 's#^http://127\.0\.0\.1:([0-9]+)/?$#\1#p')"
[ -n "$port" ] || { echo "FITA_HOST must be http://127.0.0.1:<port>" >&2; exit 64; }
shop=$((port + 8))

name="${FITA_SIMULATOR:-}"
if [ -z "$name" ]; then
	name=$(xcrun simctl list devices available | sed -nE 's/^ +(iPhone[^(]*[^ (]) \([0-9A-F-]{36}\).*/\1/p' | head -1)
fi
udid=$(xcrun simctl list devices available | grep -F "    $name (" | head -1 | sed -E 's/.*\(([0-9A-F-]{36})\).*/\1/')
[ -n "$udid" ] || { echo "could not find the simulator \"$name\"" >&2; exit 69; }
xcrun simctl bootstatus "$udid" -b >/dev/null

built="$app/ios/build/Build/Products/Release-iphonesimulator/FitaScenario.app"
if [ "$1" = scenario ] || [ ! -d "$built" ]; then
	log=$(mktemp)
	if ! {
		(cd "$root/js" && pnpm install --frozen-lockfile --silent && pnpm --silent --filter @fita-sh/react-native --filter @fita-sh/react-native-replay build) &&
			(cd "$app" && pnpm install --frozen-lockfile --silent) &&
			mkdir -p "$app/generated" &&
			node -e 'process.stdout.write(JSON.stringify({ key: process.env.FITA_PUBLIC_KEY, host: process.env.FITA_HOST, release: process.env.FITA_RELEASE, shop: `http://127.0.0.1:${process.argv[1]}` }) + "\n")' "$shop" >"$app/generated/config.json" &&
			(cd "$app/ios" && FITA_SWIFT_PATH="$root/swift" pod install) &&
			xcodebuild -workspace "$app/ios/FitaScenario.xcworkspace" -scheme FitaScenario -configuration Release \
				-sdk iphonesimulator -destination "id=$udid" -derivedDataPath "$app/ios/build" CODE_SIGNING_ALLOWED=NO build
	} >"$log" 2>&1; then
		grep -E "error:|Error|ERR_" "$log" | head -30 >&2
		tail -40 "$log" >&2
		exit 1
	fi
	# two copies of the Swift package in the app would be two SDKs: the recording would be of the one nobody started
	copies="" replays=""
	while IFS= read -r file; do
		if xcrun nm "$file" 2>/dev/null | grep -E ' [A-TV-Za-tv-z] _\$s4Fita6ClientCMn$' >/dev/null; then copies="$copies ${file#"$built/"}"; fi
		if xcrun nm "$file" 2>/dev/null | grep -E ' [A-TV-Za-tv-z] _\$s10FitaReplay7SessionCMn$' >/dev/null; then replays="$replays ${file#"$built/"}"; fi
	done < <(find "$built" -type f \( -perm -100 -o -name '*.dylib' \))
	if [ "$(wc -w <<<"$copies")" -ne 1 ] || [ "$copies" != "$replays" ]; then
		echo "  ✕ there is one copy of Fita in the app, with the recording (Fita:${copies:- none}; FitaReplay:${replays:- none})" >&2
		exit 1
	fi
	echo "  ✓ there is one copy of Fita in the app, with the recording (in$copies)"
	xcrun simctl uninstall "$udid" "$bundle" >/dev/null 2>&1 || true
	xcrun simctl install "$udid" "$built"
fi

if [ "$1" = replay ]; then
	: "${FITA_SENT:?FITA_SENT is missing (the folder of e2e/fake_fita.py)}"
	pictures="${FITA_PICTURES:-$app/ios/build/replay}"
	touch "$FITA_SENT/replay"
	trap 'rm -f "$FITA_SENT/replay"' EXIT
	# as it is on the first day: nothing kept of the steps before this one
	xcrun simctl uninstall "$udid" "$bundle" >/dev/null 2>&1 || true
	xcrun simctl install "$udid" "$built"
	code=0
	node "$root/js/e2e/react-native-replay.mjs" ios "$udid" "$shop" "$FITA_SENT" "$pictures" || code=1
	# before the app closes, which has the names of the functions
	pid=$(pgrep -f "FitaScenario.app/FitaScenario" | head -1 || true)
	"$root/e2e/ios_hangs.py" "$FITA_SENT" "${pid:-0}" || true
	xcrun simctl terminate "$udid" "$bundle" >/dev/null 2>&1 || true
	echo "the pictures, real and sent: $pictures"
	exit "$code"
fi

# the fake shop: answers with the traceparent it got, and keeps the result each step posts at the end
out=$(mktemp)
node -e '
const [port, out] = process.argv.slice(1);
require("node:http").createServer((req, res) => {
	if (req.url !== "/result" && req.url !== "/span") return res.end(req.headers.traceparent ?? "none");
	let body = "";
	req.on("data", (chunk) => (body += chunk));
	req.on("end", () => { require("node:fs").appendFileSync(out, body + "\n"); res.end("ok"); });
}).listen(Number(port), "127.0.0.1");' "$shop" "$out" &
shop_pid=$!
trap 'kill "$shop_pid" 2>/dev/null || true' EXIT
# on a loaded machine, Node takes longer to start than the app to answer
for _ in $(seq 1 120); do
	if curl -s -o /dev/null "http://127.0.0.1:$shop/"; then break; fi
	sleep 0.5
done

if [ "$1" = starts ]; then
	fail=0
	# simctl may wait forever for an app that is already there: what follows says if it is
	quick() { perl -e 'alarm 40; exec @ARGV' xcrun simctl "$@" >/dev/null || echo "  (simctl $1 did not answer)" >&2; }
	open_app() { quick launch "$@" "$udid" "$bundle"; }
	# the starts since the last call, in one line
	starts() { sleep "${1:-6}"; sed -nE 's/.*"(app\.start [a-z]+)".*/\1/p' "$out" | paste -sd, -; : >"$out"; }
	expect() {
		if [ "$2" = "$3" ]; then echo "  ✓ $1"; else echo "  ✕ $1 (got: ${3:-none})"; fail=1; fi
	}
	open_app --terminate-running-process
	expect "the app opened from zero is one cold start" "app.start cold" "$(starts 15)"
	for n in 2 3 4; do
		open_app --terminate-running-process
		expect "and so is time $n" "app.start cold" "$(starts 12)"
	done
	# another app in front, and back
	quick launch "$udid" com.apple.Preferences; sleep 4; open_app
	expect "back from the background is one warm start" "app.start warm" "$(starts)"
	quick terminate "$udid" "$bundle"; sleep 1
	# what iOS puts in the environment of a process it starts ahead of time
	SIMCTL_CHILD_ActivePrewarm=1 open_app
	expect "a prewarmed process has no cold start" "" "$(starts 15)"
	# back from the background it has a warm one, which only the unit tests see: from here on, simctl no longer answers,
	# whatever the app
	quick terminate "$udid" "$bundle"
	exit "$fail"
fi

# the app is there and said nothing: what each of its threads is doing, and the end of its log
stuck() {
	local pid
	pid=$(pgrep -f "FitaScenario.app/FitaScenario" | head -1 || true)
	echo "  the app's process: ${pid:-none}"
	[ -z "$pid" ] || sample "$pid" 2 -mayDie 2>/dev/null | sed -n '/^Call graph/,/^Total number/p' | cut -c1-200 | head -400
	perl -e 'alarm 40; exec @ARGV' xcrun simctl spawn "$udid" log show --last 3m --style compact \
		--predicate 'process == "FitaScenario"' 2>/dev/null | cut -c1-260 | tail -60 || true
}

if [ "$1" = launches ]; then
	fail=0
	for n in $(seq 1 20); do
		if [ $((n % 5)) = 0 ]; then
			touch "${FITA_SENT:?FITA_SENT is missing (the folder of e2e/fake_fita.py)}/offline"
			xcrun simctl launch --terminate-running-process "$udid" "$bundle" -step crash >/dev/null
			sleep 5
			rm -f "$FITA_SENT/offline"
		fi
		: >"$out"
		from=$SECONDS
		xcrun simctl launch --terminate-running-process "$udid" "$bundle" -step reopen >/dev/null
		opened=$SECONDS
		until grep -qF '"step":"reopen"' "$out" || [ $((SECONDS - opened)) -ge 40 ]; do sleep 0.5; done
		if grep -F '"step":"reopen"' "$out" | grep -qF '"ok":true'; then
			echo "  ✓ launch $n: opened in $((opened - from)) s, answered $((SECONDS - opened)) s later"
		else
			echo "  ✕ launch $n: opened in $((opened - from)) s, and no good answer in $((SECONDS - opened)) s: $(tail -1 "$out")"
			fail=1
			stuck
		fi
	done
	exit "$fail"
fi

# the step: the app reads `-step` through NSUserDefaults (on crash, it closes before writing anything)
xcrun simctl launch --terminate-running-process "$udid" "$bundle" -step "$1" >/dev/null
line=""
for _ in $(seq 1 90); do
	line="$(grep -F "\"step\":\"$1\"" "$out" | tail -1 || true)"
	[ -n "$line" ] && break
	if [ "$1" = crash ]; then sleep 10; break; fi
	sleep 1
done

if [ "$1" = crash ]; then
	# the app closed by itself, and the error stayed on the device
	xcrun simctl terminate "$udid" "$bundle" >/dev/null 2>&1 || true
	data=$(xcrun simctl get_app_container "$udid" "$bundle" data)
	if grep -rqs "unhandled crash $FITA_RELEASE" "$data/Library/Application Support/sh.fita.react-native"; then
		echo "  ✓ the error was kept on the device"
		exit 0
	fi
	echo "  ✕ the error was not kept in $data/Library/Application Support/sh.fita.react-native" >&2
	exit 1
fi
[ -n "$line" ] || stuck >&2
xcrun simctl terminate "$udid" "$bundle" >/dev/null 2>&1 || true
[ -n "$line" ] || { echo "  ✕ the app did not finish step $1 in 90 s" >&2; exit 1; }
node -e 'const r = JSON.parse(process.argv[1]); for (const l of r.lines) console.log(`  ${l}`); process.exit(r.ok ? 0 : 1)' "$line"
