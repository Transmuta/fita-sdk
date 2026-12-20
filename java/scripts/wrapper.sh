#!/usr/bin/env bash
# Checks the Gradle wrapper: gradle-wrapper.jar has to be the one Gradle publishes for the version in
# gradle-wrapper.properties, and the distribution has to come with the official distributionSha256Sum (the
# wrapper rejects a zip that does not match). It runs in CI before any ./gradlew.
set -euo pipefail
cd "$(dirname "$0")/.."
props=gradle/wrapper/gradle-wrapper.properties
version=$(sed -nE 's/.*gradle-([0-9.]+)-bin\.zip.*/\1/p' "$props")
jar=$(curl -fsSL --retry 6 "https://services.gradle.org/distributions/gradle-$version-wrapper.jar.sha256")
dist=$(curl -fsSL --retry 6 "https://services.gradle.org/distributions/gradle-$version-bin.zip.sha256")
[ "$(sha256sum gradle/wrapper/gradle-wrapper.jar | cut -d' ' -f1)" = "$jar" ] || { echo "✕ gradle-wrapper.jar is not the one from Gradle $version"; exit 1; }
grep -qx "distributionSha256Sum=$dist" "$props" || { echo "✕ distributionSha256Sum is not the one from Gradle $version"; exit 1; }
echo "the wrapper and the distribution are the ones from Gradle $version."
