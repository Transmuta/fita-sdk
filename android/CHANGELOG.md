# Changelog

All notable changes to this line of packages. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the versions follow the promise in [docs/versioning.md](../docs/versioning.md): a patch never changes what an app relies on; while in 0.x, a minor version may, and says so under **Breaking**.

## [0.2.0] - 2026-12-31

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
- `sh.fita:fita-android-replay`: the session recording, with `FitaReplay.install(this)`. The screens go as flat blocks drawn from the place of each thing: no text or image is in a picture, except in a piece the app chooses to show, and a typed value never is. It is off until it is turned on in Fita, needs the user's consent and Android 8, and never records in development.
- An error in place of a log's fields: `Fita.error("payment failed", e)`. And `Fita.identify` with a number.
- The options `ignoreErrors`, `burst`, `batch` and `keepProperties`.
- The codes Android, a database or an HTTP client puts on an error go as its fields (`error.code`, `error.errno`, `error.sqlState`, `error.statusCode`…), also from what caused it, and the errors gathered in it (`getSuppressed()`, `getNextException()`) go along.
- `FitaInterceptor` takes a host with its port, `*.shop.com`, the beginning of an address and a `Pattern`.
- Device traces, off until they are turned on in Fita: the app's start, the screens until their first drawing and each OkHttp call of a client with the `FitaInterceptor`, with why one had no answer (`offline`, `dns`, `tls`, `timeout`, `network`, `abort`). The share that goes comes from Fita (`GET /v1/app`), without a new version in the store. `traces(false)` keeps them off, `beforeSend` receives each one with the type `span`, and they wait for the user's consent.
- `FitaInterceptor()`, with no address, measures the calls and adds no header.
- Warnings for a call before `Fita.init`, for no release outside development, and for each wrong value of an option.

### Changed

- Errors go up to 4 at a time, so a burst arrives before the app closes.
- The exposure of a flag goes once per flag, user and variant: a user whose variant changed counts in the new one too.
- The same error is sent once. Captured and then thrown again until it closes the app, it was two; `captureError` of an error already sent returns the id it went with.
- The first log of an app is ready sooner: the SDK prepares its redaction on a thread of its own, and carries a baseline profile, which Android compiles when it installs the app.
- `sh.fita:fita-android-okhttp` brings `sh.fita:fita-android`, which it now measures the calls through.
- `identify` with the same user and other traits fetches the flags again, and `ready` waits for them.

### Fixed

- The password in a connection address (`postgres://shop:[redacted]@db.example`) and the values of the row in a database's error message (`Key (email)=(…) already exists.`) no longer leave the app, in any text. It knows the messages of Postgres, MySQL, SQLite, SQL Server, Oracle, MongoDB, Redis and Prisma. In a statement that a library repeats in its error, wherever it is in the text, the statement stays and the values the app wrote in it, numbers included, become `[redacted]` (SQLAlchemy, Drizzle, MyBatis, Spring, Hibernate, knex and Ruby's sqlite3); the parameters listed beside it leave too, and so does the whole statement of Laravel, which writes the values with no quotes. No option releases them.
- The queries a library logs lose their values and keep the query: the ones Room gives a `QueryCallback` (`Query: SELECT … args: [ana, 41]`), the ones Android's SQLite writes in Logcat (`SQLiteLog`, `SQLiteStatements`, `SQLiteConnection` and `Error inserting …`), and the debug logs of the ORMs of a server (Rails, Django, SQLAlchemy, Ecto, GORM, EF Core, Hibernate, Laravel, Prisma, Drizzle, knex, Sequelize, TypeORM and Doctrine). They are recognized by their shape, or by the log's `logger`; `params`, `bindings` and the like beside a query become `[redacted]`, and how long it took stays. The same goes for a query and its parameters in an object written as text (`{"sql":"…","bindings":[…]}`), and for the fields of a log whose message is a query with `?`. A whole statement alone in a log loses the values written in it too, also SQLite's `UPDATE OR REPLACE …` in its own log lines.
- A secret in a statement leaves whole: `Bearer …`, a JWT, `token=…` or `api_key: …` with a number in the middle lost only the number. So does a long one after a secret name and a space (`api_key: 8S-4932-…`), and one with a colour of the terminal around it.
- In a text or an error of MySQL or MariaDB, what is between double quotes in a statement is a value, and leaves.
- More of what databases repeat: MongoDB's `failingDocumentId` and `consideredValue`, MySQL's `value is out of range in '…'`, a JSON Postgres could not read, asyncpg's and pgx's parameter, the address Python could not read, and Go's `statement: Error 1062 …`.
- A secret with an unusual space around it (a non-breaking one, U+FEFF, U+0085) is hidden on every version of Android: `token=…`, `Bearer\u00a0…`, `{token\u00a0:…}`. In the value of a parameter, that space and a control character are part of it, and nothing after them is left in the text.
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
