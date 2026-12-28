# Changelog

All notable changes to this line of packages. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the versions follow the promise in [docs/versioning.md](../docs/versioning.md): a patch never changes what an app relies on; while in 0.x, a minor version may, and says so under **Breaking**.

## [Unreleased]

### Breaking

- Redaction by field name (`contract/redact.json`, version 2) hides less, and `redact.allow` releases more:
  - `true`, `false` and a count of tokens (`hasPassword: true`, `prompt_tokens: 812`) now go out. To keep hiding one, name it in `redact.fields`.
  - CPF, CNPJ, card and CVV count as a whole word of the name: `card_number` and `cardNumber` are still hidden, and `discard` and `cardinality` go out.
  - `allow` lets any exact name through, credentials included, with a warning. Before, a credential's name there was ignored: **check your `allow` list before updating**, because a `password` or `token` in it now goes out in the clear. `Bearer …` and a JWT never do.
- An error inside another (`case network(Error)`), one `Codable` could not read and a GRDB error have a shorter message, without the user's data they used to carry. An issue whose title came from that text opens again, once, under the new one.
- A target of `tracePropagationTargets` written as the start of an address ends where a part of the address ends: `https://api.shop.example` no longer matches `https://api.shop.example.other.site`, and `…/v1` no longer matches `…/v1beta`. To match both, write both.

### Added

- `Fita.identify(id, properties: ["plan": "pro"])`, for the flag rules by property. They only decide flags; the ones named in `keepProperties` also go to Fita, which shows them on the person's page. The id may be `nil`: with nobody signed in, it does nothing.
- `ignoreErrors` and `ignoreErrorExpressions`: errors that never go to Fita, by their type or message, crashes included.
- `burst`: at most 10,000 logs per 5 s, so that a loop does not spend the plan, with one log that says how many were dropped. `.off` turns it off.
- `batch`: the interval, the items and the bytes of a request of logs and events.
- `tracePropagationExpressions`, and a host with its port in `tracePropagationTargets`.
- `Fita.error("payment failed", error)` and `Fita.warn(…, error)`: the error goes in the log, with its causes.
- An error says its code (`error.code`), the host that did not answer (`error.hostname`) and the other details of a closed list; the errors inside one that gathers several (`NSMultipleUnderlyingErrorsKey`) go with it.
- The current screen in each log and error, crashes included.
- A warning on the console for an option out of range, for a call before `Fita.start` and for no release.

### Changed

- Errors go up to 4 at a time, so that a burst arrives before iOS suspends the app. After a failure, a single request finds out whether Fita is back.
- The exposure of a flag goes once per flag, user and variant every 24 h: a user whose variant changed counts in the new one too.
- `identify` with another email, company or property asks for the flags again.
- A log costs the app less than half of what it did, and an error, less than a third.

### Fixed

- The password in a connection address (`postgres://shop:password@db/shop`) and the values of the row a database quotes in its error (`Key (email)=(…)`, `Duplicate entry '…'`, GRDB's query; also the lines of Postgres, SQLite, SQL Server, Oracle, MongoDB, Redis and Prisma) become `[redacted]` in every text, plain logs included, and the rest of the sentence stays. No option lets them through (`contract/driver_text.json`).
- The values written by hand in a statement that a library repeats in its error or in a log (`[SQL: … where email = '…']`, `insert into … values ('…') - …`) become `[redacted]` too, quoted or as a number, wherever the statement is in the text; the statement stays.
- A parameter beside an unusual space is hidden whole: `\u{FEFF}token=abc` used to go out, and so did what came after `\u{85}` or `\u{200B}` in its value (`token=abc\u{85}def`).
- `identify("nil")`, `"undefined"` or only spaces no longer makes one user of everybody who did not sign in.
- `captureError(nil)` arrives as `No error was given`.
- The `userInfo` of a Foundation error (the address that failed, the request) no longer goes out inside the text of the error that carries it.
- Flags and a visit saved with the clock ahead no longer apply for as long as it was ahead.
- A field with an enormous list (100,000 items) no longer holds the call for almost a second.
- Two queues sending for the first time at the same moment could each create a network session.

## [0.1.0] - 2026-12-20

### Added

- The first version: `Fita` for iOS (logs, errors, crashes, Analytics and Flags, with the project's public key and no dependencies).
