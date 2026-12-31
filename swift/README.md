# Fita for iOS

The [Fita](https://fita.sh) SDK for iOS, in Swift: logs, errors, crashes, Analytics and Flags, with the project's **public** key. No dependencies.

Swift Package Manager: `https://github.com/Transmuta/fita-swift`, product `Fita`, up to the next minor version:

```swift
.package(url: "https://github.com/Transmuta/fita-swift", .upToNextMinor(from: "0.2.0"))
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
- **Without internet:** the queue stays on disk (`Library/Caches/sh.fita`, up to 5 MB and 24 h, and 512 KB more for the device traces when they are on) and goes out when the connection comes back, or on the next launch. When full, `debug` goes first; errors are the last.
- **Flags:** they answer right away, with the user's flags saved for 24 h; only the ones marked as available in the browser and on mobile arrive. `await Fita.ready()` waits for the first fetch. Without internet, the fetch repeats by itself, in 1, 2, 4 s… up to 60 s.
- **The user's properties** (`properties:` in `identify`) only decide the flags with a rule by property. Fita keeps the ones named in `$0.keepProperties = ["plan"]`, and shows them on the person's page. With nobody signed in, `identify(nil)` does nothing.
- **Errors:** the causes (`NSUnderlyingErrorKey`), the errors inside one that gathers several (`NSMultipleUnderlyingErrorsKey`) and the code go with it, in `error.code`; the rest of the `userInfo` never does. `$0.ignoreErrors = ["cancelled"]` keeps out the ones whose message or `Type: message` has the text, and `$0.ignoreErrorExpressions`, the ones a regular expression finds; the crashes too. **The text of a Swift error with no `errorDescription` carries its associated values** (`declined(email: "…")`): give the ones that hold a user's data an `errorDescription`.
- **A loop that logs without stopping** stops at 10,000 logs per 5 s, and one log says how many were dropped. `$0.burst = FitaBurst(max: 500, period: 1)` changes it, and `.off` turns it off. Warnings and errors count apart.
- **The requests:** logs and events gather for 1 s, 100 items or 60 KB (`$0.batch = FitaBatch(interval: 5)`); errors go right away, up to 4 at a time.
- **Consent:** `Fita.start(key: "…") { $0.consent = .pending }` holds Analytics and the device traces, and writes no id to the device, until `Fita.consent(true)`. Errors and logs always go out.
- **Traces:** with `tracePropagationTargets = ["api.shop.example"]` (a host and its subdomains, `localhost:3001` or the start of an address; `tracePropagationExpressions` takes regular expressions), the `URLSession` requests (`dataTask(with:)`) to the app's API carry the `traceparent`; for the other ones (`async`, uploads and downloads), `Fita.traceparent(for:)`. The span id carries the device's mark, and the server's request stays in the request list. Without a target, no request gets the header.
- **Device traces:** the app's start, the screens and the requests with their times, when Fita turns them on ([below](#device-traces)).
- **Session recording:** in the product `FitaReplay`, when Fita turns it on ([below](#session-recording)).
- **Privacy:** passwords, tokens, cards, CPF and CNPJ become `[redacted]` before sending, after `beforeSend`, by the field name and also in the middle of a text: `?token=…`, `Bearer …`, a JWT and the field of an object the app wrote there (a JSON, `["password": "x"]`, `User(id: 7, password: "x")`). An email address the app writes in a log is sent, and the Fita dashboard masks it; `$0.redact.fields = ["email"]` hides the field. `true`, `false` and a count of tokens (`prompt_tokens: 812`) stay. `$0.redact.allow = ["code"]` lets an exact name through, a credential's included: the value goes in the clear, and the SDK warns. In a text, some secrets can't be told from the rest, and are sent: a token known only by its look (`sk_live_…`), a `Basic …` in the middle of a sentence, a short word after a secret's name and a space (`password: hunter2x9 for ana`), and one that was cut. The secret key is rejected: the app goes to anyone's device.
- **It never takes the app down:** no call throws. With Xcode attached, the debugger catches the crash before the SDK.

What is not in this version yet: taps on buttons as events.

iOS 15 or newer, Swift 6.2 (Xcode 26) or newer; the support is for the last two major versions of iOS. The full documentation is at https://fita.sh/docs/sdk.

## Device traces

How long the app took to open, each screen to appear and each request to answer, on the person's device. They are **off** until you turn them on in Fita, in the project's settings, where you also choose what share of them to send: the app picks up the change within 5 minutes of use, without a new version in the store. There is nothing to add to the app. `$0.traces = false` keeps them off for good, and in `development` they never go.

- **`app.start`:** cold, from the birth of the process to the first drawing of the app's content; warm, from coming back from the background to the next drawing. A process that iOS started ahead of time, or for something in the background, has no cold start, and neither does an app that calls `Fita.start` after it is already on the screen: call it in the `init` of the `App`, or in `didFinishLaunching`.
- **`screen`:** from when iOS begins to bring it (`viewDidLoad`, or `viewWillAppear` if it was already loaded) until it is drawn. It covers every `UIViewController` of the app and, in SwiftUI, the `.fitaScreen` of a screen that is pushed or presented. A SwiftUI view swapped in place and a screen named by hand (`Fita.screen`) have no time: nobody says when they began. The app's first screen is in `app.start`. `$0.screens = false` also turns off the `UIViewController` ones.
- **`request`:** what the app asks for with `URLSession`, by `dataTask`, by the `async` methods (`data(for:)`, `data(from:)`), an upload or a download, from going out to the end of the answer, with the status or why there was none: `offline`, `dns`, `tls`, `timeout`, `network` or `abort`. One that was going on when the app left the screen or came back is left out, because iOS stops the app in the middle, and so is one the app paused (`suspend()`). Sockets and streams are not measured. A certificate the app itself refuses counts as `abort`.
- **What goes:** the address without the query, the user and the password, and with the parts that look like a secret or an email as `[redacted]`; the method, the status and the screen. Never a body or a header. Everything still goes through `beforeSend` (`item.kind == .span`, with `name` and `attributes`) and the redaction.
- **With the server's trace:** a `dataTask` to one of the `tracePropagationTargets` carries the ids of its own span, and Fita shows both together. A request with a `traceparent` of the app's own keeps it. In the `async` methods, the uploads and the downloads, the SDK only sees the request when it is already made, and nothing can be added to it: they become spans **without the link** to the server's trace. To have it, put the header in, a new one for each request:

  ```swift
  var request = URLRequest(url: url)
  request.setValue(Fita.traceparent(for: url), forHTTPHeaderField: "traceparent")
  let (data, _) = try await URLSession.shared.data(for: request)
  ```

- **How many:** the share you chose is drawn per trace; a request that failed (5xx, or no answer) always goes. They leave every 5 s, in a queue of their own that never takes the place of an error. Without consent, nothing is asked or measured, and taking it back deletes the ones waiting.

## Session recording

It is a product of its own, `FitaReplay`, in the same package: an app that doesn't add it doesn't carry it. In Xcode, add it to the target beside `Fita`; in a `Package.swift`, `.product(name: "FitaReplay", package: "fita-swift")`.

```swift
import Fita
import FitaReplay

Fita.start(key: "fita_br_pub_…")
FitaReplay.install()
```

It shows a visit as a film: the shapes of each screen, where the user touched, which screens they went through and when an error happened. **It is off until you turn it on in Fita,** in the settings of the project, where you also choose the share of the visits, whether the ones with an error always go, only on Wi-Fi, and which screens. The code can only take away: `FitaReplay.ignoreScreens("/pin", "/account/*")` before `install`, and `FitaReplay.off()`. In development nothing is recorded.

**What the picture has.** It is not a copy of the screen with parts of it covered: the SDK draws it from the place and the colour of each view, as flat blocks, and never looks at the screen. No text, image or icon is in it, except in a piece you choose to show (below).

- A text is a bar for each line, in grey or in one of six colours, and its width goes in steps of about seven characters: a short code and a longer one look the same. An image is a rectangle, always of the same shade, whatever is in it.
- A field, a password, a view that takes the keyboard (`UIKeyInput`), a date picker, a switch, a slider, a progress bar, a web page, a map, a video or a camera is always the same grey, whatever is in it. So is the place of the keyboard.
- What the user picks is grey too, with the options next to it, because the colour of an option says which one it was: a segmented control, a list where a row is selected or has a check mark, controls side by side with one `isSelected` or with the accessibility trait `.selected`. Which tab is open only shows in a `UITabBar`, or in a view with the trait `.tabBar`. A touch on an option is not told. What the app changes somewhere else because of the answer is not recognized: cover it (below).
- A view that draws by itself (`draw(_:)`, a layer of its own) is one block.
- **SwiftUI doesn't say what is in a screen**, so a screen in it is one block, with the navigation bar, the tab bar, the fields and the other things that UIKit draws in it, and no touch in it is told: which screens the user went through and the errors are all there. An app made only of SwiftUI gets little from the pictures.
- Alerts, sheets and other windows of the app are recorded with the same rules.

**Where the user touched** goes as a place on the screen, with no name of a button. A touch on a key with a single character, on a keypad the app draws, on a web page or on a large drawing doesn't go, and neither does one on the system's keyboard.

**To show a piece as it is,** say so, only for what is the same for every user: `FitaReplay.show(view)`, or the accessibility identifier `fita-show` in a storyboard. For SwiftUI, that is the `view` of a whole `UIHostingController`. The fields inside it stay covered, and so does the whole piece while anything on the screen moves; at most four show in a picture. `FitaReplay.cover(view)`, or `fita-cover`, does the opposite: that piece is one grey block, with not even its shapes.

**What it costs.** At most one picture a second, and none while the screen stands still. The views are read on the main thread; everything else is on another one, with a low priority. It adds up all that it spends, sending included, and takes fewer pictures to stay within 4% of one core; on Low Power Mode or a warm device, one every 3 seconds; on a hot one, none; and it stops for that visit if it is still too much. What was recorded waits with the rest of what the SDK sends, in the same 5 MB, and never takes the place of an error.

**Consent:** without it nothing is recorded, not even in memory, and `Fita.consent(false)` deletes what was not sent. A visit is recorded for up to one hour. When the app closes by a signal (which is how Swift's own errors end it, like an index out of range), the last seconds of the recording are lost: they are only in memory.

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

The core (queue, sending, redaction, flags, crash by signal) compiles and is tested on Linux; what belongs to Apple (UIKit, `NSException`, `URLSession` with `traceparent`), only on a Mac. The rules of the device traces (`AppStart`, `ScreenTimes`, `Tracing`) are in the core; `Sources/Fita/Apple` only tells them what iOS said. In the same way, what is covered in the session recording, and all the rest of it, is in `Sources/FitaReplay`, tested without a phone; its `Apple` folder says what each view is and draws the blocks.

```sh
swift test                                          # on Linux or on a Mac
(cd fita-swift-log && FITA_SWIFT_LOCAL=1 swift test)
scripts/lint.sh                                     # swift-format and the compiler's warnings as errors (`fix` fixes the style)
scripts/coverage.sh                                 # the tests with the coverage, on Linux, with a floor
scripts/test-symbols.py                             # symbols.sh, with a fake dSYM and a local server
```
