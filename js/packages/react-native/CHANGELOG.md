# Changelog

All notable changes to this line of packages. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the versions follow the promise in [docs/versioning.md](../../../docs/versioning.md): a patch never changes what an app relies on; while in 0.x, a minor version may, and says so under **Breaking**.

## [0.2.0] - 2026-12-31

### Breaking

- Redaction by field name (`contract/redact.json`, version 2) hides less, and `redact.allow` releases more:
  - `true`, `false` and a count of tokens (`hasPassword: true`, `prompt_tokens: 812`) now go out. To keep hiding one, name it in `redact: { fields: ['prompt_tokens'] }`.
  - CPF, CNPJ, card and CVV count as a whole word of the name: `card_number` and `cardNumber` are still hidden, and `discard` and `cardinality` go out.
  - `allow` lets any exact name through, credentials included, with a warning. Before, a credential's name there was ignored: **check your `allow` list before updating**, because a `password` or `token` in it now goes out in the clear. `Bearer …` and a JWT never do.

### Added

- Device traces, off by default and turned on in Fita, in the Analytics settings: how long the app took to open (cold and warm starts, measured by the native module, which needs the app to be rebuilt), how long each screen took to appear (React Navigation and Expo Router) and the app's requests, also the ones that never reached the server. Nothing goes without consent, and `traces: false` keeps them off (`contract/device_spans.json`). `beforeSend` receives them with the type `span`.
- Session recording on Android and iOS, in a package of its own, `@fita-sh/react-native-replay`: `fita.init({ replay: replay() })`. The screens go as flat blocks, with no text or image in them, except in a piece marked with `nativeID="fita-show"`; what is typed or picked never shows. It is off until it is turned on in Fita, needs the user's consent, and an app without the package has nothing of it.
- `burst` (at most 10,000 logs per 5 s by default, and one log says how many were dropped; `false` turns it off) and `ignoreErrors` (errors never sent, by a text or an expression), as in Node.
- Properties of the user, for the flag rules by property: `fita.identify(id, { properties: { plan: 'pro' } })`. They only decide flags; those named in `keepProperties: ['plan']` also go to Fita, which shows them on the person's page.

### Changed

- Errors go up to 4 at a time, so a burst arrives before the app closes.
- The exposure of a flag goes once per flag, user and variant: a user whose variant changed counts in the new one too.

### Fixed

- The password in a connection address and the values of the row a database quotes in its error become `[redacted]` in every text (`contract/driver_text.json`).
- The values written by hand in a statement that a library repeats in its error become `[redacted]` too (`statements` in `contract/driver_text.json`).
- `Bearer …`, a JWT and the value of a secret field go whole when they are inside a statement, and a word of 16 characters or more with letters and digits under a secret name is hidden after a space as well (`api_key: 8S-4932-…`).
- The queries an ORM logs in debug lose their values and keep the query (`query_logs` in `contract/driver_text.json`), and so do the commands MongoDB's drivers log (`contract/command_log.json`).
- An unusual space (a no-break one, U+FEFF, U+0085) no longer hides a secret from the redaction.
- Logs in a burst no longer get lost: a send goes with at most 100 lines and 60 KB, what Fita takes at once from a public key. It went with up to 500, and the ones over 100 were dropped.
- A `tracePropagationTargets` of `https://api.example.com` no longer matches `https://api.example.com.other.site`.
- `identify(undefined)` sends nothing (`"undefined"` and `NaN` became users), and `fita.error('failed', err)` carries the error, with its stack and cause.
- When the same user's properties change, `ready` waits for the new flags, and not for the ones stored for the old properties.
- The errors inside an `AggregateError` go with it, and `captureError(undefined)` arrives as `No error was given`, not as a blank error.

## [0.1.0] - 2026-12-20

### Added

- The first version: Analytics, errors, native crashes (through Fita's Android and iOS SDKs), logs and Flags, with the project's public key.
