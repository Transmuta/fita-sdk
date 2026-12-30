# @fita-sh/react-native

The React Native SDK for [Fita](https://fita.sh): product analytics, errors, logs and feature flags, with the project's **public** key, plus native crashes on Android and iOS. No dependencies: storage, sending and native crashes come from a native module of its own, which carries Fita's Android and iOS SDKs inside.

```sh
npm install @fita-sh/react-native@~0.1.0 && npx pod-install
```

```js
// index.js, before AppRegistry
import { AppRegistry } from 'react-native';
import { createNavigationContainerRef } from '@react-navigation/native';
import { fita } from '@fita-sh/react-native';

export const navigationRef = createNavigationContainerRef();
fita.init({ key: 'fita_br_pub_…', navigation: navigationRef });
AppRegistry.registerComponent('Shop', () => App);

// in App: <NavigationContainer ref={navigationRef}>
fita.identify(user.id, { email: user.email, company: user.company });
if (fita.flag('new-checkout', false)) showNewCheckout();
fita.track('purchased', { revenue: 129.9, order: 88231 });
```

- **Automatic:** every React Navigation route becomes a screen view (through the `ref` in `init`; the package does not depend on React Navigation, it only uses the `ref`), the app launch (`app.open`, with `cold` and the startup time in `start_ms`), unhandled JavaScript errors (through `ErrorUtils`, chained to the handler that was already there) and promises rejected without a `catch`, `console.warn` and `console.error` (`console: 'all'` sends everything), and crashes in Java, Kotlin, Objective-C and Swift, along with app hangs (ANR on Android, app hang on iOS). Outside React Navigation, `fita.screen('checkout')`.
- **The error that brings the app down** is written to the device right away, the SDK waits up to 2 s for the request, and the app closes as it would without the SDK. Whatever was not sent goes on the next launch.
- **Flags by what the app knows about the user:** `fita.identify(user.id, { properties: { plan: 'pro' } })`. The properties only decide flags; those named in `init({ keepProperties: ['plan'] })` are also kept and shown on the person's page in Fita.
- **Offline**, what the SDK sends waits on the device (up to 5 MB, and 512 KB more of device traces, for up to 24 h, outside backups) and goes out when the network is back. When it is full, `debug` is dropped first; errors are last. The events are the same as in the Android and iOS SDKs: the same app in React Native and in native code looks the same in Fita.
- **Flags:** `fita.flag` and `fita.variant` answer right away, with the user's flags stored for 24 h; only the ones marked as available in the browser and on mobile arrive. `await fita.ready(5000)` waits for the first fetch.
- **Consent:** `fita.init({ key, consent: 'pending' })` holds back Analytics and device traces, and stores no id on the device, until `fita.consent(true)`. Errors and logs are always sent.
- **Traces:** with `tracePropagationTargets: ['api.example.com']`, `fetch` and `XMLHttpRequest` (and axios, which uses it) carry the `traceparent` to the app's API, and only to the targets: without a target, no request gets the header. The span id carries the device's mark, and the server's request stays in the Requests list.
- **Device traces are turned on in Fita,** in the Analytics settings of the dashboard, without a new version in the store, and are off by default: the app's start, the screens until their first drawing and the requests, also the ones that never reached the server. See [Device traces](#device-traces). `traces: false` in `init` keeps them off.
- **Session recording:** another package, [`@fita-sh/react-native-replay`](https://github.com/Transmuta/fita-sdk/tree/main/js/packages/react-native-replay), given to `init` as `replay: replay()`, and turned on in Fita. The pictures are flat blocks, with no text and no image in them. Without the package, nothing of it is in the app.
- **Privacy:** passwords, tokens, keys, `authorization` and cookies become `[redacted]` before sending, by field name and also in the middle of a text (`?token=…`, `Bearer …`, a JWT, a field of a `JSON.stringify` in the message); card numbers and Brazilian documents (CPF and CNPJ) become `[redacted]` by default too (`patterns: false` turns off the search by format). `true`, `false` and a count of tokens stay, and `redact: { allow: ['token_count'] }` lets an exact name through, in the clear (never `Bearer …` or a JWT). An email the app writes in a log is sent, and the Fita dashboard masks it; `redact: ['email']` hides the field. What the SDK sends goes through the system's HTTP stack, off the JavaScript thread, without following redirects and only to Fita's host.
- **The secret key is rejected:** the app's JavaScript ships inside the package, visible to anyone who opens it.
- **Options:** `env`, `release` (default: the app's version), `service` (default: the app's id), `logLevel`, `batch`, `burst` (at most 10,000 logs per 5 s), `ignoreErrors`, `redact`, `beforeSend`, `nativeCrashes: false`, `captureUncaught: false`, `enabled: false`. With `env: 'development'`, it writes what it would send to the console, and sends nothing.

## Device traces

Each one is a trace of its own, with nothing personal in it: no query, header or body, the segment of the path that looks like a token, an e-mail or an id as `[redacted]`, and the screen's name as a template (`/order/:id`, also if the app calls `fita.screen('/order/8123')`).

- **The request:** every `fetch` and `XMLHttpRequest` (and axios), to any address, with the screen it left from, how long it took and the status, or why there was no answer. The `traceparent` still goes only to the `tracePropagationTargets`, with the ids of that span, and there the server's trace is joined to it. JavaScript is told only that a request timed out (`timeout`), that the app gave up (`abort`) or that it failed (`network`): no internet, a name that was not found and a refused certificate all arrive as `network`. A timeout made with an `AbortController` is an `abort`, and the `timeout` of an `XMLHttpRequest` (axios's) is a `network` on Android, where React Native reports it as any other failure.
- **The screen:** from the navigation action (the tap, before React renders) to the second frame after React Navigation puts the new screen in place, which is when it has been drawn; the error is of one or two frames. It uses the event `__unsafe_action__` of the `ref`, which React Navigation offers for debugging: in a version without it, there are no screen times, and nothing else changes. In **Expo Router**, pass the `ref` of `useNavigationContainerRef()` to `init`: the name is the route's file (`/order/[id]`), and inside a folder with a layout of its own only the last part (`/[id]`). The first screen, the one named by hand with `fita.screen`, a change of parameters and a screen the user left before it was drawn have no time to send, and send nothing.
- **The app's start,** measured by the native module until the first drawing of React Native's content. **Cold:** from the birth of the process, once per process. **Warm:** the app had already been drawn in this process; on Android, no activity was left and one is created again (coming back to one that was still there is not a start), and on iOS, the app comes back from the background. The two systems do different work there: compare each one with itself. Nothing is sent when the time isn't sure: a process iOS started ahead of time or born for a notification or a service, the app left before the first drawing, `init` called after it, more than 60 s (10 s for a warm one), and on Android a splash screen in an activity of its own. In an app that is only partly React Native, the start ends when the first React Native screen appears in the activity that opened; if that takes a tap from the user, their time is in it. An app built before the module had this, with a newer JavaScript over the air, sends no starts. The exact rules are in [docs/new-language.md](https://github.com/Transmuta/fita-sdk/blob/main/docs/new-language.md).

**How much is sent** comes from Fita (`GET /v1/app`), asked through the app's `fetch` right after `init` and kept for 5 minutes. Until it answers, up to 30 spans wait in memory; without an answer, or without consent, nothing goes. A failed request always goes, whatever the fraction. If Fita refuses, they stay off until the next launch. **Offline**, once Fita has answered in this launch, they wait on the device with the rest, in a queue of their own; what was left from the last launch goes after the answer in the new one. `fita.consent(false)` deletes what was not sent.

## Versions

React Native **0.76 or later, with the New Architecture** (the module is a TurboModule). As of December 2026, React Native supports the last three versions (0.87, 0.88 and 0.89), and since 0.82 the old architecture no longer exists: a module for it would be extra code only for unsupported versions. 0.76 is the first one with the New Architecture on by default, and the minimum goes down to it because going below the supported versions costs nothing here. `@sentry/react-native` accepts 0.65 and later because it was born before the New Architecture and carries the old path; an app on the old architecture (0.76 to 0.81 with the new one turned off) gets a warning, and the SDK does not start. On Expo, use a development build or `prebuild` (Expo Go does not carry outside native modules).

- **Android:** API 24, React Native's minimum. The Android SDK comes from Maven Central (`sh.fita:fita-android`, with no dependencies).
- **iOS:** 15.1, React Native's minimum, and Xcode 26 (Fita's iOS SDK is a Swift package, which comes in through the Swift Package Manager, React Native's `spm_dependency`).

## The JavaScript source map

In production, the stack comes with the lines of the Hermes file (`index.android.bundle:1:2345`). `dist/symbols.js`, from this package, sends Fita the source map the build already writes, and the stack then has the file, line and function of your own code. The key is the project's **secret** one, in `FITA_KEY`, kept in your CI secrets.

The version has to be **the one the SDK sends with the error**: `versionName` on Android, `CFBundleShortVersionString` on iOS, or the `release` option of `init`, if you use it. That is how Fita finds the map.

**Android**, at the end of `android/app/build.gradle`. The map is sent automatically on every release build that has `FITA_KEY`, and a rejection from Fita fails the build:

```groovy
androidComponents {
    onVariants(selector().withBuildType("release")) { variant ->
        def name = variant.name.capitalize()
        def release = System.getenv("FITA_RELEASE") ?: variant.outputs.first().versionName.get()
        def symbols = tasks.register("fitaSymbols${name}", Exec) {
            workingDir = rootProject.file("..")
            commandLine "node", "node_modules/@fita-sh/react-native/dist/symbols.js",
                "android/app/build/generated/sourcemaps/react/${variant.name}/index.android.bundle.map",
                "--release", release
            onlyIf { System.getenv("FITA_KEY") }
        }
        tasks.configureEach { task ->
            if (task.name == "createBundle${name}JsAndAssets") task.finalizedBy(symbols)
        }
    }
}
```

**iOS**, in Xcode's **Bundle React Native code and images** phase. The first line, before what is already there, asks for the map; the rest goes at the end. Also uncheck **Show environment variables in build log**, because the key is in the environment:

```sh
export SOURCEMAP_FILE="$DERIVED_FILE_DIR/main.jsbundle.map"

# … what React Native already put here …

if [ "$CONFIGURATION" = Release ] && [ -n "$FITA_KEY" ]; then
  "$NODE_BINARY" "$PROJECT_DIR/../node_modules/@fita-sh/react-native/dist/symbols.js" \
    "$SOURCEMAP_FILE" --release "$MARKETING_VERSION"
fi
```

By hand, or in another CI step, call the file from inside the installed package, and never a name through `npx`: outside the project, `npx` would download from npm whatever had that name, with the key in the environment.

```sh
node node_modules/@fita-sh/react-native/dist/symbols.js \
  android/app/build/generated/sourcemaps/react/release/index.android.bundle.map --release 2.14.1
```

Crashes in native iOS code are translated through the dSYMs, with the build phase of the [iOS SDK](https://github.com/Transmuta/fita-swift).

## What it does not do yet

- **Breadcrumbs** (the last steps before the error), which the browser SDK has.

## Development

```sh
pnpm test                                   # in the js/ folder: the tests, with the contract
../e2e/react-native.sh scenario             # the end-to-end test, in an Android emulator (at the repository root)
```

Until `sh.fita:fita-android` is on Maven Central, an app that tests from the repository builds it into a local repository, as the end-to-end test does (`cd android && ./gradlew :fita-android:publishToMavenLocal :fita-android-replay:publishToMavenLocal -Dmaven.repo.local=build/m2`), and adds that repository to the app's `android/build.gradle` (`maven { url = uri(".../android/build/m2"); content { includeGroup("sh.fita") } }`). On iOS, `FITA_SWIFT_PATH=<fita-sdk>/swift npx pod-install` uses the `swift/` folder in place of the published package (React Native 0.84 or later). The steps for the simulator are in `e2e/IOS.md`.

The full documentation is at https://fita.sh/docs/sdk.
