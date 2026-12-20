#!/usr/bin/env bash
# The end-to-end test of @fita-sh/react-native (e2e/README.md, "On mobile"), on a real Android emulator.
#
#   e2e/react-native.sh scenario   # the steps of the scenario, with the public key
#   e2e/react-native.sh crash      # a JavaScript error escapes, offline: the app closes and the error is stored
#   e2e/react-native.sh reopen     # the app opens again, online, and sends the stored error
#   e2e/react-native.sh symbols    # sends the JavaScript source map of the built app (the Gradle task that calls
#                                  # dist/symbols.js), with the secret key in FITA_KEY
#
# Only the environment: FITA_PUBLIC_KEY, FITA_HOST (the test Fita on this machine, http://127.0.0.1:<port>)
# and FITA_RELEASE. The test app (js/packages/react-native/e2e) is a real React Native app, built in release
# (the JavaScript embedded in the APK, compiled by Hermes, without Metro) with the package coming in through
# autolinking, as in a customer's app. The key, the host and the run go into its index.js before building
# (generated/config.json); the step arrives through the Intent, and the app writes FITA_E2E to the device log.
#
# The emulator is the same as e2e/android.sh's (the AVD fita-sdk-e2e, on console port 5580; change it with
# FITA_ANDROID_SERIAL=emulator-<port>): if it is not running, it starts without a window; this script never
# turns it off. Fita's port reaches the emulator through adb reverse.
#
# It needs the Android SDK (ANDROID_HOME, default ~/Android/Sdk) with platform-tools, emulator, the NDK and the
# CMake React Native asks for (Gradle says which), the JDK from android/.tool-versions, Node and pnpm. On a
# Mac, the steps for the iOS simulator are in e2e/IOS.md ("React Native").
set -euo pipefail

cmd="${1:-}"
root="$(cd "$(dirname "$0")/.." && pwd)"
pkgdir="$root/js/packages/react-native"
app="$pkgdir/e2e"
sdk="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$HOME/Android/Sdk}}"
adb="$sdk/platform-tools/adb"
serial="${FITA_ANDROID_SERIAL:-emulator-5580}"
avd="${FITA_ANDROID_AVD:-fita-sdk-e2e}"
image="system-images;android-37.0;default;x86_64"
pkg=sh.fita.scenario.rn
apk="$app/android/app/build/outputs/apk/release/app-release.apk"

if [ -z "${JAVA_HOME:-}" ] && command -v asdf >/dev/null; then
	JAVA_HOME="$(cd "$root/android" && asdf where java "$(awk '$1 == "java" {print $2}' .tool-versions)")"
	export JAVA_HOME
fi
export ANDROID_HOME="$sdk"

a() { "$adb" -s "$serial" "$@"; }

# the test's emulator: starts without a window if it is not running (the same way as e2e/android.sh)
boot() {
	if [ "$(a get-state 2>/dev/null || true)" = device ] && [ "$(a shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" = 1 ]; then
		return
	fi
	if [ ! -d "$HOME/.android/avd/$avd.avd" ]; then
		echo no | "$sdk/cmdline-tools/latest/bin/avdmanager" create avd -n "$avd" -k "$image" -d pixel_6 >/dev/null
	fi
	local log
	log="$(mktemp -t fita-emulator-XXXXXX.log)"
	echo "the emulator $avd is starting without a window ($serial; log in $log)"
	nohup "$sdk/emulator/emulator" -avd "$avd" -port "${serial#emulator-}" -no-window -no-audio -no-boot-anim \
		-no-snapshot -gpu swiftshader_indirect >"$log" 2>&1 &
	for _ in $(seq 1 360); do
		if [ "$(a shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" = 1 ]; then
			for s in window_animation_scale transition_animation_scale animator_duration_scale; do
				a shell settings put global "$s" 0 >/dev/null
			done
			return
		fi
		sleep 2
	done
	echo "the emulator did not start in 12 min: see $log" >&2
	exit 1
}

# the test Fita's port, which the emulator reaches on its own 127.0.0.1 through adb reverse
port() {
	local p
	p="$(printf '%s' "${FITA_HOST:-}" | sed -nE 's#^http://(127\.0\.0\.1|localhost):([0-9]+)/?$#\2#p')"
	if [ -z "$p" ]; then
		echo "FITA_HOST must be http://127.0.0.1:<port> (the test Fita on this machine)" >&2
		exit 64
	fi
	echo "$p"
}

# the fake shop, eight ports above the test Fita: answers with the traceparent it got
shop_port() { echo "$(($(port) + 8))"; }
shop() {
	node -e 'require("node:http").createServer((req, res) => res.end(req.headers.traceparent ?? "none")).listen(Number(process.argv[1]), "127.0.0.1")' "$1" >/dev/null 2>&1 &
	shop_pid=$!
	trap 'kill "$shop_pid" 2>/dev/null || true' EXIT
	a reverse "tcp:$1" "tcp:$1" >/dev/null
}

# what the app carries in index.js: the public key, the host and the run (as JSON, through Node)
config() {
	node -e 'process.stdout.write(JSON.stringify({ key: process.env.FITA_PUBLIC_KEY ?? "", host: process.env.FITA_HOST ?? "", release: process.env.FITA_RELEASE ?? "", shop: `http://127.0.0.1:${process.argv[1]}` }) + "\n")' "$(shop_port)"
}

# builds the app as a customer would: the built package, the Android SDK in a local repository (until it is on
# Maven Central), the app's dependencies from the lockfile (with the quarantine) and the release APK
build() {
	(cd "$root/js" && pnpm install --frozen-lockfile --silent && pnpm --silent --filter @fita-sh/react-native build >/dev/null)
	(cd "$root/android" && ./gradlew --console=plain -q :fita-android:publishToMavenLocal -Dmaven.repo.local="$root/android/build/m2")
	(cd "$app" && pnpm install --frozen-lockfile --silent)
	mkdir -p "$app/generated"
	config >"$app/generated/config.json"
	# the JavaScript bundle is always built again: Gradle only looks at the app's .js files, and not at the
	# package (in node_modules) nor at generated/config.json
	(cd "$app/android" && FITA_ANDROID_REPO="$root/android/build/m2" ./gradlew --console=plain -q \
		:app:createBundleReleaseJsAndAssets --rerun :app:assembleRelease)
	a install -r "$apk" >/dev/null
	config >"$app/generated/installed.json"
}

# is the installed app the one from this run? (the key, the host and the run go inside the APK)
current() {
	a shell pm path "$pkg" 2>/dev/null | grep -q '^package:' && [ -f "$app/generated/installed.json" ] &&
		[ "$(cat "$app/generated/installed.json")" = "$(config)" ]
}

# opens the app from zero at the given step
launch() {
	a shell am force-stop "$pkg"
	a logcat -c
	a shell am start -W -n "$pkg/.MainActivity" --es step "$1" >/dev/null
}

# waits for the step's FITA_E2E, shows what the app checked and returns 0 only with ok=true
step() {
	launch "$1"
	local line=""
	for _ in $(seq 1 120); do
		line="$(a logcat -d -s ReactNativeJS:I | tr -d '\r' | sed -n 's/.*FITA_E2E //p' | { grep -F "\"step\":\"$1\"" || true; } | tail -1)"
		[ -n "$line" ] && break
		sleep 0.5
	done
	if [ -z "$line" ]; then
		echo "  ✕ the app did not finish step $1 in 60 s:"
		a logcat -d -s ReactNativeJS:* AndroidRuntime:E fita:* | tail -20 | sed 's/^/    /'
		return 1
	fi
	printf '%s' "$line" | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{for (const l of JSON.parse(s).lines) console.log("  " + l)})'
	printf '%s' "$line" | grep -q '"ok":true'
}

check() {
	if eval "$2"; then
		echo "  ✓ $1"
	else
		echo "  ✕ $1"
		fail=1
	fi
}

saved_errors() {
	a shell run-as "$pkg" cat no_backup/fita-rn/queue-errors 2>/dev/null | tr -d '\r' || true
}

fail=0
case "$cmd" in
scenario)
	p="$(port)"
	boot
	build
	# the app as freshly installed: no stored flags, no queue and no device id
	a shell pm clear "$pkg" >/dev/null
	a reverse "tcp:$p" "tcp:$p" >/dev/null
	shop "$(shop_port)"
	step scenario
	;;
crash)
	p="$(port)"
	boot
	current || build
	# offline (Fita out of the emulator's reach): the error is not sent right away and is stored
	a reverse --remove "tcp:$p" >/dev/null 2>&1 || true
	launch crash
	for _ in $(seq 1 60); do
		a shell pidof "$pkg" >/dev/null 2>&1 || break
		sleep 0.5
	done
	sleep 1
	check "the app closed Android's usual way (FATAL EXCEPTION, React Native's JavascriptException)" \
		"a logcat -d -b crash | grep -q 'com.facebook.react.common.JavascriptException'"
	check "Android wrote the unhandled error (unhandled crash $FITA_RELEASE)" \
		"a logcat -d -b crash | grep -q 'unhandled crash $FITA_RELEASE'"
	check "the app's process is not running" "! a shell pidof $pkg >/dev/null 2>&1"
	check "the error was stored on the device" "saved_errors | grep -q 'unhandled crash $FITA_RELEASE'"
	exit "$fail"
	;;
reopen)
	p="$(port)"
	boot
	current || build
	a reverse "tcp:$p" "tcp:$p" >/dev/null
	step reopen || fail=1
	check "the stored error left the device" "! saved_errors | grep -q 'unhandled crash'"
	exit "$fail"
	;;
symbols)
	# the map of the app already built, through the Gradle task a customer's release build runs by itself
	[ -f "$app/android/app/build/generated/sourcemaps/react/release/index.android.bundle.map" ] || { boot; build; }
	: "${FITA_KEY:?the secret key is missing}"
	(cd "$app/android" && FITA_ANDROID_REPO="$root/android/build/m2" ./gradlew --console=plain -q :app:fitaSymbolsRelease)
	;;
*)
	echo "usage: e2e/react-native.sh scenario|crash|reopen|symbols" >&2
	exit 64
	;;
esac
