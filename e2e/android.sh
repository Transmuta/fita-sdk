#!/usr/bin/env bash
# The end-to-end test of the Android SDK (e2e/README.md, "On mobile"), on a real emulator.
#
#   e2e/android.sh scenario   # the scenario's steps, with the public key
#   e2e/android.sh crash      # an error escapes unhandled, offline: the app closes and the error is kept
#   e2e/android.sh reopen     # the app opens again, online, and sends the saved error
#   e2e/android.sh contract   # the contract (contract/*.json) on real Android, and not only on the JVM
#   e2e/android.sh native     # the native code crash, in several ways, and the stack of each one; and the app's
#                             # launch with a Fita that does not answer (without Fita)
#   e2e/android.sh screens    # which screens arrive from Fragments and Navigation, and the flags of an app that dies
#                             # right after they arrive, in debug and with R8 (without Fita)
#   e2e/android.sh traces     # the device's traces: the screens, the requests and why one had no answer (without Fita)
#   e2e/android.sh replay     # the session recording: screens with a secret in every kind of view, and that none of what
#                             # leaves shows it, in debug and with R8 (without Fita)
#   e2e/android.sh starts     # which launches become an app.start, and how long Android itself says they took (without
#                             # Fita)
#   e2e/android.sh symbols    # the app with R8: the Gradle plugin sends the symbols, and the app sends a Java error
#                             # and a native crash with the names shrunk (it also needs FITA_KEY, the secret one)
#   e2e/android.sh stop       # turns off the test emulator
#
# Only the environment: FITA_PUBLIC_KEY, FITA_HOST (the test Fita on the machine itself, http://127.0.0.1:<port>)
# and FITA_RELEASE. The emulator starts without a window if it is not up (the fita-sdk-e2e AVD, on console port
# 5580; change it with FITA_ANDROID_SERIAL=emulator-<port>), reaches Fita's port through adb reverse, and the
# test app (android/e2e) runs each step through instrumentation. It exits with 0 only when every answer from the
# SDK was the expected one.
#
# It needs the Android SDK (ANDROID_HOME, default ~/Android/Sdk) with platform-tools, emulator and the image
# system-images;android-37.0;default;x86_64, ndk;27.1.12297006 and cmake;3.22.1, and the JDK in
# android/.tool-versions.
set -euo pipefail

cmd="${1:-}"
root="$(cd "$(dirname "$0")/.." && pwd)"
sdk="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$HOME/Android/Sdk}}"
adb="$sdk/platform-tools/adb"
serial="${FITA_ANDROID_SERIAL:-emulator-5580}"
avd="${FITA_ANDROID_AVD:-fita-sdk-e2e}"
image="system-images;android-37.0;default;x86_64"
pkg=sh.fita.scenario
apk="$root/android/e2e/build/outputs/apk/debug/e2e-debug.apk"
minified="$root/android/e2e/build/outputs/apk/release/e2e-release.apk"

if [ -z "${JAVA_HOME:-}" ] && command -v asdf >/dev/null; then
	JAVA_HOME="$(cd "$root/android" && asdf where java "$(awk '$1 == "java" {print $2}' .tool-versions)")"
	export JAVA_HOME
fi
export ANDROID_HOME="$sdk"

a() { "$adb" -s "$serial" "$@"; }

# the test emulator: starts without a window if it is not up, and waits for Android to finish booting
boot() {
	if [ "$(a get-state 2>/dev/null || true)" = device ] && [ "$(a shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" = 1 ]; then
		return
	fi
	if [ ! -d "$HOME/.android/avd/$avd.avd" ]; then
		echo no | "$sdk/cmdline-tools/latest/bin/avdmanager" create avd -n "$avd" -k "$image" -d pixel_6 >/dev/null
	fi
	local log
	log="$(mktemp -t fita-emulator-XXXXXX.log)"
	echo "the emulator $avd starts without a window ($serial; the log is in $log)"
	nohup "$sdk/emulator/emulator" -avd "$avd" -port "${serial#emulator-}" -no-window -no-audio -no-boot-anim \
		-no-snapshot -gpu swiftshader_indirect >"$log" 2>&1 &
	for _ in $(seq 1 360); do
		# while it boots, adb can also never answer
		if [ "$(timeout 10 "$adb" -s "$serial" shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" = 1 ]; then
			for s in window_animation_scale transition_animation_scale animator_duration_scale; do
				a shell settings put global "$s" 0 >/dev/null
			done
			return
		fi
		sleep 2
	done
	echo "the emulator did not boot in 12 min: see $log" >&2
	exit 1
}

install() {
	(cd "$root/android" && env -u FITA_KEY ./gradlew --console=plain -q :e2e:assembleDebug)
	a install -r -t "$apk" >/dev/null
}

installed() {
	a shell pm path "$pkg" 2>/dev/null | grep -q '^package:'
}

# the test Fita's port, which the emulator reaches on its own 127.0.0.1 through adb reverse
port() {
	local p
	p="$(printf '%s' "${FITA_HOST:-}" | sed -nE 's#^http://(127\.0\.0\.1|localhost):([0-9]+)/?$#\2#p')"
	if [ -z "$p" ]; then
		echo "FITA_HOST must be http://127.0.0.1:<port> (the test Fita on the machine itself)" >&2
		exit 64
	fi
	echo "$p"
}

# one step of the test app, through instrumentation; returns 0 only with ok=true
step() {
	local out
	out="$(a shell am instrument -w -e step "$1" -e key "'${FITA_PUBLIC_KEY:-}'" -e host "'${FITA_HOST:-}'" \
		-e release "'${FITA_RELEASE:-}'" -e run "'${2:-}'" "$pkg/.Steps" | tr -d '\r')"
	printf '%s\n' "$out" | sed -n '/steps=/,/^INSTRUMENTATION_CODE/p' | sed -e 's/^INSTRUMENTATION_RESULT: steps=//' -e '/^INSTRUMENTATION_/d' -e '/^$/d' -e 's/^/  /'
	printf '%s\n' "$out" | grep -q '^INSTRUMENTATION_RESULT: ok=true$'
}

# a step that closes the app through native code, and what Android wrote about it; $2 is the signal number. Android
# names the process by the last 15 characters of the package, which is all the kernel keeps of a thread's name
crash() {
	local out since
	since="$(a shell date "'+%m-%d %H:%M:%S.000'" | tr -d '\r')"
	out="$(a shell am instrument -w -e step native -e case "$1" -e key "'${FITA_PUBLIC_KEY:-}'" -e host "'${FITA_HOST:-}'" \
		"$pkg/.Steps" | tr -d '\r')"
	sleep 2
	check "$1: the app closed Android's usual way" "printf '%s' \"\$out\" | grep -q 'Process crashed'"
	check "$1: Android wrote the crash (Fatal signal $2)" "a logcat -d -b crash -T '$since' | grep -q 'Fatal signal $2 .*${pkg: -15}'"
	check "$1: the app's process did not stay up" "! a shell pidof $pkg >/dev/null 2>&1"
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
	a shell run-as "$pkg" sh -c "'cat no_backup/fita/errors/*.json 2>/dev/null'" 2>/dev/null | tr -d '\r' || true
}

fail=0
case "$cmd" in
scenario)
	p="$(port)"
	boot
	install
	# the app as if just installed: no saved flags, no queue and no device id
	a shell pm clear "$pkg" >/dev/null
	a reverse "tcp:$p" "tcp:$p" >/dev/null
	step scenario || fail=1
	# and as the user opens it, for the device's traces: its start, and the checkout, which it opens by itself
	a shell am force-stop "$pkg"
	a shell am start -W -n "$pkg/.LaunchActivity" --es key "'$FITA_PUBLIC_KEY'" --es host "'$FITA_HOST'" --es release "'$FITA_RELEASE'" --ez replay true >/dev/null || fail=1
	sleep 10
	exit "$fail"
	;;
crash)
	p="$(port)"
	boot
	installed || install
	# offline (Fita out of the emulator's reach): the error does not leave right away and is kept
	a reverse --remove "tcp:$p" >/dev/null 2>&1 || true
	a logcat -c
	out="$(a shell am instrument -w -e step crash -e key "'${FITA_PUBLIC_KEY:-}'" -e host "'${FITA_HOST:-}'" \
		-e release "'${FITA_RELEASE:-}'" "$pkg/.Steps" | tr -d '\r')"
	sleep 1
	check "the app closed with the error, Android's usual way (the process crashed)" \
		"printf '%s' \"\$out\" | grep -q 'shortMsg=Process crashed'"
	check "Android wrote the error that escaped (unhandled crash $FITA_RELEASE)" \
		"a logcat -d -b crash | grep -q 'unhandled crash $FITA_RELEASE'"
	check "the app's process did not stay up" "! a shell pidof $pkg >/dev/null 2>&1"
	check "the error was kept on the device" "saved_errors | grep -q 'unhandled crash $FITA_RELEASE'"
	exit "$fail"
	;;
reopen)
	p="$(port)"
	boot
	installed || install
	a reverse "tcp:$p" "tcp:$p" >/dev/null
	step reopen || fail=1
	check "the saved error left the device" "! saved_errors | grep -q 'unhandled crash'"
	exit "$fail"
	;;
contract)
	boot
	install
	step contract
	;;
native)
	boot
	install
	# a key and a host that are good enough to turn on, with nobody on the other side
	export FITA_PUBLIC_KEY=fita_br_pub_test1234567890 FITA_HOST=http://127.0.0.1:9
	symbolizer="$(ls "$sdk"/ndk/27.1.12297006/toolchains/llvm/prebuilt/*/bin/llvm-symbolizer)"
	while read -r name signal functions <&3; do # adb reads standard input: the cases come through 3
		a shell pm clear "$pkg" >/dev/null
		crash "$name" "$signal"
		record="$(a shell run-as "$pkg" sh -c "'cat no_backup/fita/native/*.txt'" 2>/dev/null | tr -d '\r' || true)"
		check "$name: the record stayed whole on the device, with the user and the screen" \
			"printf '%s\n' \"\$record\" | grep -q '^signal $signal$' && printf '%s' \"\$record\" | grep -q '^scope .*/checkout.*u_4932\|^scope .*u_4932.*/checkout' && [ \"\$(printf '%s\n' \"\$record\" | tail -1)\" = end ]"
		stack="$(printf '%s\n' "$record" | python3 "$root/android/scripts/stack.py" "$symbolizer" "$root/android/e2e/build/intermediates/cxx" | tr '\n' ' ')"
		check "$name: the stack has $functions" "printf '%s' \"\$stack\" | grep -qE '$functions'"
		[ "$fail" = 0 ] || printf '    %s\n' "$stack" "$record"
	done 3<<-'CASES'
		null 11 ^approve charge_card Java_com_shop_checkout_Native_charge
		abort 6 give_up Java_com_shop_checkout_Native_charge
		pointer 11 ^\? call_nobody Java_com_shop_checkout_Native_charge
		overflow 11 ^(\[libc.so\] )?(sink ){100}
		skipped+abort 6 give_up Java_com_shop_checkout_Native_charge
		open+abort 6 give_up Java_com_shop_checkout_Native_charge
	CASES
	a shell pm clear "$pkg" >/dev/null
	FITA_RELEASE="" step mute || fail=1
	for name in fixed skipped open; do
		a shell pm clear "$pkg" >/dev/null
		out="$(a shell am instrument -w -e step native -e case "$name" -e key "$FITA_PUBLIC_KEY" -e host "$FITA_HOST" "$pkg/.Steps" | tr -d '\r')"
		check "$name: the app's handler fixes the error, and nothing becomes a crash" "printf '%s' \"\$out\" | grep -q 'ok=true'"
	done
	a shell pm clear "$pkg" >/dev/null
	exit "$fail"
	;;
screens)
	boot
	# a key that is good enough to turn on; the steps that need a Fita bring a fake one, inside the app
	export FITA_PUBLIC_KEY=fita_br_pub_test1234567890 FITA_HOST=http://127.0.0.1:9 FITA_RELEASE=1
	(cd "$root/android" && env -u FITA_KEY ./gradlew --console=plain -q :e2e:assembleDebug :e2e:assembleRelease)
	for app in "$apk" "$minified"; do
		echo "$(basename "$app")"
		a install -r -t "$app" >/dev/null
		a shell pm clear "$pkg" >/dev/null
		step screens || fail=1
		for _ in 1 2 3; do
			a shell pm clear "$pkg" >/dev/null
			step flags-arrive && fail=1 # the process dies: there is no answer
			step flags-offline || fail=1
		done
	done
	a shell pm clear "$pkg" >/dev/null
	exit "$fail"
	;;
traces)
	boot
	export FITA_PUBLIC_KEY=fita_br_pub_test1234567890 FITA_HOST=http://127.0.0.1:9 FITA_RELEASE=1
	(cd "$root/android" && env -u FITA_KEY ./gradlew --console=plain -q :e2e:assembleDebug :e2e:assembleRelease)
	trap 'a shell cmd connectivity airplane-mode disable >/dev/null 2>&1 || true' EXIT
	for app in "$apk" "$minified"; do
		echo "$(basename "$app")"
		a install -r -t "$app" >/dev/null
		a shell pm clear "$pkg" >/dev/null
		step traces || fail=1
		a shell cmd connectivity airplane-mode enable >/dev/null
		sleep 5
		step traces-offline || fail=1
		a shell cmd connectivity airplane-mode disable >/dev/null
		sleep 10
	done
	a shell pm clear "$pkg" >/dev/null
	exit "$fail"
	;;
replay)
	boot
	export FITA_PUBLIC_KEY=fita_br_pub_test1234567890 FITA_HOST=http://127.0.0.1:9 FITA_RELEASE=1
	(cd "$root/android" && env -u FITA_KEY ./gradlew --console=plain -q :e2e:assembleDebug :e2e:assembleRelease)
	# the transitions between screens are part of the test
	trap 'for s in window_animation_scale transition_animation_scale; do a shell settings put global "$s" 0; done >/dev/null 2>&1 || true' EXIT
	for s in window_animation_scale transition_animation_scale; do a shell settings put global "$s" 1; done
	a shell settings put secure show_ime_with_hard_keyboard 1
	for app in "$apk" "$minified"; do
		echo "$(basename "$app")"
		a install -r -t "$app" >/dev/null
		a shell pm clear "$pkg" >/dev/null
		step replay || fail=1
	done
	[ -n "${FITA_KEEP:-}" ] || a shell pm clear "$pkg" >/dev/null
	exit "$fail"
	;;
starts)
	boot
	(cd "$root/android" && env -u FITA_KEY ./gradlew --console=plain -q :e2e:assembleRelease)
	a install -r -t "$minified" >/dev/null
	a shell pm clear "$pkg" >/dev/null
	a logcat -c
	starts() { a logcat -d -s fita-starts:I 2>/dev/null | tr -d '\r' | sed -n 's/.*fita-starts *: //p'; }
	# opens the app as the user does, waits for what it sends, and compares with the time Android itself gives
	launch() {
		local want="$1" before said got ours
		before="$(starts | wc -l)"
		said="$(a shell am start -W -n "$pkg/.LaunchActivity" | tr -d '\r' | sed -n 's/^TotalTime: //p')"
		sleep 4
		got="$(starts | tail -n "+$((before + 1))")"
		ours="$(printf '%s' "$got" | sed -nE 's/.* ([0-9]+) ms$/\1/p')"
		echo "  $2: '$got'; Android says ${said:-nothing} ms"
		if [ -z "$want" ]; then
			check "$2: it is no start" "[ -z \"\$got\" ]"
		else
			check "$2: one $want" "printf '%s' \"\$got\" | grep -qE '^$want [0-9]+ ms$'"
			check "$2: close to what Android says" "[ \"\$(( ours > said ? ours - said : said - ours ))\" -lt 700 ]"
		fi
	}
	launch 'app.start cold' 'just installed'
	a shell input keyevent KEYCODE_HOME
	sleep 1
	launch '' 'back to one that was still there'
	for i in 1 2 3 4 5; do
		a shell input keyevent KEYCODE_BACK
		sleep 2
		launch 'app.start warm' "$i: the process alive, and no screen left"
	done
	for i in 1 2 3 4 5; do
		a shell am force-stop "$pkg"
		sleep 1
		launch 'app.start cold' "$i: the process gone"
	done
	a shell pm clear "$pkg" >/dev/null
	exit "$fail"
	;;
symbols)
	p="$(port)"
	[ -n "${FITA_KEY:-}" ] || { echo "symbols needs FITA_KEY (the secret one, as in CI)" >&2; exit 64; }
	boot
	# the secret key stays in the build, and never reaches the app or the device
	build="$(cd "$root/android" && ./gradlew --console=plain :e2e:assembleRelease "-PfitaRelease=$FITA_RELEASE" 2>&1)" || {
		printf '%s\n' "$build" | tail -40
		exit 1
	}
	check "the plugin sent mapping.txt" "printf '%s' \"\$build\" | grep -q 'fita: mapping.txt sent'"
	check "the plugin sent the .so files" "printf '%s' \"\$build\" | grep -q 'fita: native-libs.zip sent'"
	# this run's key, and any text with the format of a secret key
	check "the secret key is in no file of the APK" "python3 -c 'import re, sys, zipfile
z = zipfile.ZipFile(sys.argv[1])
key = re.compile(re.escape(sys.argv[2].encode()) + rb\"|fita_[a-z]{2}_sec_[A-Za-z0-9_-]{8}\")
sys.exit(any(key.search(z.read(n)) for n in z.namelist()))' '$minified' \"\$FITA_KEY\""
	a install -r -t "$minified" >/dev/null
	a shell pm clear "$pkg" >/dev/null
	a reverse "tcp:$p" "tcp:$p" >/dev/null
	run="$FITA_RELEASE"
	FITA_RELEASE="" step minified "$run" || fail=1
	crash null 11
	FITA_RELEASE="" step reopen || fail=1
	exit "$fail"
	;;
stop)
	a emu kill >/dev/null 2>&1 || true
	;;
*)
	echo "usage: e2e/android.sh scenario|crash|reopen|contract|native|screens|traces|replay|starts|symbols|stop" >&2
	exit 64
	;;
esac
