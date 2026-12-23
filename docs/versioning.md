# Versions: what an update can change

An app that sends to Fita should never change behavior because something moved on our side without anyone deciding it. This is the promise, and what holds each part of it.

## The packages

The versions follow [Semantic Versioning](https://semver.org/), with the rule it gives for `0.x`:

| From → to                                    | What it may change                   | What the CHANGELOG says                                                                                                  |
| -------------------------------------------- | ------------------------------------ | ------------------------------------------------------------------------------------------------------------------------ |
| a patch (`0.2.0` → `0.2.1`)                  | nothing an app relies on: only fixes | no **Breaking** section (the gate refuses one)                                                                           |
| a minor version in `0.x` (`0.2.0` → `0.3.0`) | behavior, defaults, what is sent     | a `### Breaking` section, listing each change and how to move, or `- None.` on purpose (the gate refuses it without one) |
| a major version, from `1.0.0` on             | the same                             | the same                                                                                                                 |

- **Every published version has its entry** in the language's `CHANGELOG.md` ([Keep a Changelog](https://keepachangelog.com/en/1.1.0/)). The publish gate refuses a tag without it (`scripts/publish/changelog.py`).
- **The install text pins a range that only takes patches**: `~0.2.0` on npm, `~> 0.1.0` on Hex and RubyGems, `~=0.1.1` on PyPI, `~0.1.0` on Packagist, `>=0.1.0 <0.2.0` on pub.dev, `.upToNextMinor(from:)` in SwiftPM, and the exact version on Maven Central, NuGet and Go, where the build already takes the version written and not a newer one. An app only gets a minor version when someone changes the range, after reading the **Breaking** section. The gate refuses a tag whose READMEs still pin the previous version (`scripts/publish/versions.py`).
- **A published version never changes.** If one went out wrong, another one goes out.

## The browser tag

The tag a site pastes loads `/v1.N.js` with its integrity hash (SRI). That file never changes after it is published: a new version is a new file, and a site moves to it by pasting the new tag. A changed byte would fail the hash, and the browser would not run it.

## What Fita sends to the SDK

Some of what an SDK does is decided on Fita's side: the flag rules (`GET /v1/flags/rules`) and what the browser picks up on its own (`GET /v1/browser`). On Fita's side, tests pin the shape of those answers, so a change to them is a decision, written down, and not a side effect.

The flag rules carry a `schema`. An SDK uses only the schema it was written for (1, or a body without the field, from a Fita before it). With any other, it keeps the last rules it understood, or the app's fallback, and warns once that it should be updated: it never evaluates rules it doesn't understand (`contract/flag_rules.json`).

What a project chooses in Fita (turning the console capture or session replay on or off, for example) is a choice of the people in that project, made on purpose, and applies without a deploy. That is a feature, not a change of version.
