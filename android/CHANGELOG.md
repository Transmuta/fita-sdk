# Changelog

All notable changes to this line of packages. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the versions follow the promise in [docs/versioning.md](../docs/versioning.md): a patch never changes what an app relies on; while in 0.x, a minor version may, and says so under **Breaking**.

## [Unreleased]

### Breaking

- Redaction by field name (`contract/redact.json`, version 2) hides less, and `RedactOptions.allow` releases more:
  - `true`, `false` and a count of tokens (`hasPassword: true`, `prompt_tokens: 812`) now go out. To keep hiding one, name it in `RedactOptions().fields("prompt_tokens")`.
  - CPF, CNPJ, card and CVV count as a whole word of the name: `card_number` and `cardNumber` are still hidden, and `discard` and `cardinality` go out.
  - `allow` lets any exact name through, credentials included, with a warning. Before, a credential's name there was ignored: **check your `allow` list before updating**, because a `password` or `token` in it now goes out in the clear. `Bearer …` and a JWT never do.
- Logs are capped in bursts, 10,000 per 5 s by default, counting warnings and errors apart from the rest. What goes over is dropped, and one `fita.dropped` warn log says how many. `burst(max, periodMillis)` changes it, and `burst(false)` turns it off.
- `Fita.info("x", null)`, with a literal `null`, no longer compiles, because it fits both the fields and the new error (the same in `debug`, `warn` and `error`): call `Fita.info("x")`. What is already compiled keeps working.

### Added

- Properties of the user, for the flag rules by property: `Fita.identify(id, mapOf("properties" to mapOf("plan" to "pro")))`. They only decide flags; those named in `keepProperties("plan")` also go to Fita, which shows them on the person's page.
- `sh.fita:fita-android-androidx`: `Fragment`s and Navigation routes (Compose included) count as screens by themselves, with `FitaScreens.install()`. A route goes as its template (`/orders/{id}`), never with its arguments.
- An error in place of a log's fields: `Fita.error("payment failed", e)`. And `Fita.identify` with a number.
- The options `ignoreErrors`, `burst`, `batch` and `keepProperties`.
- The codes Android, a database or an HTTP client puts on an error go as its fields (`error.code`, `error.errno`, `error.sqlState`, `error.statusCode`…), also from what caused it, and the errors gathered in it (`getSuppressed()`, `getNextException()`) go along.
- `FitaInterceptor` takes a host with its port, `*.shop.com`, the beginning of an address and a `Pattern`.
- Warnings for a call before `Fita.init`, for no release outside development, and for each wrong value of an option.

### Changed

- Errors go up to 4 at a time, so a burst arrives before the app closes.
- The exposure of a flag goes once per flag, user and variant: a user whose variant changed counts in the new one too.
- The same error is sent once. Captured and then thrown again until it closes the app, it was two; `captureError` of an error already sent returns the id it went with.
- `identify` with the same user and other traits fetches the flags again, and `ready` waits for them.

### Fixed

- The password in a connection address (`postgres://shop:[redacted]@db.example`) and the values of the row in a database's error message (`Key (email)=(…) already exists.`) no longer leave the app, in any text. It knows the messages of Postgres, MySQL, SQLite, SQL Server, Oracle, MongoDB, Redis and Prisma. In a statement that a library repeats in its error, wherever it is in the text, the statement stays and the values the app wrote in it, numbers included, become `[redacted]` (SQLAlchemy, Drizzle, MyBatis, Spring, Hibernate, knex and Ruby's sqlite3); the parameters listed beside it leave too, and so does the whole statement of Laravel, which writes the values with no quotes. No option releases them.
- A parameter with a secret name (`token=…`) is hidden with any space before it, a non-breaking one included, on every version of Android, and up to where its value really ends: a control character in the value left the rest of it in the text.
- The flags are on the device before the app is told of them: an app that closed right after `ready` started the next launch, offline, without them.
- The SQL that `SQLiteException` puts in its message, with the user's values, no longer leaves the app.
- A request carries up to 100 items and 60 KB. A larger one was refused by Fita, and its logs or events were lost.
- A log or an event over 8 KB, like that of an error with its causes, is cut to fit, with a warning. Fita does not take a larger one from an app, and it was lost.
- The flags saved on the device answer only for the traits they were decided with: a user who changed plan since the last launch no longer gets the old ones from `ready`.
- An object among the arguments of a Timber log goes through the redaction field by field before it becomes text, and a log below `logLevel` is not even written.
- `identify` with the text of nobody (`""`, `"null"`) no longer makes one user of every visitor.
- `captureError(null)` arrives as `No error was given`; before, nothing was sent.
- An item larger than the queue in memory is dropped alone, and no longer takes the ones that were waiting with it.
- `Fita.init` no longer trips the app's `StrictMode` when it looks for the folder it keeps its queue in.
- An app that closed with an error, left behind Android's "keeps stopping" dialog, no longer sends a false ANR.
- An app that closed right on launch could send the same error twice.

## [0.1.0] - 2026-12-20

### Added

- The first version: `fita-android` (Analytics, errors, logs and Flags, with the project's public key and no dependencies), with the Timber, OkHttp and NDK packages and the Gradle plugin.
