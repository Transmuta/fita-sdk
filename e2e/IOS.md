# The iOS end-to-end test on the simulator

`e2e/ios.sh` runs the mobile scenario (`README.md`, "On mobile") with the core of the SDK in a Swift executable, on Linux or on a Mac: it proves the sends, the queue, the redaction, the flags, swift-log and the crash recorded and sent on the next launch. What only exists on iOS (the `UIViewController` counted by itself, the real `NSException`, the app's life cycle) needs the simulator. This is the step by step for anyone with a Mac.

## What you need

- macOS with Xcode 26 or newer (`xcode-select -p` points to it) and an iPhone simulator installed (Xcode > Settings > Components);
- a test Fita running, with a project that accepts logs from mobile (in the project settings) and two flags on for everyone in the `production` environment: `new-checkout`, marked as available in the browser and on mobile, and `internal-limit`, without the mark;
- the project's **public** key (`fita_br_pub_…`) and the ingest host. A Fita running on the Mac itself works with `http://127.0.0.1:<port>`: the simulator uses the Mac's network.

## Running

From the root of the repository:

```sh
export FITA_PUBLIC_KEY=fita_br_pub_…
export FITA_HOST=http://127.0.0.1:<ingest port>
export FITA_RELEASE=run$(date +%s)        # marks everything this run sends

e2e/ios-simulator.sh scenario && e2e/ios-simulator.sh crash && e2e/ios-simulator.sh reopen
```

`FITA_SIMULATOR="iPhone 17"` chooses the device (the default is the first iPhone available). `scenario` builds the test app (`swift/e2e`, target `FitaE2EApp`) for the simulator, wraps it in an `.app`, installs it (`sh.fita.e2e`) and runs it; each step opens the app, which says `FITA_E2E_RESULT 0` when every answer from the SDK was the expected one. `crash` raises an `NSException` on the main thread: the app closes, and the crash has to be left in the app's `Library/Caches/sh.fita/crash`. `reopen` opens the app again, which sends the crash. All three exit with 0.

With Fita's automatic check (the one that sets up the account and checks through the dashboard), swap the executable for the simulator with `SDK_IOS_SIMULATOR=1` in its environment: `e2e/ios.sh` hands over to this script.

## What has to show up in Fita

Filtering by the run (`FITA_RELEASE`):

- in Logs, `charging order` with the user `u_4932`, `flag.new-checkout` = `on`, the password and the CPF as `[redacted]`, and `order 88231 confirmed`, which came from swift-log (`logger` = `shop`);
- in Errors, `gateway down <run>` (with the cause `database timeout`) and `unhandled crash <run>`, the crash, of type `NSInternalInconsistencyException`, with the stack as addresses;
- in People (Pessoas), `u_4932` with the company `Shop X`, the email masked (`an***@example.com`), the screen `/checkout` viewed and the event `purchased` of 129.90;
- in Flags, the exposure of `new-checkout` with 1 person in the variant `on`, and none for `internal-limit`;
- and in the event `app.open`, the app's launch with the startup time (`start_ms`).

If something does not show up, run the step again and look at the output: the SDK only writes to the console with `[fita]` in front, and the test app says what did not match.

## The symbols (dSYM)

`swift/symbols.sh` was tested on Linux, with a fake dSYM. On the Mac, what only Xcode does is still to be proven. Besides the environment above, the project's **secret** key:

```sh
export FITA_KEY=fita_br_sec_…
unset FITA_RELEASE        # here the app's version applies
```

1. **The script in macOS's bash:** `swift/scripts/test-symbols.py`. It ends with `OK`.
2. **A new app:** in Xcode, File > New > Project > App (SwiftUI), `ShopTest`. In Package Dependencies, Add Local, the `swift/` folder of this repository, product `Fita`.
3. **The code**, in place of `ShopTestApp.swift`, with the public key and the host of the test Fita:

   ```swift
   import Fita
   import SwiftUI

   struct OutOfStock: Error {}
   func placeOrder() throws { throw OutOfStock() }

   @main struct ShopTestApp: App {
       init() { Fita.start(key: "fita_br_pub_…") { $0.host = "http://127.0.0.1:<port>" } }
       var body: some Scene {
           WindowGroup {
               Button("handled error") { do { try placeOrder() } catch { Fita.captureError(error) } }
               Button("crash") { let list: [Int] = []; print(list[1]) }
           }
       }
   }
   ```

   In `Info`, App Transport Security Settings > Allows Local Networking = YES.
4. **The build phase**, following the steps in `swift/README.md`, "Symbols (dSYM)". With the local package, the script's path is this repository's: `"<the repository folder>/swift/symbols.sh"`.
5. **The build**, from the terminal, so that `FITA_KEY` and `FITA_HOST` reach the script:

   ```sh
   xcodebuild -project ShopTest.xcodeproj -scheme ShopTest -configuration Release -sdk iphonesimulator \
     -destination "platform=iOS Simulator,name=${FITA_SIMULATOR:-iPhone 17}" -derivedDataPath build \
     DEBUG_INFORMATION_FORMAT=dwarf-with-dsym | tee build.log
   ```

   Check:
   - [ ] the log says `[fita] dSYMs.zip: ready (version 1.0+1)`;
   - [ ] the key is not in the log: `grep -c "$FITA_KEY" build.log` gives 0;
   - [ ] again with `FITA_KEY=$FITA_PUBLIC_KEY` in front of `xcodebuild`, the build fails with `is the public one`;
   - [ ] again with `-configuration Debug` and without `DEBUG_INFORMATION_FORMAT`, the log says `does not generate a dSYM: nothing to send`.
6. **The error:** install and open the app without Xcode attached, tap "handled error", then "crash", and open it again:

   ```sh
   xcrun simctl install booted build/Build/Products/Release-iphonesimulator/ShopTest.app
   xcrun simctl launch booted <the app's bundle id>
   ```

   Check in Errors:
   - [ ] both errors have the stack with `ShopTestApp.swift` and the line, not addresses;
   - [ ] the line of the first is the one with the `catch` (Swift does not keep where the error was created), and that of the second, the one with `list[1]`;
   - [ ] in Releases (Versões), `1.0+1` shows the files.
7. **The archive:** the same with `xcodebuild archive -project ShopTest.xcodeproj -scheme ShopTest -destination 'generic/platform=iOS' -archivePath build/ShopTest CODE_SIGNING_ALLOWED=NO`.
   - [ ] the log says `ready`;
   - [ ] with `echo "${BUILD_DIR%/Build/*}"` in the build phase, the path is the one of the folder that has `SourcePackages`, in the build and in the archive: it is where the README says to find the script in an app with the published package.

If step 5 says it found no `.dSYM`, the phase's Input Files is missing or wrong; if it says `Operation not permitted`, `ENABLE_USER_SCRIPT_SANDBOXING` is still set to Yes.

## React Native

`@fita-sh/react-native` has its own test app in `js/packages/react-native/e2e` (the same as Android's, with the `ios/` folder from the React Native template), and the same scenario. The automatic end-to-end test runs on the Android emulator (`e2e/react-native.sh`); on the Mac, the steps on the simulator are these, from the root of the repository, with the same environment as above:

```sh
(cd js && pnpm install --frozen-lockfile && pnpm --filter @fita-sh/react-native build)
cd js/packages/react-native/e2e
pnpm install --frozen-lockfile
mkdir -p generated && node -e 'console.log(JSON.stringify({ key: process.env.FITA_PUBLIC_KEY, host: process.env.FITA_HOST, release: process.env.FITA_RELEASE }))' > generated/config.json
# the iOS SDK from the swift/ folder, until the Swift package is out (React Native 0.84 or newer)
(cd ios && FITA_SWIFT_PATH="$(cd ../../../../../swift && pwd)" USE_FRAMEWORKS=dynamic pod install)
xcodebuild -workspace ios/FitaScenario.xcworkspace -scheme FitaScenario -configuration Release \
  -sdk iphonesimulator -destination "platform=iOS Simulator,name=${FITA_SIMULATOR:-iPhone 17}" -derivedDataPath ios/build
xcrun simctl install booted ios/build/Build/Products/Release-iphonesimulator/FitaScenario.app

# each step: the app opens with -step (the JavaScript reads it through Settings), and the result goes to the system log
xcrun simctl spawn booted log stream --style compact --predicate 'eventMessage CONTAINS "FITA_E2E"' &
xcrun simctl launch --terminate-running-process booted sh.fita.scenario.rn -step scenario
xcrun simctl launch --terminate-running-process booted sh.fita.scenario.rn -step crash    # without Fita running: the app closes
xcrun simctl launch --terminate-running-process booted sh.fita.scenario.rn -step reopen   # with Fita running
```

Each step says `FITA_E2E {"step": …, "ok": true, …}` when every answer from the SDK was the expected one. In `crash`, the JavaScript error reaches iOS as an `RCTFatalException`, the app closes, and the error is left in the app's `Library/Application Support/sh.fita.react-native/queue-errors` (`xcrun simctl get_app_container booted sh.fita.scenario.rn data`); the iOS SDK does not send that exception again, because JavaScript already sent the error with its own stack. In Fita, the same as the list above, with the screen `/Checkout` coming from React Navigation. This path was written without a Mac at hand: whatever does not match is to be fixed here.

**The JavaScript source map.** With `FITA_KEY` (the secret one) in the environment, the map of the iOS build and its upload:

1. put `SOURCEMAP_FILE=$PWD/ios/build/main.jsbundle.map` at the end of the `xcodebuild` above and build again;
2. `node ../dist/symbols.js ios/build/main.jsbundle.map --release "$FITA_RELEASE"` (the test app sends the run as its version).

Check:
- [ ] the command says `[fita] main.jsbundle: ready`;
- [ ] in Errors, both errors of the run have the stack with `steps.js` and the line, not `main.jsbundle:1:…`.
