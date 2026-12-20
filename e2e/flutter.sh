#!/usr/bin/env bash
# The end-to-end test of the Flutter SDK (e2e/README.md, "On mobile"), on a real Android emulator.
#
#   e2e/flutter.sh scenario   # the steps of the scenario, with the public key
#   e2e/flutter.sh crash      # without internet, a Dart error escapes unhandled (the app carries on, as without
#                             # the SDK, and the error is kept); then the Java part of the app crashes and the
#                             # process goes down
#   e2e/flutter.sh reopen     # the app opens again, with internet, and sends the two errors it kept
#   e2e/flutter.sh symbols    # sends the .symbols of the built app (dart run fita_sh:symbols), with the secret
#                             # key in FITA_KEY: the errors' stacks then have the file and the line
#
# Only the environment: FITA_PUBLIC_KEY, FITA_HOST (the test Fita on the machine itself, http://127.0.0.1:<port>)
# and FITA_RELEASE. The test app (flutter/e2e) is built in release (compiled Dart, as in the store) and runs each
# step from the Intent; the result comes back through Logcat (the fita-e2e tag). The emulator is the one from the
# Android test (the fita-sdk-e2e AVD, on console port 5580; change it with FITA_ANDROID_SERIAL), and it starts
# without a window if it is not up. It can be in use by other tests at the same time: from here, only the app
# sh.fita.scenario.flutter and the adb reverse of this test's Fita port are touched. Exits with 0 only when every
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
	for _ in $(seq 1 120); do
		out="$(a logcat -d -v raw --pid="$pid" -s fita-e2e:I 2>/dev/null | tr -d '\r' | grep -v '^-----' || true)"
		printf '%s\n' "$out" | grep -q '^FITA_E2E_END ' && break
		sleep 1
	done
	if ! printf '%s\n' "$out" | grep -q '^FITA_E2E_END '; then
		echo "  ✕ the app did not answer step $1 in 2 min"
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
symbols)
	[ -d "$app/build/symbols" ] || install
	cd "$app"
	dart="$(dirname "$(command -v "$flutter")")/dart"
	"$dart" run fita_sh:symbols build/symbols
	;;
*)
	echo "usage: e2e/flutter.sh scenario|crash|reopen|symbols" >&2
	exit 64
	;;
esac
