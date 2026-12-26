# fita_sh

The [Fita](https://fita.sh) SDK for Flutter, on Android and iOS: Analytics, errors, crashes, logs and Flags, with the project's **public** key, in a package with no third-party dependencies (only the Flutter SDK). It requires Flutter 3.44 (Dart 3.12) or newer.

```sh
flutter pub add 'fita_sh:>=0.1.0 <0.2.0'
```

```dart
import 'package:fita_sh/fita_sh.dart';

Future<void> main() async {
    await Fita.init(key: 'fita_br_pub_…', appRunner: () => runApp(const ShopApp()));
}

MaterialApp(navigatorObservers: [Fita.observer], …);

Fita.identify(user.id, email: user.email, company: user.company);
if (Fita.flag('pix-installments', false)) showPixInstallments();
Fita.track('purchased', {'revenue': 129.9, 'order': 88231});
Fita.info('charging', {'order': 88231});
Fita.captureError(error, stackTrace: stack, fields: {'order': 88231});
Fita.error('payment failed', error); // an error in place of the fields
```

The options go in `FitaOptions`: `Fita.init(key: '…', options: const FitaOptions(env: 'staging', consent: FitaConsent.pending), appRunner: …)`. The `--dart-define` constants (`FITA_KEY`, `FITA_HOST`, `FITA_ENV`, `FITA_RELEASE`, `FITA_SERVICE`, `FITA_LOG_LEVEL`, `FITA_ENABLED`) win over the code.

- **By itself, after `init`:** the screen viewed (each named route of the `Navigator`, through `Fita.observer`; dialogs and menus do not count; the rest, with `Fita.screen('checkout')`), the app's launch (`app.open`) with the startup time, the error nobody handled (`FlutterError.onError` and `PlatformDispatcher.onError`, chained to the ones already there: Flutter shows the error as it would without the SDK), and `print` and `debugPrint` as logs. A line printed as JSON becomes a log with its own level and fields.
- **Native crashes:** the package brings Fita's Android SDK (`sh.fita:fita-android`) and iOS SDK, turned on only for what Dart does not see: the error that takes down the Java part of the app, signals and Objective-C exceptions on iOS, and the main thread being stuck (the ANR on Android, the app hanging for more than 2 s on iOS). The crash is kept on the device and goes out on the next launch, with the user and the variants of the moment of the crash.
- **Call `Fita.init` before anything else in `main`.** With `appRunner`, the app runs in the SDK's zone, which catches `print`; `WidgetsFlutterBinding.ensureInitialized()` called before it, outside the zone, makes Flutter warn that the zones do not match (and `print` is not caught). `print` in code that stays in `main` after `await Fita.init` also runs outside the zone: put that code in `appRunner`.
- **Without internet**, what the SDK sends waits on the device (up to 5 MB, for up to 24 h, outside the backup) and goes out when the network comes back. When full, `debug` goes first; errors are the last.
- **Flags:** `Fita.flag(name, fallback)` and `Fita.variant(name, fallback)` answer right away, with the user's flags saved for 24 h; only the ones marked as available in the browser and on mobile arrive. `await Fita.ready(const Duration(seconds: 5))` waits for the first fetch. After `Fita.close`, the last answers apply.
- **The user's properties** decide flags: `Fita.identify(user.id, properties: {'plan': 'pro'})`. Only the ones named in `keepProperties: ['plan']` are kept in Fita, on the person's page. With nobody signed in (`Fita.identify(user?.id)`), nothing goes.
- **Errors** carry the chain of causes (the error's `cause`), the errors inside a `ParallelWaitError` and the code the system, a plugin or a database gave (`error.code`, `error.errno`, `error.constraint`…). They never carry a `PlatformException`'s `details`, nor the statement and the row's values that sqflite, `sqlite3` and `postgres` write in the text. The same error goes only once. `ignoreErrors: ['Connection closed', RegExp('^timeout')]` keeps the ones you name out, by the message or by `Type: message` (with `--obfuscate`, use the message: the type's name changes).
- **Isolates:** `Fita` works in the isolate that called `init`. An error inside `compute` or `Isolate.run` comes back to who called it, and goes from there; one in an `Isolate.spawn` needs an `onError` port, with `Fita.captureError` on this side.
- **How much goes:** a loop that logs without stopping is cut at 10,000 logs every 5 s, and one log says how many were dropped (`burst: FitaBurst(max: …)`, or `FitaBurst.off`). `batch: FitaBatch(…)` changes how often logs and events go (every second, or 100 items, or 60 KB).
- **Consent:** with `consent: FitaConsent.pending`, nothing from Analytics goes out and nothing that identifies the device is written to it until `Fita.consent(true)`. Errors and logs always go out.
- **Traces:** with `tracePropagationTargets: ['api.shop.example']`, `Fita.traceparent(url)` gives the `traceparent` header for the requests to the app's API, and only for the hosts, the starts of address or the `RegExp` you name. The span id carries the device's mark, and the server's request stays in the request list.
- **The `logging` package:** `fita_sh_logging` connects `Logger.root` to Fita (`FitaLogging.attach()`).
- **The secret key is rejected:** it cannot be in an app, which anyone can open.

Passwords, tokens, keys, `authorization` and cookies become `[redacted]` before sending, after `beforeSend`, by the field name and also in the middle of a text: `?token=…`, `Bearer …`, a JWT and the field of an object the app wrote there (a `jsonEncode`, the `toString` of a map, `User(password: x, id: 7)`). So do CPF, CNPJ and cards. What cannot be a secret stays: `true`, `false` and a count of tokens (`prompt_tokens: 812`). You adjust that with `FitaOptions(redact: FitaRedact(fields: [...], allow: [...], patterns: false))`: `allow` releases any exact name, a credential's included, and the SDK warns; `Bearer …` and a JWT are never released. An email address the app writes in a log is sent, and the Fita dashboard masks it; not to send it, `FitaRedact(fields: ['email'])` hides the field. An error's stack carries the file, the line and the function, never the value of a variable. Sending goes through `dart:io`'s `HttpClient`, with the system's TLS, without following redirects and outside the app's `HttpOverrides`. No call throws an error into the app.

On iOS, the package uses the Swift Package Manager (Fita's iOS SDK has no CocoaPods): turn it on with `flutter config --enable-swift-package-manager` if your Flutter version does not turn it on by itself yet. The full documentation is at https://fita.sh/docs/sdk.

## Why Flutter 3.44

Fita's rule is to support every runtime the project itself still updates, plus 6 months. Flutter only updates the newest stable version, so the floor is the stable version from 6 months ago: 3.44, from May 2026, with Dart 3.12. It is the same floor as `sentry_flutter` 10, and an app that already uses Sentry does not need to upgrade Flutter to add Fita. CI tests on 3.44.0 and on the newest stable version past the 7-day quarantine.

## Symbols

With `--split-debug-info`, the stack leaves the app as addresses, and the names and the lines stay in the `.symbols` files the build writes. Send the files to Fita after the build, in CI, with the project's **secret** key in `FITA_KEY`:

```sh
flutter build appbundle --obfuscate --split-debug-info=build/symbols
FITA_KEY=$FITA_KEY dart run fita_sh:symbols build/symbols
```

- **The version** is the `version:` line of `pubspec.yaml`, or `--release 2.14.1+88` when the build uses `--build-name` and `--build-number`. The stack is found by the build id, and the version is for the Releases screen.
- **The command exits with an error** when Fita rejects a file, and shows Fita's message. When Fita is unreachable, it tries again up to 3 times.
- **On iOS,** the Dart stack is translated by the dSYM of `App.framework`, which goes along with the others through the Xcode build phase: the steps of the [iOS SDK](https://github.com/Transmuta/fita-swift), on the `Runner` target. The command leaves `app.ios-arm64.symbols` out and says why.

Without `--split-debug-info`, the stack already arrives with file and line, and none of this is needed.

## What it does not do yet

- **Session replay** and `FitaBlock`.
- **Breadcrumbs** (the steps before an error).
- **`traceparent` by itself in `http` and Dio, and go_router's screens**: they come in separate packages (`fita_sh_http`, `fita_sh_dio`), with the app's library within a version range. Until then, `Fita.traceparent(url)` and `Fita.screen(name)`.

## Running

```sh
flutter test                      # the tests and the contract (contract/ at the root of the repository)
flutter analyze --fatal-infos
../scripts/coverage.py -v        # the coverage of both packages, with the floor, and the lines without a test
../../e2e/flutter.sh scenario     # the end-to-end test on an Android emulator (e2e/README.md)
```
