# Fita SDKs

The packages that send logs, errors, traces, metrics and events to [Fita](https://fita.sh) and read feature flags. One contract, the same in every language, documented at https://fita.sh/docs/sdk.

| Where | Package | Folder | Status |
|---|---|---|---|
| Node.js | `@fita-sh/node` and `@fita-sh/node-tracing` (traces) | `js/packages/node`, `js/packages/node-tracing` | published on npm (0.2.0) |
| Browser | `@fita-sh/browser`, and `@fita-sh/browser-replay` (session replay) | `js/packages/browser`, `js/packages/browser-replay` | published on npm (0.2.0) |
| Browser, without npm | the site tag, with the version and the integrity hash, copied from the connect data page (Conectar dados) in Fita: the two above in a single file | `js/packages/tag` | ready, served by Fita |
| Python | `fita-sh` and the extra `fita-sh[tracing]` | `python` | published on PyPI (0.1.1) |
| Elixir | `fita_sh`, and `fita_sh_tracing` (traces) | `elixir/fita_sh`, `elixir/fita_sh_tracing` | published on Hex (0.1.0) |
| PHP | `fita-sh/fita`, and `fita-sh/fita-tracing` (traces), through the mirrors `fita-php` and `fita-php-tracing` | `php/fita`, `php/fita-tracing` | published on Packagist (0.1.0) |
| Ruby | `fita-sh`, and `fita-sh-tracing` (traces) | `ruby/fita-sh`, `ruby/fita-sh-tracing` | published on RubyGems (0.1.0) |
| Go | `fita.sh/go` (with `fitahttp` and `fitasql`), `fita.sh/go/tracing` (traces) and the integrations `fitazap`, `fitazerolog`, `fitagin` and `fitaecho`, through the mirror `fita-go` (one tag per module: `v0.1.0`, `tracing/v0.1.0`, `fitazap/v0.1.0`…) | `go`, `go/tracing`, `go/fita*` | published (0.1.0) |
| JVM (Java and Kotlin) | `sh.fita:fita`, and `sh.fita:fita-tracing` (traces), `fita-logback`, `fita-log4j2`, `fita-spring-boot-starter` and `fita-ktor` (integrations), on Maven Central | `java/fita`, `java/fita-tracing`, `java/fita-logback`, `java/fita-log4j2`, `java/fita-spring-boot-starter`, `java/fita-ktor` | published on Maven Central (0.1.0) |
| iOS (Swift) | `Fita`, `FitaReplay` (the session recording, in the next version), and `FitaLogging` (the swift-log handler), through the mirrors `fita-swift` and `fita-swift-log` | `swift`, `swift/fita-swift-log` | published (0.1.0); passes its tests and the end-to-end scenario on the simulator in CI |
| .NET | `FitaSh`, `FitaSh.Extensions.Logging` (the `ILogger`), `FitaSh.AspNetCore` and `FitaSh.Tracing` (traces) | `dotnet/src/*` | published on NuGet (0.1.0) |
| Android | `sh.fita:fita-android`, and `sh.fita:fita-android-timber` (Timber), `sh.fita:fita-android-okhttp` (the `traceparent` in OkHttp), `sh.fita:fita-android-androidx` (the screens of Fragments and Navigation, in the next version), `sh.fita:fita-android-replay` (the session recording, in the next version), `sh.fita:fita-android-ndk` (native code crashes) and the Gradle plugin `sh.fita.android` (the `mapping.txt` and the `.so` files), on Maven Central | `android/fita-android`, `android/fita-android-timber`, `android/fita-android-okhttp`, `android/fita-android-androidx`, `android/fita-android-replay`, `android/fita-android-ndk`, `android/gradle-plugin` | published on Maven Central (0.1.0) |
| Flutter (Dart) | `fita_sh` (with the Android and iOS SDKs inside, for native crashes), `fita_sh_logging` (the `logging` package), and `fita_sh_replay` (the session recording, in the next version), on pub.dev | `flutter/fita_sh`, `flutter/fita_sh_logging`, `flutter/fita_sh_replay` | published on pub.dev (0.1.0); passes the end-to-end scenario on the iOS simulator in CI |
| React Native | `@fita-sh/react-native` (with the Android and iOS SDKs inside, for native crashes), and `@fita-sh/react-native-replay` (the session recording, in the next version), on npm | `js/packages/react-native`, `js/packages/react-native-replay` | published on npm (0.1.0); passes the end-to-end scenario on the iOS simulator in CI |

How a new language gets in, and when it is ready: `docs/new-language.md`.

## How the repository works

- **`contract/`**: the cases every SDK has to pass. `flags.json` is computed by Fita's API, and every SDK that decides flags on the server has to reach the same answer in all of them.
- **One folder per language**, with that language's tools. PHP, Go and Swift need the package at the root of a repository, so they get read-only mirrors (`fita-php` and `fita-php-tracing`, `fita-go`, `fita-swift` and `fita-swift-log`), which CI updates.
- **A package only goes out through CI**, with a person's approval, and never from someone's machine. See `SECURITY.md` and `docs/publishing.md`.
- **What an update may change**: a patch never changes behavior; while in 0.x, a minor version may, and says so under **Breaking** in the language's `CHANGELOG.md`. The install text pins a range that takes only patches. See `docs/versioning.md`.

## Running (JS)

```sh
cd js
pnpm install
pnpm test      # includes the flags contract
pnpm check     # types
pnpm build
```
