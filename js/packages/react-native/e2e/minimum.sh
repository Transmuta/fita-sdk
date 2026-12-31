#!/usr/bin/env bash
# Builds, in a temporary folder, the app from the React Native <version> template with the package and the
# steps of the end-to-end test, up to the release APK (the JavaScript embedded): the proof that the native
# module compiles, codegen finds the spec and Metro bundles at the minimum version the package accepts. It runs
# in CI (.github/workflows/react-native.yml); the end-to-end test, with Fita, runs in this folder's app.
#
#   js/packages/react-native/e2e/minimum.sh 0.76.9
#
# It needs the same as e2e/react-native.sh: the Android SDK (Gradle downloads the NDK the version asks for),
# the JDK, Node and pnpm. The two packages have to be built (dist/) and sh.fita:fita-android and
# sh.fita:fita-android-replay have to be in the local repository (FITA_ANDROID_REPO, default android/build/m2 at the root).
set -euo pipefail
version="${1:?usage: minimum.sh <react-native version>}"
here="$(cd "$(dirname "$0")" && pwd)"
pkg="$(cd "$here/.." && pwd)"
root="$(cd "$pkg/../../.." && pwd)"
repo="${FITA_ANDROID_REPO:-$root/android/build/m2}"
dir="$(mktemp -d -t fita-rn-minimum-XXXXXX)"
trap 'rm -rf "$dir"' EXIT

# the version's official template (the same as npx @react-native-community/cli init)
(cd "$dir" && npm pack --silent "@react-native-community/template@$version" >/dev/null && tar xzf ./*.tgz)
app="$dir/package/template"
name="$(node -p 'require(process.argv[1]).name' "$app/app.json")"

# the template's gradle-wrapper.jar has to be the one Gradle publishes, and the distribution, the checked one
props="$app/android/gradle/wrapper/gradle-wrapper.properties"
gradle=$(sed -nE 's/.*gradle-([0-9.]+)-(bin|all)\.zip.*/\1/p' "$props")
[ "$(sha256sum "$app/android/gradle/wrapper/gradle-wrapper.jar" | cut -d' ' -f1)" = \
	"$(curl -fsSL "https://services.gradle.org/distributions/gradle-$gradle-wrapper.jar.sha256")" ] ||
	{ echo "✕ the template's gradle-wrapper.jar is not the one from Gradle $gradle" >&2; exit 1; }
sed -i -E "s#^distributionUrl=.*#distributionUrl=https\\\\://services.gradle.org/distributions/gradle-$gradle-bin.zip#" "$props"
echo "distributionSha256Sum=$(curl -fsSL "https://services.gradle.org/distributions/gradle-$gradle-bin.zip.sha256")" >>"$props"

# the package (by its folder) and React Navigation; the quarantine and the flat node_modules, as in the app here
node -e '
	const [file, folder] = process.argv.slice(1);
	const manifest = require(file);
	manifest.dependencies["@fita-sh/react-native"] = `link:${folder}`;
	manifest.dependencies["@fita-sh/react-native-replay"] = `link:${folder}-replay`;
	manifest.dependencies["@react-navigation/native"] = "7.5.2";
	require("fs").writeFileSync(file, JSON.stringify(manifest, null, 2));
' "$app/package.json" "$pkg"
cp "$here/pnpm-workspace.yaml" "$app/"
rm -f "$app"/App.tsx "$app"/index.js
cp "$here"/App.js "$here"/steps.js "$here"/navigation.js "$here"/replay.js "$here"/photos.js "$app/"
sed "s/'FitaScenario'/'$name'/" "$here/index.js" >"$app/index.js"
mkdir -p "$app/generated"
echo '{"key":"fita_br_pub_test1234567890","host":"http://127.0.0.1:8080","release":"minimum"}' >"$app/generated/config.json"
sed "s#path.resolve(__dirname, '..')#'$pkg'#" "$here/metro.config.js" >"$app/metro.config.js"
cat >>"$app/android/build.gradle" <<EOF

allprojects {
    repositories {
        exclusiveContent {
            forRepository { maven { url = uri("$repo") } }
            filter { includeGroup("sh.fita") }
        }
    }
}
EOF

(cd "$app" && pnpm install --silent)
(cd "$app/android" && ./gradlew --console=plain -q :app:assembleRelease -PreactNativeArchitectures=x86_64)
ls -la "$app/android/app/build/outputs/apk/release/app-release.apk"
echo "the package compiles and bundles on React Native $version."
