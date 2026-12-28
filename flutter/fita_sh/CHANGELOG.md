# Changelog

The versions follow the promise in [docs/versioning.md](../../docs/versioning.md): a patch never changes what an app relies on; while in 0.x, a minor version may, and says so under **Breaking**.

## Unreleased

### Breaking

- Redaction by field name (`contract/redact.json`, version 2) hides less, and `FitaRedact(allow: …)` releases more:
  - `true`, `false` and a count of tokens (`hasPassword: true`, `prompt_tokens: 812`) now go out. To keep hiding one, name it in `FitaRedact(fields: ['prompt_tokens'])`.
  - CPF, CNPJ, card and CVV count as a whole word of the name: `card_number` and `cardNumber` are still hidden, and `discard` and `cardinality` go out.
  - `allow` lets any exact name through, credentials included, with a warning. Before, a credential's name there was ignored: **check your `allow` list before updating**, because a `password` or `token` in it now goes out in the clear. `Bearer …` and a JWT never do.
- A line printed as JSON becomes a log with its own level, message and fields. Before, the whole line was the message, at `info`: a search or an alert on that text must look at the fields.
- A burst of logs is cut at 10,000 every 5 s, warnings and errors apart, and one log says how many were dropped. `burst: FitaBurst.off` puts it back as it was.

### Added

- Properties of the user, for the flag rules by property: `Fita.identify(id, properties: {'plan': 'pro'})`. They only decide flags; those named in `keepProperties: ['plan']` also go to Fita, which shows them on the person's page.
- `ignoreErrors`, for the errors that never go, by a text or a `RegExp`.
- `batch`, for how often logs and events go, and `burst`, for the cap on a loop that logs.
- An error in place of the fields: `Fita.error('payment failed', e)`.
- The details of an error, in the event and in a log: the code, the errno, the host, the status and, from a database, the table, the column and the constraint.
- `tracePropagationTargets` takes a `RegExp` and a host with its port.
- Warnings on the console: a call before `init` finishes, an option outside its range, a `logLevel` that does not exist, and an app without a release.

### Changed

- Errors go up to 4 at a time, so a burst arrives before the app closes.
- The exposure of a flag goes once per flag, user and variant: a user whose variant changed counts in the new one too.
- The same error goes only once, even when the app sends it and throws it again.
- The message of a `SocketException`, an `HttpException` and a `PlatformException` is only the message, without the address, the port and the `details`: these errors are grouped anew once, and no longer apart for each port.
- `Fita.identify` takes a number as the id, and fetches the flags again when the company, the email or the properties of the same user change.

### Fixed

- The password in a connection address (`postgres://shop:password@db/shop`) and the values of the row a database quotes in its error (`Key (email)=(…)`, `Duplicate entry '…'`, the lines of Postgres; also SQLite, SQL Server, Oracle, MongoDB, Redis and Prisma) become `[redacted]` in every text, plain logs included, and the rest of the sentence stays. No option lets them through (`contract/driver_text.json`).
- The values written by hand in a statement that a library repeats in its error or in a log (`[SQL: … where email = '…']`, `insert into … values ('…') - …`) become `[redacted]` too, quoted or as a number, wherever the statement is in the text; the statement stays.
- Logs and events go in requests of up to 100 items and 60 KB, which is what Fita takes with the public key. Before, a larger one was refused, and what was in it was lost.
- The SQL and its arguments in the text of a sqflite or `sqlite3` error, and a `PlatformException`'s `details`, no longer go out, in an error, a log or a field.
- The errors inside a `ParallelWaitError`, and the one an `AsyncError` carries, go with their own stacks.
- `Fita.identify` with `'null'`, `'undefined'`, spaces or an object without a text no longer creates a user with that name.
- A target written as the start of an address stops at the end of a piece of it: `https://api.shop.example` no longer matches `https://api.shop.example.other.site`.
- `Fita.close` respects its timeout when the device is slow to write.
- An object where everything points to everything no longer holds up the app: the copy stops at 50 thousand objects.
- The iOS plugin builds with Xcode 26.

## 0.1.0

- The first version: Analytics, errors, native crashes (through Fita's Android and iOS SDKs), logs and Flags, with the project's public key.
- Symbols from `--split-debug-info`: the error carries the build id, and `dart run fita_sh:symbols` sends the `.symbols` files to Fita.
