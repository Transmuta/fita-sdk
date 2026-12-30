#!/usr/bin/env bash
# The rules of the app's start on Android (Starts.java), which know nothing of Android: they run on the JDK alone,
# without a test library.
set -euo pipefail
android="$(cd "$(dirname "$0")/../fita_sh/android" && pwd)"
out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT
javac -Xlint:all -Werror -d "$out" "$android/src/main/java/sh/fita/flutter/Starts.java" \
  "$android/src/test/java/sh/fita/flutter/StartsTest.java"
java -cp "$out" sh.fita.flutter.StartsTest
