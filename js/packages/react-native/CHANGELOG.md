# Changelog

All notable changes to this line of packages. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the versions follow the promise in [docs/versioning.md](../../../docs/versioning.md): a patch never changes what an app relies on; while in 0.x, a minor version may, and says so under **Breaking**.

## [Unreleased]

### Breaking

- Redaction by field name (`contract/redact.json`, version 2) hides less, and `redact.allow` releases more:
  - `true`, `false` and a count of tokens (`hasPassword: true`, `prompt_tokens: 812`) now go out. To keep hiding one, name it in `redact: { fields: ['prompt_tokens'] }`.
  - CPF, CNPJ, card and CVV count as a whole word of the name: `card_number` and `cardNumber` are still hidden, and `discard` and `cardinality` go out.
  - `allow` lets any exact name through, credentials included, with a warning. Before, a credential's name there was ignored: **check your `allow` list before updating**, because a `password` or `token` in it now goes out in the clear. `Bearer …` and a JWT never do.

### Added

- Properties of the user, for the flag rules by property: `fita.identify(id, { properties: { plan: 'pro' } })`. They only decide flags; those named in `keepProperties: ['plan']` also go to Fita, which shows them on the person's page.

### Changed

- Errors go up to 4 at a time, so a burst arrives before the app closes.
- The exposure of a flag goes once per flag, user and variant: a user whose variant changed counts in the new one too.

### Fixed

- The errors inside an `AggregateError` go with it, and `captureError(undefined)` arrives as `No error was given`, not as a blank error.

## [0.1.0] - 2026-12-20

### Added

- The first version: Analytics, errors, native crashes (through Fita's Android and iOS SDKs), logs and Flags, with the project's public key.
