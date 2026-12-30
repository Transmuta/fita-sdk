#!/usr/bin/env bash
# The end-to-end test of @fita-sh/react-native (e2e/README.md, "On mobile"), on a real Android emulator.
#
#   e2e/react-native.sh scenario   # the steps of the scenario, with the public key
#   e2e/react-native.sh crash      # a JavaScript error escapes, offline: the app closes and the error is stored
#   e2e/react-native.sh reopen     # the app opens again, online, and sends the stored error
#   e2e/react-native.sh traces     # screens and requests of the device traces, in one go (checked by
#                                  # e2e/fake_fita.py traces)
#   e2e/react-native.sh starts     # which launches become an app.start, and which don't (the device traces have to be
#                                  # on in the project, sending all of them)
#   e2e/react-native.sh replay     # the session recording: every screen with two secrets and two answers, and the
#                                  # pictures that leave have to be the same. It brings its own stand-in for Fita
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
	if [ "$(a get-state 2>/dev/null || true)" = device ] && [ "$(timeout 10 "$adb" -s "$serial" shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" = 1 ]; then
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
		if [ "$(timeout 10 "$adb" -s "$serial" shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" = 1 ]; then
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
	# /wait/<ms> answers late and /fail/<status> with that status
	node -e '
	require("node:http").createServer((req, res) => {
		const [, what, n] = req.url.split("/");
		if (what === "fail") res.statusCode = Number(n);
		setTimeout(() => res.end(req.headers.traceparent ?? "none"), what === "wait" ? Number(n) : 0);
	}).listen(Number(process.argv[1]), "127.0.0.1")' "$1" >/dev/null 2>&1 &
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
# $@: what else to tell Gradle
build() {
	(cd "$root/js" && pnpm install --frozen-lockfile --silent && pnpm --silent --filter @fita-sh/react-native --filter @fita-sh/react-native-replay build >/dev/null)
	(cd "$root/android" && ./gradlew --console=plain -q :fita-android:publishToMavenLocal :fita-android-replay:publishToMavenLocal -Dmaven.repo.local="$root/android/build/m2")
	(cd "$app" && pnpm install --frozen-lockfile --silent)
	mkdir -p "$app/generated"
	config >"$app/generated/config.json"
	# the JavaScript bundle is always built again: Gradle only looks at the app's .js files, and not at the
	# package (in node_modules) nor at generated/config.json
	(cd "$app/android" && FITA_ANDROID_REPO="$root/android/build/m2" ./gradlew --console=plain -q \
		:app:createBundleReleaseJsAndAssets --rerun :app:assembleRelease "$@")
	# Android opens again, by itself and without the step, an app that is updated while it is on the screen
	a shell am force-stop "$pkg" >/dev/null 2>&1 || true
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
traces)
	p="$(port)"
	boot
	current || build
	a shell pm clear "$pkg" >/dev/null
	a reverse "tcp:$p" "tcp:$p" >/dev/null
	shop "$(shop_port)"
	step traces
	;;
starts)
	p="$(port)"
	boot
	current || build
	a shell pm clear "$pkg" >/dev/null
	a reverse "tcp:$p" "tcp:$p" >/dev/null
	shop "$(shop_port)"
	# as the person's tap: MAIN and LAUNCHER, without a step
	tap() { a shell am start -W -a android.intent.action.MAIN -c android.intent.category.LAUNCHER -n "$pkg/.MainActivity" >/dev/null; }
	# the starts since the last clearing, in one line; the first waits for Fita's answer, so it gets time
	starts() { sleep "${1:-6}"; a logcat -d -s ReactNativeJS:I | tr -d '\r' | sed -nE 's/.*FITA_SPAN .*"(app\.start [a-z]+)".*/\1/p' | paste -sd, -; }
	# what this test changes on the device goes back to how it was, also when it fails
	trap 'a shell settings put system font_scale 1.0 >/dev/null 2>&1; kill "$shop_pid" 2>/dev/null || true' EXIT
	alive() { a shell dumpsys activity activities | grep -c "ActivityRecord.*$pkg/.MainActivity" || true; }

	a shell am force-stop "$pkg"; a logcat -c; tap
	got="$(starts 10)"
	check "the app opened from zero is one cold start (got: ${got:-none})" '[ "$got" = "app.start cold" ]'

	a logcat -c; a shell input keyevent HOME; sleep 2; tap
	got="$(starts)"
	check "back to an activity that was still there is no start (got: ${got:-none})" '[ -z "$got" ]'

	a logcat -c; a shell settings put system font_scale 1.15 >/dev/null
	got="$(starts)"
	check "the activity recreated by a change of configuration is no start (got: ${got:-none})" '[ -z "$got" ]'

	# the activity is destroyed, and the process stays
	a logcat -c; a shell am start -n "$pkg/.MainActivity" --ez finish true >/dev/null; sleep 3
	left="$(alive)"; pid="$(a shell pidof "$pkg" | tr -d '\r')"; tap
	got="$(starts)"
	check "the activity created again in the same process is one warm start (got: ${got:-none}; activities left before: $left)" \
		'[ "$got" = "app.start warm" ] && [ "$left" = 0 ] && [ -n "$pid" ] && [ "$pid" = "$(a shell pidof "$pkg" | tr -d "\r")" ]'

	a shell am force-stop "$pkg"; a logcat -c
	a shell am broadcast --include-stopped-packages -n "$pkg/.QuietReceiver" >/dev/null; sleep 5
	pid="$(a shell pidof "$pkg" | tr -d '\r')"; tap
	got="$(starts 10)"
	check "the process born for a broadcast, and opened 5 s later, has no start (got: ${got:-none})" \
		'[ -z "$got" ] && [ -n "$pid" ] && [ "$pid" = "$(a shell pidof "$pkg" | tr -d "\r")" ]'
	exit "$fail"
	;;
replay)
	# the stand-in for Fita, which keeps what arrives
	here="$(mktemp -d -t fita-replay-XXXXXX)"
	export FITA_PUBLIC_KEY=fita_br_pub_test1234567890 FITA_HOST=http://127.0.0.1:8491 FITA_RELEASE="replay"
	out="${FITA_PICTURES:-$here/pictures}"
	boot
	fake=""
	trap 'kill "$fake" 2>/dev/null || true; a shell settings put secure show_ime_with_hard_keyboard 0 >/dev/null 2>&1 || true; rm -f "$app/generated/installed.json"' EXIT
	a shell settings put secure show_ime_with_hard_keyboard 1
	for kind in plain minified; do
		echo "$kind"
		if [ "$kind" = minified ]; then build -Pminified=true; else build; fi
		mkdir -p "$here/$kind"
		touch "$here/$kind/replay"
		"$root/e2e/fake_fita.py" serve 8491 "$here/$kind" &
		fake=$!
		a shell pm clear "$pkg" >/dev/null
		a reverse tcp:8491 tcp:8491 >/dev/null
		launch replay
		node "$root/js/e2e/react-native-replay.mjs" android "$adb" "$serial" "$here/$kind" "$out/$kind" || fail=1
		kill "$fake"
		wait "$fake" 2>/dev/null || true
	done
	echo "the pictures, real and sent: $out"
	exit "$fail"
	;;
symbols)
	# the map of the app already built, through the Gradle task a customer's release build runs by itself
	[ -f "$app/android/app/build/generated/sourcemaps/react/release/index.android.bundle.map" ] || { boot; build; }
	: "${FITA_KEY:?the secret key is missing}"
	(cd "$app/android" && FITA_ANDROID_REPO="$root/android/build/m2" ./gradlew --console=plain -q :app:fitaSymbolsRelease)
	;;
*)
	echo "usage: e2e/react-native.sh scenario|crash|reopen|traces|starts|replay|symbols" >&2
	exit 64
	;;
esac
