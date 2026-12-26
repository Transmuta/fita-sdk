# Fita for iOS

The [Fita](https://fita.sh) SDK for iOS, in Swift: logs, errors, crashes, Analytics and Flags, with the project's **public** key. No dependencies.

Swift Package Manager: `https://github.com/Transmuta/fita-swift`, product `Fita`, up to the next minor version:

```swift
.package(url: "https://github.com/Transmuta/fita-swift", .upToNextMinor(from: "0.1.0"))
```

```swift
import Fita

@main struct ShopApp: App {
    init() { Fita.start(key: "fita_br_pub_…") }
    var body: some Scene { WindowGroup { RootView() } }
}

Fita.identify(user.id, email: user.email, company: user.company, properties: ["plan": user.plan])
if Fita.flag("pix-installments", fallback: false) { showPixInstallments() }
Fita.track("purchased", ["revenue": 129.9, "order": 88231])
Fita.info("charging order", ["order": 88231])
Fita.captureError(error, ["order": 88231])
Fita.error("payment failed", error) // only a log, with the error and its causes
```

`Fita.init` does not exist because, in Swift, `init` is the initializer: here it is `Fita.start(key:)`. The options go in the block: `Fita.start(key: "…") { $0.env = "staging" }`.

- **By itself:** the screen viewed (every `UIViewController` of the app, through `viewDidAppear`; in SwiftUI, `.fitaScreen("checkout")`; where there is no screen, `Fita.screen("checkout")`), the app's launch (`app.open`) with the startup time, crashes by signal and by Objective-C exception (recorded on the device and sent on the next launch) and the app hanging for more than 2 s.
- **The screen's name:** one that comes from a class loses the suffix (`Activity`, `ViewController`, `Controller`) and goes in lowercase, with a hyphen between the words (`CheckoutActivity` and `CheckoutViewController` are the screen `/checkout`, `OrderDetailViewController` is `/order-detail`); the route the app named (`Fita.screen`, `.fitaScreen`, Flutter's and React Navigation's route) stays as the app wrote it, with the slash in front (`Fita.screen("Checkout")` is `/Checkout`). It is the same rule in the Android, iOS, Flutter and React Native SDKs.
- **swift-log logs:** the separate package `FitaLogging` (`https://github.com/Transmuta/fita-swift-log`), with `LoggingSystem.bootstrap(Fita.logHandler)`. Apple's `os_log`/`Logger` does not allow reading what was written: what matters goes through `Fita.info` or through swift-log.
- **Without internet:** the queue stays on disk (`Library/Caches/sh.fita`, up to 5 MB and 24 h) and goes out when the connection comes back, or on the next launch. When full, `debug` goes first; errors are the last.
- **Flags:** they answer right away, with the user's flags saved for 24 h; only the ones marked as available in the browser and on mobile arrive. `await Fita.ready()` waits for the first fetch. Without internet, the fetch repeats by itself, in 1, 2, 4 s… up to 60 s.
- **The user's properties** (`properties:` in `identify`) only decide the flags with a rule by property. Fita keeps the ones named in `$0.keepProperties = ["plan"]`, and shows them on the person's page. With nobody signed in, `identify(nil)` does nothing.
- **Errors:** the causes (`NSUnderlyingErrorKey`), the errors inside one that gathers several (`NSMultipleUnderlyingErrorsKey`) and the code go with it, in `error.code`; the rest of the `userInfo` never does. `$0.ignoreErrors = ["cancelled"]` keeps out the ones whose message or `Type: message` has the text, and `$0.ignoreErrorExpressions`, the ones a regular expression finds; the crashes too. **The text of a Swift error with no `errorDescription` carries its associated values** (`declined(email: "…")`): give the ones that hold a user's data an `errorDescription`.
- **A loop that logs without stopping** stops at 10,000 logs per 5 s, and one log says how many were dropped. `$0.burst = FitaBurst(max: 500, period: 1)` changes it, and `.off` turns it off. Warnings and errors count apart.
- **The requests:** logs and events gather for 1 s, 100 items or 60 KB (`$0.batch = FitaBatch(interval: 5)`); errors go right away, up to 4 at a time.
- **Consent:** `Fita.start(key: "…") { $0.consent = .pending }` holds Analytics, and writes no id to the device, until `Fita.consent(true)`. Errors and logs always go out.
- **Traces:** with `tracePropagationTargets = ["api.shop.example"]` (a host and its subdomains, `localhost:3001` or the start of an address; `tracePropagationExpressions` takes regular expressions), the `URLSession` requests (`dataTask(with:)`) to the app's API carry the `traceparent`; for the other paths, `Fita.traceparent(for:)`. The span id carries the device's mark, and the server's request stays in the request list. Without a target, no request gets the header.
- **Privacy:** passwords, tokens, cards, CPF and CNPJ become `[redacted]` before sending, after `beforeSend`, by the field name and also in the middle of a text: `?token=…`, `Bearer …`, a JWT and the field of an object the app wrote there (a JSON, `["password": "x"]`, `User(id: 7, password: "x")`). An email address the app writes in a log is sent, and the Fita dashboard masks it; `$0.redact.fields = ["email"]` hides the field. `true`, `false` and a count of tokens (`prompt_tokens: 812`) stay. `$0.redact.allow = ["code"]` lets an exact name through, a credential's included: the value goes in the clear, and the SDK warns. The secret key is rejected: the app goes to anyone's device.
- **It never takes the app down:** no call throws. With Xcode attached, the debugger catches the crash before the SDK.

What is not in this version yet: session replay and taps on buttons.

iOS 15 or newer, Swift 6.2 (Xcode 26) or newer; the support is for the last two major versions of iOS. The full documentation is at https://fita.sh/docs/sdk.

## Symbols (dSYM)

The stack leaves the app as addresses, and what has the functions' names and the lines is the dSYM that Xcode generates in the build. `symbols.sh`, from this package, sends the dSYMs to Fita in a build phase. Only once, on the app's target:

1. Build Phases, **+**, New Run Script Phase, the last one, with:

   ```sh
   "${BUILD_DIR%/Build/*}/SourcePackages/checkouts/fita-swift/symbols.sh"
   ```

2. In the same phase, in **Input Files**, `$(DWARF_DSYM_FOLDER_PATH)/$(DWARF_DSYM_FILE_NAME)/Contents/Resources/DWARF/$(PRODUCT_NAME)`: without it, Xcode may run the script before generating the dSYM.
3. In the same phase, uncheck **Show environment variables in build log**: the key is in the environment.
4. In Build Settings, Release's `DEBUG_INFORMATION_FORMAT` set to **DWARF with dSYM File** (the default) and `ENABLE_USER_SCRIPT_SANDBOXING` set to **No**: the script reads every dSYM in the folder, the frameworks' too.
5. In CI, the project's **secret** key in `FITA_KEY`. It does not go in the app or in the repository.

- **In Debug, it does nothing.** Without `FITA_KEY`, the build on a developer's machine goes on with a warning, and CI's (the `CI` variable) fails.
- **The version** is the app's, `MARKETING_VERSION+CURRENT_PROJECT_VERSION` (`2.14.1+88`), the same one the SDK sends; `FITA_RELEASE` changes it. The stack is found by the binary's UUID, and the version is for the Releases screen.
- **The build fails** with Fita's message when it rejects the file. When Fita is unreachable, the script tries again up to 3 times.
- **Outside Xcode,** the folder goes as an argument: `FITA_KEY=… symbols.sh MyApp.xcarchive/dSYMs`.

It only uses macOS's bash, curl and zip.

## Development

The core (queue, sending, redaction, flags, crash by signal) compiles and is tested on Linux; what belongs to Apple (UIKit, `NSException`, `URLSession` with `traceparent`), only on a Mac.

```sh
swift test                                          # on Linux or on a Mac
(cd fita-swift-log && FITA_SWIFT_LOCAL=1 swift test)
scripts/lint.sh                                     # swift-format and the compiler's warnings as errors (`fix` fixes the style)
scripts/coverage.sh                                 # the tests with the coverage, on Linux, with a floor
scripts/test-symbols.py                             # symbols.sh, with a fake dSYM and a local server
```
