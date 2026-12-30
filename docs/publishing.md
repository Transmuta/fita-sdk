# How a package is published

CI builds and checks, and a person publishes, with the last click. Nothing goes out by itself, and GitHub's **Run workflow** button only rehearses.

## Day to day

1. **Rehearse.** In Actions, choose `publish-<language>` and press **Run workflow**. It builds and checks the packages, and keeps the result for download. It never publishes.
2. **Bump the version** through a PR, in every place the language has it, the install text in the READMEs included. `scripts/publish/versions.py <language>` says whether one was left behind. The packages on the same row of the table below go out together, with the same version. In the same PR, the `## [Unreleased]` section of the language's `CHANGELOG.md` gets the number and the date (`## [0.3.0] - 2026-12-24`); `scripts/publish/changelog.py <language> <version>` says whether it is in order.

   **Which number.** A patch (`0.2.0` to `0.2.1`) only fixes: an app that updates sees no change in what it relies on, and its `CHANGELOG.md` entry has no **Breaking** section (the gate refuses one). While in `0.x`, a minor version (`0.2.0` to `0.3.0`) may change behavior, and its entry has a `### Breaking` section that lists what changes and how to move, or says `- None.` on purpose (the gate refuses it without one). The same goes for any major version from `1.0.0` on. The READMEs pin a range that only takes patches, so an app only gets a minor version when someone changes the range: the promise is in [versioning.md](versioning.md).

3. **Run the end-to-end test** of the language (`e2e/README.md`) against a real Fita. A package only goes out after it.
4. **Create the tag** on the commit on `main`:

   | Folder                      | Tag                                                | Workflow                   | Where it goes     |
   | --------------------------- | -------------------------------------------------- | -------------------------- | ----------------- |
   | `js/`, Node and the browser | `js-v1.2.3`                                        | `publish-js.yml`           | npm               |
   | `js/packages/react-native`  | `react-native-v1.2.3`                              | `publish-react-native.yml` | npm               |
   | `python/`                   | `python-v1.2.3`                                    | `publish-python.yml`       | PyPI              |
   | `ruby/`                     | `ruby-v1.2.3`                                      | `publish-ruby.yml`         | RubyGems          |
   | `elixir/`                   | `elixir-v1.2.3`                                    | `publish-elixir.yml`       | Hex               |
   | `dotnet/`                   | `dotnet-v1.2.3`                                    | `publish-dotnet.yml`       | NuGet             |
   | `java/`                     | `java-v1.2.3`                                      | `publish-java.yml`         | Maven Central     |
   | `android/`                  | `android-v1.2.3`                                   | `publish-android.yml`      | Maven Central     |
   | `flutter/`                  | `fita_sh-v1.2.3` and then `fita_sh_logging-v1.2.3` and `fita_sh_replay-v1.2.3` | `publish-flutter.yml`      | pub.dev           |
   | `php/`, `go/`, `swift/`     | `php-v1.2.3`, `go-v1.2.3`, `swift-v1.2.3`          | `publish-mirrors.yml`      | each one's mirror |

5. **Publish.** CI stops and waits for you. Look first at what the `build` job kept:

   | Registry          | The last click                                                                                                                                                                           |
   | ----------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
   | npm               | approve on GitHub, and then on npmjs.com, **Staged Packages** > **Approve**, with 2FA                                                                                                    |
   | Maven Central     | approve on GitHub, and then on central.sonatype.com, **Deployments** > **Publish**                                                                                                       |
   | Hex               | approve on GitHub, and then on hex.pm, **Staged releases**. The very first time, `fita_sh_tracing` is refused until `fita_sh` is approved there: approve it and run the failed job again |
   | NuGet             | download **packages** on GitHub and upload each `.nupkg` on nuget.org, **Upload**, with `FitaSh` first                                                                                   |
   | PyPI and RubyGems | the approval on GitHub: the sites have no upload button                                                                                                                                  |
   | pub.dev           | the approval on GitHub: the site has no upload button. The first version goes out by hand                                                                                                |
   | PHP, Go and Swift | the approval on GitHub, which updates the mirror                                                                                                                                         |

The gate (`scripts/publish/gate.sh`) rejects the tag if the repository is private, if the `publish` environment does not require approval, if the commit is not on `main`, if the version is not the one in the code (the install text in the READMEs included), or if the language's `CHANGELOG.md` has no entry for it, or one that breaks the promise above.

A published version never changes. If it went out wrong, another one goes out.

## The first time

### 1. The repository

- [ ] make it public;
- [ ] a rule for `main`: PR required, with a review and green CI, no force push;
- [ ] a rule for the tags `*-v*`: only whoever publishes creates them, and nobody changes or deletes them;
- [ ] secret scanning with push protection;
- [ ] **Private vulnerability reporting**: it is how a vulnerability report arrives (`SECURITY.md`);
- [ ] the `publish` environment: a person's approval required, and only for the tags `*-v*`. **Before the first tag.**

### 2. The mirrors

- [ ] create, public and empty: `fita-php`, `fita-php-tracing`, `fita-go`, `fita-swift` and `fita-swift-log`;
- [ ] one deploy key with write access on each, for that mirror only, kept in the `publish` environment as `MIRROR_FITA_PHP`, `MIRROR_FITA_PHP_TRACING`, `MIRROR_FITA_GO`, `MIRROR_FITA_SWIFT` and `MIRROR_FITA_SWIFT_LOG`;
- [ ] the address `https://fita.sh/go?go-get=1` responding, for Go.

### 3. The registries

In the ones that accept GitHub's identity, the data is always this: owner `Transmuta`, repository `fita-sdk`, the workflow from the table and the `publish` environment.

| Registry      | Before the first version                                                                                                                                                                                                                                                 | After it                                                                                                                                       |
| ------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ | ---------------------------------------------------------------------------------------------------------------------------------------------- |
| PyPI          | the identity, as a _pending publisher_ for `fita-sh`                                                                                                                                                                                                                     |                                                                                                                                                |
| RubyGems      | the identity, as a _pending trusted publisher_ for `fita-sh` and for `fita-sh-tracing`; the workflow says which account owns them (`OWNER`)                                                                                                                              |                                                                                                                                                |
| NuGet         | nothing: the upload is through the site                                                                                                                                                                                                                                  | ask for the `FitaSh` prefix to be reserved                                                                                                     |
| npm           | a token valid for a few days in the environment, `NPM_TOKEN`: the identity can only be turned on for a package that exists (this is again the case for `@fita-sh/edge`, new in 0.3.0, and for `@fita-sh/react-native-replay`, new with the next version of React Native) | turn on the identity for each package, with the _stage_ permission only, and **delete the token** here and there                               |
| Hex           | a key valid for a few days in the environment, `HEX_API_KEY`: the identity does not create a package                                                                                                                                                                     | turn on the identity and **Staged publishing** for both packages, and **delete the key** here and there                                        |
| Maven Central | the `sh.fita` namespace verified, and in the environment `CENTRAL_USERNAME`, `CENTRAL_TOKEN`, `GPG_KEY` and `GPG_PASSPHRASE`, with the public key on `keyserver.ubuntu.com`                                                                                              |                                                                                                                                                |
| pub.dev       | the first version of each package goes out **by hand**, from a clean clone at the tag's commit: `flutter pub publish`                                                                                                                                                    | move the packages to the publisher `fita.sh` and turn on the identity, with the tags `fita_sh-v{{version}}`, `fita_sh_logging-v{{version}}` and `fita_sh_replay-v{{version}}` |
| Packagist     |                                                                                                                                                                                                                                                                          | submit both mirrors, with the automatic update from GitHub                                                                                     |

### 4. The order

1. **Android** (with `fita-android-replay`) and **Swift** (with `FitaReplay`), because React Native and Flutter carry both inside;
2. **React Native** and **Flutter**. The workflow checks by itself whether the ones from step 1 are already out.

The others do not depend on anyone and go out in any order: Node and browser, Python, Ruby, Elixir, .NET, Java, PHP and Go.

Install each one in a new app, from the registry, before announcing it.
