#!/usr/bin/env bash
# The rules of the app's start on Android (Starts.java), which know nothing of Android: they run on the JDK alone,
# without a test library.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT
javac -Xlint:all -Werror -d "$out" "$here/src/main/java/sh/fita/reactnative/Starts.java" \
	"$here/src/test/java/sh/fita/reactnative/StartsTest.java"
java -cp "$out" sh.fita.reactnative.StartsTest
