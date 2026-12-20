#!/usr/bin/env bash
# The signal handler of fita-android-ndk (crash.c and record.c) on a Linux x86_64, without a device and without an
# emulator: the app crashes in several ways, or whoever had the signal before fixes the error and it carries on,
# and the record that is left is checked. What belongs to the device (the real debuggerd, Android's memory map,
# the stack) is for e2e/android.sh native.
#
# It needs a C compiler (the system's cc) and the NDK's jni.h.
set -euo pipefail
cd "$(dirname "$0")/.."
sdk="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$HOME/Android/Sdk}}"
jni="$(ls -d "$sdk"/ndk/27.1.12297006/toolchains/llvm/prebuilt/*/sysroot/usr/include | head -1)"
out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT
cp "$jni/jni.h" "$out/"
"${CC:-cc}" -std=gnu11 -O1 -g -fno-omit-frame-pointer -Wall -Wextra -Wno-unused-function -I "$out" \
	-o "$out/crash_test" fita-android-ndk/src/test/c/crash_test.c -lpthread
"$out/crash_test"
