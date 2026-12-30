# sh.fita:fita-android

The [Fita](https://fita.sh) SDK for Android, in Kotlin and in Java: Analytics, errors, logs and Flags, with the project's **public** key, in a package with no dependencies (no AndroidX, no Kotlin: only the Android framework). It requires Android 5.0 (API 21) or later.

```kotlin
// build.gradle.kts
dependencies {
    implementation("sh.fita:fita-android:0.1.0")
    implementation("sh.fita:fita-android-timber:0.1.0") // the app's Timber, if you use it
    implementation("sh.fita:fita-android-okhttp:0.1.0") // the traces of OkHttp's calls, if you use it
    implementation("sh.fita:fita-android-androidx:0.1.0") // the screens of Fragments and Navigation, if you use them
    implementation("sh.fita:fita-android-ndk:0.1.0")    // native code crashes, if the app has C, C++ or Rust
    implementation("sh.fita:fita-android-replay:0.1.0") // the session recording
}
```

An app published with R8 also applies the Gradle plugin, which gives the stack of your errors the names from your code back (**The Gradle plugin**, below).

```kotlin
class ShopApp : Application() {
    override fun onCreate() {
        super.onCreate()
        Fita.init(this, "fita_br_pub_…")
        Timber.plant(FitaTree())
    }
}

Fita.identify(user.id, mapOf("email" to user.email, "properties" to mapOf("plan" to user.plan)))
if (Fita.flag("free-shipping", false)) showFreeShipping()
Fita.track("purchased", mapOf("revenue" to 129.9, "order" to 88231))
Fita.info("charging", mapOf("order" to 88231))
```

In Java it is the same, with `Fita.init(this, "fita_br_pub_…")` and a `Map` in place of `mapOf`. Options go in a `FitaOptions`: `Fita.init(this, FitaOptions().key("fita_br_pub_…").consent("pending"))`.

- **By itself, after `init`:** each `Activity` that appears becomes a screen view (`CheckoutActivity` is the screen `/checkout`), the app launch with the start-up time, the error nobody handled and the main thread blocked for 5 s (the ANR). `Fragment`s and Navigation routes count by themselves with `sh.fita:fita-android-androidx` (**Fragments and Navigation**, below), and anything else goes in with `Fita.screen("checkout")`.
- **The screen name:** what comes from a class loses the suffix (`Activity`, `Fragment`, `ViewController`, `Controller`) and goes in lowercase, with a hyphen between words (`CheckoutActivity` and `CheckoutViewController` are the screen `/checkout`, `OrderDetailViewController` is `/order-detail`); a route the app named (`Fita.screen`, `.fitaScreen`, a Flutter or React Navigation route) stays as the app wrote it, with a leading slash (`Fita.screen("Checkout")` is `/Checkout`). The rule is the same in the Android, iOS, Flutter and React Native SDKs.
- **The error nobody handled** is saved on the device, the SDK tries to send it for up to 2 s, and the app closes as it would without it (the handler that was already there is still called). What did not leave goes on the next launch.
- **Offline**, what the SDK sends waits on the device (up to 5 MB, and 512 KB more of device traces, for up to 24 h, outside the backup) and leaves when the network comes back. When full, `debug` goes first; errors are the last.
- **The error you handled:** `Fita.captureError(e, mapOf("order" to 88231))`. Its cause and the errors gathered in it (`suppressed`) go along, with the codes Android, a database or an HTTP client put on it (`error.code`, `error.errno`, `error.statusCode`…). The same error goes only once, even if it is thrown again and closes the app. `FitaOptions().ignoreErrors("Canceled")` leaves out the ones you do not want, by a piece of the type or the message, or by a `Pattern`.
- **Logs:** `Fita.debug/info/warn/error(message, fields)`, or an error in place of the fields (`Fita.error("payment failed", e)`), and Timber with `sh.fita:fita-android-timber` (`Timber.plant(FitaTree())`). Not `android.util.Log`: there is no way to catch its calls without changing the compiled code, and the whole Logcat mixes in other processes. A loop does not eat your plan: past 10,000 logs in 5 s (warnings and errors count apart from the rest), the ones over it are dropped and one `fita.dropped` log says how many. `burst(1000, 5000)` changes the cap, and `burst(false)` turns it off.
- **Flags:** `Fita.flag(name, fallback)` and `Fita.variant(name, fallback)` answer right away, with the user's flags kept for 24 h; only the ones marked as available in the browser and on mobile arrive. `Fita.ready(5000)` waits for the first fetch (off the main thread, or with a short timeout). The `email`, the `company` and the `properties` of `identify` are for the flag rules; the properties stay out of the person's page, except the ones in `keepProperties("plan")`.
- **Consent:** with `consent("pending")`, no Analytics or device trace leaves and nothing that identifies the device is saved on it until `Fita.consent(true)`. Errors and logs always leave.
- **Traces:** with `sh.fita:fita-android-okhttp`, `OkHttpClient.Builder().addInterceptor(FitaInterceptor("api.shop.com"))` adds the `traceparent` to the calls to the app's API (and only to the hosts you name), and the server's trace starts at the user's tap. A host is `api.shop.com`, `localhost:8080`, `*.shop.com` (the ones under it), the beginning of an address (`https://api.shop.com/v2`) or a `Pattern`. OkHttp and Timber are the app's, within a version range (`[4.9.0,6.0.0)` and `[4.7.1,6.0.0)`).
- **Device traces are turned on in Fita,** in the Analytics settings of the dashboard, without a new version in the store, and are off by default: the app's start, the screens until their first drawing and the requests, also the ones that never reached the server. See **Device traces**, below. `traces(false)` keeps them off.
- **With R8**, the SDK shrinks along with the app and asks for a single rule, which comes inside the package: two similar exceptions do not become a single class, so that the error arrives with the right type. Everything else is still shrunk and renamed.
- **The secret key is rejected:** it cannot be in an APK, which anyone can open.

Passwords, tokens, keys, `authorization` and cookies become `[redacted]` before leaving the app, by the name of the field, in English and in Portuguese (`password`, `senha`), and so do card numbers and Brazilian documents (CPF and CNPJ). `true`, `false` and a count of tokens (`hasPassword`, `prompt_tokens`) go out. In the middle of a text, the same goes for `Bearer …`, a JWT, the value of a parameter like `?token=…`, the field of an object the app wrote there (the `toString` of a data class, of a map or of a `Bundle`, or a JSON), and the SQL that `SQLiteException` puts in its message, with the user's values in it. What a database driver writes leaves too, with no option that lets it through: the password in a connection address (`postgres://shop:[redacted]@db.example/shop`) and the values of the row in the message of an error (`Key (email)=([redacted]) already exists.`), which an app gets from its own server. The query a library logs keeps its shape and loses its values, whether they are written in it or beside it: what Room gives a `QueryCallback`, what Android's SQLite writes in Logcat, and the debug logs of the ORMs of a server. Some values can't be told from the rest, and are sent: one written with no quotes in a query (`where name = ana`), one between double quotes when nothing says that the database is MySQL, parameters logged alone, away from their query (`[ana, 41]`), a `select` with no table after a bracket (`[db] select 'ana', 41`), the names of the fields of a MongoDB document, and what your own code writes in an error or a log. Some secrets can't be told from the rest either: a token known only by its look (`sk_live_…`) with no secret name before it, `Basic …` in the middle of a text, one after a name and a space (`api_key: …`) with fewer than 16 characters or without both a letter and a digit, a parameter right after a parenthesis (`(code=…`), a token that was cut, and an address's password written without encoding it, when it has an `@` before a `/` or starts with a number and a `/`. Emails stay: hide them with `RedactOptions().fields("email")`. `allow("card_brand")` lets an exact name through, even a password's, and then the SDK warns in Logcat; `patterns(false)` turns off only the search for cards and documents in the texts.

Each request takes up to 100 items and 60 KB, once a second, and each log or event up to 8 KB, which is what Fita accepts with the public key: in a larger one, the longest texts are cut. `batch(BatchOptions().intervalMillis(5000))` sends less often, to save battery. A wrong option never stops the app: the SDK uses the default, or the limit, and says so in Logcat (the `fita` tag). The redaction runs on the thread that calls the SDK, before anything is kept, so that a list or a map the app changes right after goes as it was. On an emulator, with the app compiled as the Play Store installs it, an ordinary log takes about 0.02 ms (0.06 ms before Android compiles it), 8 KB of text 0.4 ms, an `insert` of 8 KB 1.4 ms, and one full of secrets 7 ms (18 ms at worst); a debug build is ten times slower, or more. A long text that you log on the main thread takes that time from it. Sending happens on a background thread, over HTTPS with the system's TLS, without following redirects. The full documentation is at https://fita.sh/docs/sdk.

## The Gradle plugin

```kotlin
// the app module's build.gradle.kts
plugins {
    id("com.android.application")
    id("sh.fita.android") version "0.1.0"
}
```

In each variant with R8 (`isMinifyEnabled`), the build puts an id in the app (`assets/fita-symbols.properties`, one line) and sends `mapping.txt` to Fita with the same id, along with the variant's `assemble` and `bundle`. The SDK sends the id in every error, and the stack shows up with the class, the method and the line as you wrote them. In the variants that are not `debuggable`, the native code's `.so` files go too, from before the strip. A debug build without R8 sends nothing.

**The secret key** comes only from the environment: the `FITA_KEY` variable in CI or, without it, the `fitaKey` property (`ORG_GRADLE_PROJECT_fitaKey`). There is no field for it in `build.gradle`, and it never goes into the APK. Through `FITA_KEY`, it also stays out of the configuration cache, of the build cache and of what a build scan reads. Prefer the variable: Gradle 9.5 stores the property (encrypted) in its configuration cache. Do not put it in the repository's `gradle.properties`.

- **Without the key**, the build passes and warns. With `--offline`, too.
- **If the upload fails** (no network, rejected key), the build passes and says what happened, after 3 attempts. To make it stop, use `failOnError`.
- **The configuration cache and the build cache still work:** the id comes from the `applicationId`, the variant and the version, and does not change from one build to the next. Two builds of the same version use the same id, and the `mapping.txt` of the last one counts: raise the `versionCode` for each app you publish, as the Play Store already asks.

```kotlin
fita {
    failOnError = true            // a failed upload breaks the build (default: no)
    uploadNativeSymbols = false   // does not send the .so files
    upload = false                // sends nothing; the id stays in the app
    release = "shop 3"            // only if the app passes another version in FitaOptions.release
    symbolsId = "…"               // a UUID of yours, in place of the derived one
    host = "https://…"            // another ingest host (or the FITA_HOST variable)
}
```

If you publish through another task (a Play Store plugin that does not go through `bundleRelease`), call `./gradlew uploadFitaSymbolsRelease` in CI. The plugin runs in your build and adds nothing to the app, brings no dependencies, and works from Android Gradle Plugin 8.13 to 9.5 (CI tests both ends).

## Device traces

Each one is a trace of its own, with nothing personal in it: no query, header or body, the segment of the path that looks like a token, an email or an id as `[redacted]`, and the screen's name as a template (`/order/:id`, also if the app calls `Fita.screen("order/8123")`).

- **The request:** every call of an `OkHttpClient` with the `FitaInterceptor` (and Retrofit's, which uses it), to any address, with the screen it left from, how long it took until the answer's headers and the status, or why there was no answer: `offline`, `dns`, `tls`, `timeout`, `abort` (the app canceled it) or `network` (anything else). `FitaInterceptor()`, with no address, only measures. The `traceparent` still goes only to the addresses you name, with the ids of that span, and there the server's trace is joined to it. What OkHttp answers from its cache is not a request. Whatever does not go through that client (`HttpURLConnection`, a `WebView`, another library) is not measured.
- **The screen:** from what brings it to its first drawing. An `Activity`, from its creation, and with `sh.fita:fita-android-androidx` a `Fragment`, from the moment it enters, and a route in Compose, from the navigation to the second drawing. The app's work between the tap and that is not in it. The first screen, one you go back to, a page of a `ViewPager2`, one named by hand with `Fita.screen`, one recreated by a rotation and one the user left before it was drawn have no time to send, and send nothing.
- **The app's start,** until the first drawing of the app's content. **Cold:** from the birth of the process, once per process, from Android 7 (API 24) on. **Warm:** the app had already been drawn in this process, no activity was left and one is created again; coming back to one that was still there is not a start. Nothing is sent when the time isn't sure: a process born for a notification, a service or a job, the app left before the first drawing, `init` called after it, more than 60 s (10 s for a warm one). It ends in the first activity that draws something: with a splash screen in an activity of its own, that is the one. To know when the process was born, the package has a `ContentProvider` (`FitaStartProvider`), which provides nothing and only takes note of the time.

**How much is sent** comes from Fita (`GET /v1/app`), asked after `init` and kept for 5 minutes. Until it answers, up to 30 spans wait in memory; without an answer, or without consent, nothing goes. A failed request always goes, whatever the fraction. If Fita refuses, they stay off until the next launch. **Offline**, they wait on the device with the rest, in a queue of their own that never takes the place of an error; what was left from the last launch goes after the answer in the new one. `Fita.consent(false)` deletes what was not sent. `beforeSend` receives each one, with the type `span`.

## Fragments and Navigation

```kotlin
Fita.init(this, "fita_br_pub_…")
FitaScreens.install()
```

With it, the screen is what is in front of the user, and not the `Activity` that holds it. The first of these that exists counts:

1. **The Navigation route**, as its template: `orders/{id}?tab={tab}` is the screen `/orders/{id}`. The arguments never leave the app. A typed destination (`com.shop.Orders.Detail` with an `id`) is `/orders/detail/{id}`, and one with no route counts by its `Fragment`.
2. **The `Fragment`**, by its class: `OrderDetailFragment` is `/order-detail`.
3. **The `Activity`**, as without this package.

An app with `NavHostFragment` needs nothing else. In Compose, the `NavController` belongs to the app, so hand it over where you create it:

```kotlin
val nav = FitaScreens.follow(rememberNavController())
NavHost(nav, startDestination = "orders") { … }
```

An `Activity` and its first `Fragment` or route are one screen. A dialog, a bottom sheet, a `Fragment` without a view, one inside another and the `NavHostFragment` itself are not screens. Rotating the device, or leaving the app and coming back, does not count the screen again. In a `ViewPager2`, only the page in front counts.

Android does not say when a `Fragment` changes through `show()` and `hide()`: call `Fita.screen("search")` there. The same goes for tabs in Compose without Navigation.

Fragment (`[1.3.6,2.0.0)`) and Navigation (`[2.4.0,3.0.0)`) are the app's: the package does not bring in the one your app does not have. With R8, its rule keeps the names of your `Fragment` classes (only the names: what is not used still goes away), because the screen comes from them.

## Session recording

```kotlin
Fita.init(this, "fita_br_pub_…")
FitaReplay.install(this)
```

It shows a visit as a film: the shapes of each screen, where the user touched, which screens they went through and when an error happened. **It is off until you turn it on in Fita,** in the settings of the project, where you also choose the share of the visits, whether the ones with an error always go, only on Wi-Fi, and which screens. The code can only take away: `FitaReplay.ignoreScreens("/pin", "/account/*")` before `install`, and `FitaReplay.off()`. It needs Android 8 (API 26); on an older one, `install` returns `false` and nothing happens. In development nothing is recorded.

**What the picture has.** It is not a copy of the screen with parts of it covered: the SDK draws it from the place of each thing, as flat blocks. No text, image or icon is in it, except in a piece you choose to show (below).

- A text is a bar for each line, in grey or in one of six colours, and its width goes in steps of about seven characters: a short code and a longer one look the same. An image is a rectangle of its average colour.
- A field, a password, a date or number picker, a check box, a switch, a progress bar, a `WebView`, a map, a video or a camera is always the same grey, whatever is in it. So is the place of the keyboard.
- What the user picks is grey too, with the options next to it, because the colour of an option says which one it was: a chip, a segment, a list where one is selected. In Compose, that is what has `selectable` or `toggleable`. Which tab is open only shows when the app says that it is one: a `TabLayout`, a `NavigationBarView` (`BottomNavigationView`), a `TabWidget`, `Role.Tab` in Compose, or a view whose `AccessibilityNodeInfo` has the class name `androidx.appcompat.app.ActionBar$Tab`. A touch on one of them is not told. What the app changes somewhere else because of the answer (the colour of the whole card, another image) is not recognized: put `fita-cover` on it.
- A view that draws by itself is one block, with the colour most of it has. In Compose, what has semantics (a text, a button, a field, an image with a `contentDescription`) is recognized by them; a drawing without any is the box it is in.
- Dialogs, menus and bottom sheets are recorded with the same rules (from Android 10 on; before it, only the `Activity`). A window with `FLAG_SECURE` is one dark block.
- For the colours, the SDK looks at a copy of the window with one point for every 6 dp, in memory, used again for each picture and never written or sent.

**Where the user touched** goes as a place on the screen, with no name of a button. A touch on a key with a single character, on a keypad the app draws, on a web page or on a large drawing doesn't go, and one on the system's keyboard never reaches the SDK. In a dialog, Android doesn't tell the SDK of the touches: `FitaReplay.follow(dialog.window)` does.

**To show a piece as it is,** say so, only for what is the same for every user: `android:tag="fita-show"` in a layout, or `FitaReplay.show(view)`. In Compose, that is a whole `ComposeView` in a layout of views, and not a piece inside it: the SDK can't see what may be drawn over one. The fields inside it stay covered, and so does the whole piece while anything on the screen moves, or when something of the app's may be drawn over it. `fita-cover` (a tag in a layout, a `testTag` in Compose), or `FitaReplay.cover(view)`, does the opposite: that piece is one grey block, with not even its shapes.

**What it costs.** At most one picture a second, and none while the screen stands still. The views are read on the main thread; everything else is on another one, with a low priority. It measures itself, takes fewer pictures on a slow device, on battery saver or a warm one, none on a hot one, and stops for that visit if it is still too much. What was recorded waits with the rest of what the SDK sends, in the same 5 MB, and never takes the place of an error. Wi-Fi only needs the app to have `ACCESS_NETWORK_STATE`; without it, the SDK can't tell, and nothing goes.

**Consent:** without it nothing is recorded, not even in memory, and `Fita.consent(false)` deletes what was not sent. A visit is recorded for up to one hour.

Compose is read through what its own tests use (`RootForTest`). The package is tested with Compose 1.12; if a version doesn't have something it needs, the whole composition becomes one grey block.

## Native code crashes

```kotlin
Fita.init(this, "fita_br_pub_…")
FitaNdk.install()
```

It is a separate package because it carries a `.so` of up to 17 KB per architecture: an app without native code does not need it. The signal that closes the app (`SIGSEGV`, `SIGABRT`, `SIGBUS`, `SIGFPE`, `SIGILL`, `SIGTRAP`, `SIGSYS`) is recorded on the device, with the stack, and sent on the next launch, with the user, the variants, the screen and the version from when the app closed. After recording, the signal goes to whoever had it before: the app closes as it would, and Android writes its stack to Logcat. Inside the signal, nothing allocates memory, takes a lock or calls Java. A handler of the app's own that fixes the error and carries on (like a runtime's, through `siglongjmp`, through `mprotect` or by changing where to continue from) does not become a crash, and does not spoil the record of a real crash that may come later. For that, the SDK uses a real-time signal nobody owns.

For the stack to have names, Fita needs the `.so` files from before the strip: the Gradle plugin sends them. The stack follows the frame pointer, which the NDK keeps by default on ARM (the one in phones). On x86 (the emulator and the Chromebook), it only goes past the first function if your code is built with `-fno-omit-frame-pointer`. What comes from Java, above the native code, does not show up. To turn it off, remove `FitaNdk.install()`.

## Why API 21

Fita's rule is to support every Android that Google still updates, and that is a floor: going below it costs nothing here, because the SDK only uses the framework (`ActivityLifecycleCallbacks` has existed since API 14, and the folder outside the backup since 21). 21 is the minimum of Sentry's SDK for Android: an app that already uses Sentry does not need to raise its own to add Fita. Android's lint checks, in CI, that no SDK call goes past API 21 (`NewApi` as an error), and the end-to-end test runs on an emulator with the current version.

## Running it

```sh
./gradlew testDebugUnitTest lint        # the tests, the contract (contract/ at the root) and the minimum API
./gradlew :fita-android-okhttp:testDebugUnitTest -PokhttpVersion=5.5.1   # with another OkHttp
./gradlew :gradle-plugin:test           # the plugin, in a real app with R8
scripts/native.sh                       # the signal handler, on Linux, without a device
./gradlew -Panalysis compileReleaseJavaWithJavac :gradle-plugin:compileJava   # the analyzer (Error Prone): each warning is an error
./gradlew -Pcoverage coverage :gradle-plugin:coverage                       # the coverage (JaCoCo), with each package's floor
../e2e/android.sh contract              # the contract on a real emulator
../e2e/android.sh native                # the native crash on the emulator, and the stack of each one
../e2e/android.sh screens               # the screens of Fragments and Navigation on the emulator, also with R8
../e2e/android.sh traces                # the device traces on the emulator: screens, requests and why one had no answer
../e2e/android.sh starts                # which launches are a start, against the time Android itself gives
```

`fita-android-ndk` and the end-to-end test app need NDK 27.1.12297006 and CMake 3.22.1 (`sdkmanager "ndk;27.1.12297006" "cmake;3.22.1"`); the build does not download them on its own, and without the NDK those two modules are left out.

The analyzer and the coverage are for development only, and come in on request: the build that publishes runs no third-party code beyond what it already needed. The report is in `build/reports/jacoco/coverage/html`. The coverage is that of the JVM tests: the C code and the app's real life cycle are checked by `scripts/native.sh` and on the device.

Gradle runs through the checked wrapper (the jar and the distribution by their official hash, `scripts/wrapper.sh`), and every dependency goes through the verification in `gradle/verification-metadata.xml`. None was published less than 7 days ago (`scripts/quarantine.sh`), not even the Android Gradle Plugin. The end-to-end test (`e2e/android.sh`, at the root) starts an emulator without a window, installs the app in `e2e/` and runs the scenario's steps against a real Fita.
