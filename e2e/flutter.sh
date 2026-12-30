#!/usr/bin/env bash
# The end-to-end test of the Flutter SDK (e2e/README.md, "On mobile"), on a real Android emulator.
#
#   e2e/flutter.sh scenario   # the steps of the scenario, with the public key
#   e2e/flutter.sh crash      # without internet, a Dart error escapes unhandled (the app carries on, as without
#                             # the SDK, and the error is kept); then the Java part of the app crashes and the
#                             # process goes down
#   e2e/flutter.sh reopen     # the app opens again, with internet, and sends the two errors it kept
#   e2e/flutter.sh traces     # screens and requests of the device traces, in one go (checked by
#                             # e2e/fake_fita.py traces <folder> timeout)
#   e2e/flutter.sh replay     # the session recording, in debug and in release, against a stand-in for Fita inside the app:
#                             # each screen with two secrets and two answers, and the pictures have to be the same. It
#                             # also says what each part of it weighs. The pictures go to FITA_KEEP, if it is given
#   e2e/flutter.sh starts     # which launches become an app.start, and which don't (the device traces have to be
#                             # on in the test Fita, at 100%)
#   e2e/flutter.sh symbols    # sends the .symbols of the built app (dart run fita_sh:symbols), with the secret
#                             # key in FITA_KEY: the errors' stacks then have the file and the line
#
# Only the environment: FITA_PUBLIC_KEY, FITA_HOST (the test Fita on the machine itself, http://127.0.0.1:<port>)
# and FITA_RELEASE. The test app (flutter/e2e) is built in release (compiled Dart, as in the store) and runs each
# step from the Intent; the result comes back through Logcat (the fita-e2e tag). The emulator is the one from the
# Android test (the fita-sdk-e2e AVD, on console port 5580; change it with FITA_ANDROID_SERIAL), and it starts
# without a window if it is not up. It can be in use by other tests at the same time: from here, only the app
# sh.fita.scenario.flutter, the adb reverse of this test's Fita port and the one of the fake shop, eight ports above it,
# are touched (and, in `starts`, the font size, which goes back to how it was). Exits with 0 only when every
# answer from the SDK was the expected one.
#
# It needs the Flutter in flutter/.tool-versions (through asdf, or FLUTTER=<path to flutter>), the JDK in
# android/.tool-versions and the Android SDK (ANDROID_HOME, default ~/Android/Sdk). For iOS: flutter/e2e/IOS.md.
set -euo pipefail

cmd="${1:-}"
root="$(cd "$(dirname "$0")/.." && pwd)"
sdk="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$HOME/Android/Sdk}}"
adb="$sdk/platform-tools/adb"
serial="${FITA_ANDROID_SERIAL:-emulator-5580}"
avd="${FITA_ANDROID_AVD:-fita-sdk-e2e}"
image="system-images;android-37.0;default;x86_64"
pkg=sh.fita.scenario.flutter
app="$root/flutter/e2e"
apk="$app/build/app/outputs/apk/release/app-release.apk"

if [ -z "${JAVA_HOME:-}" ] && command -v asdf >/dev/null; then
	JAVA_HOME="$(cd "$root/android" && asdf where java "$(awk '$1 == "java" {print $2}' .tool-versions)")"
	export JAVA_HOME
fi
export ANDROID_HOME="$sdk"
flutter="${FLUTTER:-flutter}"

a() { "$adb" -s "$serial" "$@"; }

# the test's emulator: starts without a window if it is not up, and waits for Android to finish booting
boot() {
	if [ "$(a get-state 2>/dev/null || true)" = device ] && [ "$(a shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" = 1 ]; then
		return
	fi
	if [ ! -d "$HOME/.android/avd/$avd.avd" ]; then
		echo no | "$sdk/cmdline-tools/latest/bin/avdmanager" create avd -n "$avd" -k "$image" -d pixel_6 >/dev/null
	fi
	local log
	log="$(mktemp -t fita-emulator-XXXXXX.log)"
	echo "the emulator $avd is starting without a window ($serial; the log is in $log)"
	nohup "$sdk/emulator/emulator" -avd "$avd" -port "${serial#emulator-}" -no-window -no-audio -no-boot-anim \
		-no-snapshot -gpu swiftshader_indirect >"$log" 2>&1 &
	for _ in $(seq 1 360); do
		if [ "$(a shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" = 1 ]; then
			return
		fi
		sleep 2
	done
	echo "the emulator did not boot in 12 min: see $log" >&2
	exit 1
}

# the test app: the Android SDK comes from the Maven repository in the build folder (until it is out on Maven Central)
install() {
	(cd "$root/android" && ./gradlew --console=plain -q :fita-android:publishReleasePublicationToLocalRepository)
	local log
	log="$(mktemp -t fita-flutter-build-XXXXXX.log)"
	# Gradle directly: flutter build apk sometimes does not find the APK that Gradle itself built
	if ! (cd "$app" && "$flutter" pub get && "$flutter" build apk --release --config-only &&
		cd android && ./gradlew --console=plain -q assembleRelease -Psplit-debug-info="$app/build/symbols") >"$log" 2>&1; then
		tail -40 "$log" >&2
		exit 1
	fi
	rm -f "$log"
	a install -r -t "$apk" >/dev/null
}

installed() {
	a shell pm path "$pkg" 2>/dev/null | grep -q '^package:'
}

# the port of the test Fita, which the emulator reaches on its own 127.0.0.1 through adb reverse
port() {
	local p
	p="$(printf '%s' "${FITA_HOST:-}" | sed -nE 's#^http://(127\.0\.0\.1|localhost):([0-9]+)/?$#\2#p')"
	if [ -z "$p" ]; then
		echo "FITA_HOST must be http://127.0.0.1:<port> (the test Fita on the machine itself)" >&2
		exit 64
	fi
	echo "$p"
}

# the fake shop, eight ports above the test Fita: /wait/<ms> answers late and /fail/<status> with that status
shop() {
	local p="$(($(port) + 8))"
	python3 -c '
import http.server, sys, time
class Shop(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        _, what, n = (self.path.split("?")[0] + "//").split("/")[:3]
        if what == "wait": time.sleep(int(n) / 1000)
        self.send_response(int(n) if what == "fail" else 200)
        self.send_header("Content-Length", "0")
        self.end_headers()
    do_POST = do_GET
    def log_message(self, *args): pass
http.server.ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), Shop).serve_forever()' "$p" >/dev/null 2>&1 &
	shop_pid=$!
	trap 'kill "$shop_pid" 2>/dev/null || true' EXIT
	a reverse "tcp:$p" "tcp:$p" >/dev/null
}

# opens the app on a step and waits for the result it writes to Logcat (the fita-e2e tag, only from this process:
# Logcat is the whole emulator's); returns 0 only with ok
step() {
	a shell am force-stop "$pkg"
	a shell am start -n "$pkg/.MainActivity" --es step "$1" --es key "'${FITA_PUBLIC_KEY:-}'" \
		--es host "'${FITA_HOST:-}'" --es release "'${FITA_RELEASE:-}'" >/dev/null
	local pid="" out=""
	for _ in $(seq 1 50); do
		pid="$(a shell pidof "$pkg" 2>/dev/null | tr -d '\r' || true)"
		[ -n "$pid" ] && break
		sleep 0.2
	done
	if [ -z "$pid" ]; then
		echo "  ✕ the app did not open on step $1"
		return 1
	fi
	for _ in $(seq 1 "${2:-120}"); do
		out="$(a logcat -d -v raw --pid="$pid" -s fita-e2e:I 2>/dev/null | tr -d '\r' | grep -v '^-----' || true)"
		printf '%s\n' "$out" | grep -q '^FITA_E2E_END ' && break
		sleep 1
	done
	if ! printf '%s\n' "$out" | grep -q '^FITA_E2E_END '; then
		echo "  ✕ the app did not answer step $1 in ${2:-120} s"
		return 1
	fi
	printf '%s\n' "$out" | sed -e '/^FITA_E2E_END /d' -e '/^$/d' -e 's/^/  /'
	printf '%s\n' "$out" | grep -q '^FITA_E2E_END ok$'
}

check() {
	if eval "$2"; then
		echo "  ✓ $1"
	else
		echo "  ✕ $1"
		fail=1
	fi
}

fail=0
case "$cmd" in
scenario)
	p="$(port)"
	boot
	install
	# the app as freshly installed: no saved flags, no queue and no device id
	a shell pm clear "$pkg" >/dev/null
	a reverse "tcp:$p" "tcp:$p" >/dev/null
	step scenario || fail=1
	a shell am force-stop "$pkg"
	exit "$fail"
	;;
replay)
	boot
	export FITA_PUBLIC_KEY=fita_br_pub_test1234567890 FITA_HOST=http://127.0.0.1:9 FITA_RELEASE=1
	install
	debug="$app/build/app/outputs/apk/debug/app-debug.apk"
	(cd "$app/android" && ./gradlew --console=plain -q assembleDebug)
	a shell settings put secure show_ime_with_hard_keyboard 1
	kept="/sdcard/Android/data/$pkg/files/replay"
	for built in "$debug" "$apk"; do
		echo "$(basename "$built")"
		a uninstall "$pkg" >/dev/null 2>&1 || true
		a install -r -t "$built" >/dev/null
		step replay 420 || fail=1
		if [ -n "${FITA_KEEP:-}" ]; then
			mkdir -p "$FITA_KEEP"
			a pull "$kept/." "$FITA_KEEP" >/dev/null || fail=1
		fi
	done
	a shell am force-stop "$pkg"
	exit "$fail"
	;;
crash)
	p="$(port)"
	boot
	installed || install
	# without internet (Fita out of the emulator's reach): the errors are not sent right away and are kept
	a reverse --remove "tcp:$p" >/dev/null 2>&1 || true
	# the app itself checks that the Dart error was kept (its folder belongs to nobody else)
	step crash || fail=1
	for _ in $(seq 1 20); do
		a shell pidof "$pkg" >/dev/null 2>&1 || break
		sleep 1
	done
	# the message carries the run, which is unique to this time: the whole Logcat will do
	logs="$(a logcat -d 2>/dev/null | tr -d '\r')"
	crash="$(a logcat -d -b crash 2>/dev/null | tr -d '\r')"
	check "Flutter wrote the Dart error that escaped, as without the SDK (Unhandled Exception: Bad state: unhandled crash $FITA_RELEASE)" \
		"grep -qF 'Unhandled Exception: Bad state: unhandled crash $FITA_RELEASE' <<<\"\$logs\""
	check "the Java part of the app crashed down Android's usual path (native crash $FITA_RELEASE)" \
		"grep -qF 'native crash $FITA_RELEASE' <<<\"\$crash\""
	check "the app's process did not stay up" "! a shell pidof $pkg >/dev/null 2>&1"
	exit "$fail"
	;;
reopen)
	p="$(port)"
	boot
	installed || install
	a reverse "tcp:$p" "tcp:$p" >/dev/null
	# the app checks that both errors were kept at launch and that they were gone after close
	step reopen || fail=1
	a shell am force-stop "$pkg"
	exit "$fail"
	;;
traces)
	p="$(port)"
	boot
	install
	a shell pm clear "$pkg" >/dev/null
	a reverse "tcp:$p" "tcp:$p" >/dev/null
	shop
	step traces || fail=1
	a shell am force-stop "$pkg"
	exit "$fail"
	;;
starts)
	p="$(port)"
	boot
	install
	a shell pm clear "$pkg" >/dev/null
	a reverse "tcp:$p" "tcp:$p" >/dev/null
	# the app keeps the key, the host and the run of this step for when it is opened by the icon
	step open || fail=1
	# as the person's tap: MAIN and LAUNCHER, without a step
	tap() { waited="$(a shell am start -W -a android.intent.action.MAIN -c android.intent.category.LAUNCHER -n "$pkg/.MainActivity" | tr -d '\r' | sed -nE 's/^TotalTime: //p')"; }
	# what the span in Fita is to be compared with: it counts from the tap, and the cold start from the process's birth
	system() { echo "    the system counted ${waited:-?} ms"; }
	# the starts since the last clearing, in one line; the first waits for Fita's answer, so it gets time
	starts() { sleep "${1:-6}"; a logcat -d -v raw -s fita-e2e:I | tr -d '\r' | sed -nE 's/^FITA_SPAN (app\.start [a-z]+)$/\1/p' | paste -sd, -; }
	# what this test changes on the device goes back to how it was, also when it fails
	scale="$(a shell settings get system font_scale | tr -d '\r')"
	[ "$scale" = null ] && scale=1.0
	trap 'a shell settings put system font_scale "$scale" >/dev/null 2>&1 || true' EXIT
	alive() { a shell dumpsys activity activities | grep -c "ActivityRecord.*$pkg/.MainActivity" || true; }
	pid() { a shell pidof "$pkg" 2>/dev/null | tr -d '\r' || true; }

	a shell am force-stop "$pkg"; a logcat -c; tap
	got="$(starts 10)"
	check "the app opened from zero is one cold start (got: ${got:-none})" '[ "$got" = "app.start cold" ]'
	system

	a logcat -c; a shell input keyevent HOME; sleep 2; tap
	got="$(starts)"
	check "back to an activity that was still there is no start (got: ${got:-none})" '[ -z "$got" ]'

	# Flutter takes this one without a new activity (configChanges, in the manifest)
	a logcat -c; a shell settings put system font_scale 1.15 >/dev/null
	got="$(starts)"
	check "a change of configuration is no start (got: ${got:-none})" '[ -z "$got" ]'

	# the activity is destroyed, and the process stays
	a logcat -c; a shell am start -n "$pkg/.MainActivity" --ez finish true >/dev/null; sleep 3
	left="$(alive)"; before="$(pid)"; tap
	got="$(starts)"
	check "the activity created again in the same process is one warm start (got: ${got:-none}; activities left before: $left)" \
		'[ "$got" = "app.start warm" ] && [ "$left" = 0 ] && [ -n "$before" ] && [ "$before" = "$(pid)" ]'
	system

	a shell am force-stop "$pkg"; a logcat -c
	a shell am broadcast --include-stopped-packages -n "$pkg/.QuietReceiver" >/dev/null; sleep 5
	before="$(pid)"; tap
	got="$(starts 10)"
	check "the process born for a broadcast, and opened 5 s later, has no start (got: ${got:-none})" \
		'[ -z "$got" ] && [ -n "$before" ] && [ "$before" = "$(pid)" ]'

	a shell am force-stop "$pkg"; a logcat -c
	a shell am start -W -n "$pkg/.NativeActivity" >/dev/null
	got="$(starts 14)"
	check "a native screen, with Flutter 3 s later in the same activity, has no start (got: ${got:-none})" '[ -z "$got" ]'
	# which also shows that Flutter did get to the screen there: without it, there is no warm start
	a logcat -c; a shell am start -n "$pkg/.NativeActivity" --ez finish true >/dev/null; sleep 3
	before="$(pid)"; tap
	got="$(starts)"
	check "and, once it is gone, the app opened on Flutter is one warm start (got: ${got:-none})" \
		'[ "$got" = "app.start warm" ] && [ -n "$before" ] && [ "$before" = "$(pid)" ]'
	a shell am force-stop "$pkg"
	exit "$fail"
	;;
symbols)
	[ -d "$app/build/symbols" ] || install
	cd "$app"
	dart="$(dirname "$(command -v "$flutter")")/dart"
	"$dart" run fita_sh:symbols build/symbols
	;;
*)
	echo "usage: e2e/flutter.sh scenario|replay|crash|reopen|traces|starts|symbols" >&2
	exit 64
	;;
esac
