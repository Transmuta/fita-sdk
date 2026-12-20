# The Flutter end-to-end test on the iOS simulator

`e2e/flutter.sh` runs the mobile scenario (`e2e/README.md`, "On mobile") on an Android emulator. The same test app runs on the iOS simulator, with the iOS part of `fita_sh` (Fita's iOS SDK, for crashes and app hangs). This is the step by step for anyone with a Mac; Fita's automatic check still only calls Android.

## What you need

- macOS with Xcode 26 or newer and an iPhone simulator (Xcode > Settings > Components);
- the Flutter in `flutter/.tool-versions` (asdf, or the official archive checked by its hash, as in `flutter/scripts/flutter.sh`), with the Swift Package Manager turned on: `flutter config --enable-swift-package-manager`;
- a test Fita running, as in `e2e/IOS.md` at the root: a project that accepts logs from mobile and the two flags (`new-checkout`, marked for the browser and mobile, and `internal-limit`, without the mark), with the **public** key and the ingest host (`http://127.0.0.1:<port>`: the simulator uses the Mac's network).

## Building the app

The test app only has the Android folder in the repository. On the Mac, generate the iOS one once and allow HTTP only for the machine itself:

```sh
cd flutter/e2e
flutter create --platforms ios --org sh.fita --project-name fita_scenario .
/usr/libexec/PlistBuddy -c 'Add :NSAppTransportSecurity:NSAllowsLocalNetworking bool true' ios/Runner/Info.plist
```

Dart's `main` reads the step from the arguments (`step=…`, `key=…`, `host=…`, `release=…`). On iOS, replace the `MethodChannel('scenario')` behind `result` with a `print` (the simulator's console) or add the channel in `AppDelegate.swift`, writing the result to `Documents/result.txt`; `crashNative`, on iOS, is an `NSException(name: .internalInconsistencyException, reason: message).raise()` on the main thread.

## Running

On the simulator, Flutter only runs Debug: the stack comes out with file and line. The one from compiled Dart is in **Symbols**, below, on a device.

```sh
# the iOS SDK from the swift/ folder here, not the published one; open Xcode from this terminal, so that it sees the variable
export FITA_SWIFT_LOCAL=1
export FITA_PUBLIC_KEY=fita_br_pub_…
export FITA_HOST=http://127.0.0.1:<ingest port>
export FITA_RELEASE=run$(date +%s)

cd flutter/e2e
flutter run -d "iPhone 17" --dart-entrypoint-args="step=scenario,key=$FITA_PUBLIC_KEY,host=$FITA_HOST,release=$FITA_RELEASE"
```

For `crash`, turn off the Mac's network until the app writes the result; the Dart error stays in the app's `Library/Caches/sh.fita.flutter/errors` (`xcrun simctl get_app_container booted sh.fita.fitaScenario data`), and the crash from the `NSException`, in `Library/Caches/sh.fita/crash`. Turn the network on and run `reopen`: both leave the device.

## What has to show up in Fita

Filtering by the run (`FITA_RELEASE`): in Logs, `charging order` with the user `u_4932`, `flag.new-checkout` = `on`, the password and the CPF as `[redacted]`, and `order 88231 confirmed` (`logger` = `print`); in Errors, `gateway down <run>` (with the cause `database timeout`), `unhandled crash <run>` (the Dart one) and the crash from the `NSException`; in People (Pessoas), `u_4932` with the company `Shop X`, the email masked, the screen `/checkout` and the event `purchased` of 129.90; in Flags, only the exposure of `new-checkout`; and `app.open` with `start_ms`.

## Symbols

The Dart stack on iOS is translated by the dSYM of `App.framework`, not by `app.ios-arm64.symbols`: the `build_id` that Dart writes in the stack is the UUID of `App`. This was written without a Mac, and it is what is left to check. With the **secret** key in `FITA_KEY`:

1. In `ios/Runner.xcworkspace`, target `Runner`, add the build phase from `swift/README.md`, "Symbols (dSYM)", with the path of this repository: `"$SRCROOT/../../../swift/symbols.sh"`.
2. Build for a device, which is where Dart goes compiled (the simulator only runs Debug):

   ```sh
   flutter build ios --release --split-debug-info=build/symbols | tee build.log
   ```

3. Run `scenario` on that device, with `FITA_HOST` set to the machine's address on the network. It needs HTTPS: a tunnel to the ingest port.

Check:
- [ ] the build says `[fita] dSYMs.zip: ready`, and `grep -c "$FITA_KEY" build.log` gives 0;
- [ ] there is an `App.framework.dSYM` among the build's dSYMs (`find build/ios -name '*.dSYM'`);
- [ ] its UUID is the `build_id` in the stack: `dwarfdump --uuid <the dSYM>` and the `debug_id` of the image in the occurrence's JSON, in Errors;
- [ ] `gateway down <run>` has the stack with `main.dart` and the line;
- [ ] `dart run fita_sh:symbols build/symbols` says that `app.ios-arm64.symbols` was not sent, and why, and exits with 1.

If the UUID does not match the `build_id`, keep the header of the stack (the lines before `#00`) and the `dwarfdump --uuid`: it is `images()` in `lib/src/stack.dart` that changes.
