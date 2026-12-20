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
	scenario | crash | reopen) ;;
	*) echo "usage: e2e/react-native-ios.sh scenario|crash|reopen" >&2; exit 64 ;;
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
		(cd "$root/js" && pnpm install --frozen-lockfile --silent && pnpm --silent --filter @fita-sh/react-native build) &&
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
	xcrun simctl uninstall "$udid" "$bundle" >/dev/null 2>&1 || true
	xcrun simctl install "$udid" "$built"
fi

# the fake shop: answers with the traceparent it got, and keeps the result each step posts at the end
out=$(mktemp)
node -e '
const [port, out] = process.argv.slice(1);
require("node:http").createServer((req, res) => {
	if (req.url !== "/result") return res.end(req.headers.traceparent ?? "none");
	let body = "";
	req.on("data", (chunk) => (body += chunk));
	req.on("end", () => { require("node:fs").appendFileSync(out, body + "\n"); res.end("ok"); });
}).listen(Number(port), "127.0.0.1");' "$shop" "$out" &
shop_pid=$!
trap 'kill "$shop_pid" 2>/dev/null || true' EXIT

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
xcrun simctl terminate "$udid" "$bundle" >/dev/null 2>&1 || true
[ -n "$line" ] || { echo "  ✕ the app did not finish step $1 in 90 s" >&2; exit 1; }
node -e 'const r = JSON.parse(process.argv[1]); for (const l of r.lines) console.log(`  ${l}`); process.exit(r.ok ? 0 : 1)' "$line"
