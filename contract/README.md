# The contract

The cases every Fita SDK has to pass, in JSON, so the languages do not decide differently. Each file has an `about` with the rule; each language's tests read the file and check case by case. A change here runs the CI of all of them.

| File                 | What it decides                                                                                                                              | What the reference is                                                                                 |
| -------------------- | -------------------------------------------------------------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------- |
| `flags.json`         | each user's variant                                                                                                                          | Fita, which computes the answers                                                                      |
| `redact.json`        | what becomes `[redacted]`: in the text, by the field name, and the size caps                                                                 | the redaction rule (credentials always, in the field and in the text; CPF, CNPJ and cards by default) |
| `keys.json`          | which key and which ingest host the SDK accepts                                                                                              | the key rule (HTTPS, except for the machine itself)                                                   |
| `person.json`        | what of the user decides a flag, and what `identify` sends to be kept                                                                        | the privacy rule: a property only decides flags, unless the app names it in `keep_properties`         |
| `devices.json`       | the device in a `User-Agent`, for the flag rules by device                                                                                   | Fita, which reads the browser's the same way                                                          |
| `sending.json`       | how many errors go at once, and a burst that has to arrive before the process ends                                                           | how long Fita takes to store and answer an error                                                      |
| `errors.json`        | the order of the chain of causes and the size in bytes in the envelope                                                                       | the Sentry format, which Fita reads                                                                   |
| `traces.json`        | whether the trace is sampled, by the `trace_id` and the rate, and what goes out in the span and event names                                  | the Node SDK's cutoff: the last 52 bits of the `trace_id`                                             |
| `metrics.json`       | what each list of `fita.metric` calls becomes in points, the caps, the buckets, what turns on and the request labels                         | the rule written in the file itself, with answers worked out by hand                                  |
| `text.json`          | text the SDK cuts, or that the app already sends split in the middle of a character, and what goes out in the JSON                           | the Node SDK and the browser one                                                                      |
| `browser.json`       | the mark in the id of a span created on a device, and who wins between the choice made in Fita and the code                                  | the browser SDK                                                                                       |
| `routine.json`       | the paths whose requests become neither a trace nor a request metric (the health probe, the metrics scrape), and how the app's list comes in | the paths orchestrators and scrapers use                                                              |
| `static-assets.json` | the static files and framework builds whose GET becomes neither a trace nor a request metric, and the switch that keeps them                 | @sentry/node's `ignoreStaticAssets`, plus the build folders of SvelteKit, Next and Nuxt               |
| `log-lines.json`     | a log line written as JSON, and the message, level and fields it becomes                                                                     | the names structured loggers write (`message`, `msg`, `level`, `severity`)                            |
| `burst.json`         | which logs the burst cap keeps, and the warn log that says how many it dropped                                                               | Logtail's defaults                                                                                    |
| `breadcrumbs.json`   | a server SDK's breadcrumbs: kept per request, how many, the level names and the URL a step carries                                           | Sentry's breadcrumbs, in the format Fita reads                                                        |
| `ignore_errors.json` | which errors `ignoreErrors` keeps from being sent                                                                                            | Sentry's `ignoreErrors`                                                                               |
| `flag_rules.json`    | which bodies of `GET /v1/flags/rules` a server SDK uses: the `schema` it knows, and what it does with one it doesn't                         | the promise in `docs/versioning.md`: an SDK never evaluates rules it was not written for              |
| `targets.json`       | which addresses get the `traceparent` in a server's outgoing calls                                                                           | the Node SDK, after Sentry's `tracePropagationTargets`, with none by default                          |
| `driver_text.json`   | the passwords in connection addresses, the row values databases write in their messages and the values in a repeated statement, hidden in every text; the values in the query of a span | what each driver and database writes, and the cost cases                                              |
| `error_details.json` | what an error says besides its message: the driver's code and names, the errors inside one that gathers others, and capturing nothing        | the Node SDK                                                                                          |
| `heartbeats.json`    | the check-in that says a job ran                                                                                                             | the Sentry check-in, which Fita reads                                                                 |

What depends on the runtime (the stack format, cycles, the language's own types) stays in each package's tests, not here.

## `flags.json`

Flag evaluation on the server: the flag as `GET /v1/flags/rules` delivers it, the user's context and the expected answer. The answer was **computed by Fita itself**, which is the reference: the server SDK decides on its own, with the rules in memory, and has to give the same variant the API would give in the browser.

Fita runs the same cases on the server: if the evaluation there changes, the file is generated again and copied here, and each SDK's tests show what has to follow.

Two details the file covers, and that catch whoever ports to another language:

- **the order of the variants in a split** is that of the UTF-8 bytes (Erlang's), not alphabetical order or that of UTF-16;
- **rounding** is Elixir's: the half goes away from zero.

And one the file does not cover, because JSON does not distinguish it: the API writes a number with a decimal place as `"30.0"`, and JS, as `"30"`. A rule with a numeric value should be compared as text, the way the Fita dashboard saves it.

## `redact.json`

The whole rule is in the file's `about`, and its version 2 in `v2`. What catches whoever ports it:

- **time is part of the contract** (`cost`). The text comes from outside: the URL of a request reaches the log with whatever the caller wrote in it. An expression that backtracks took seconds on 33 KB, with the app's process stopped. The one for the secret parameter matches only the name and the equals sign, and the word is looked up inside the replacement function;
- **`Bearer …` and a bare JWT are credentials**, and no option releases them. They go before the secret parameter: in `authorization=Bearer abc…`, it only hides up to the space, and the token would be left behind;
- **the field name is the app's text** as much as the value, and goes through the same redaction. The decision to hide the value uses the name from before;
- **the object turned into text** (`objects`): whoever writes `info("login " + JSON.stringify(body))` sent the password in clear text, because the field name only counted in an object. The rule is in `objects_about`, and the cases cover how each language writes an object: every SDK passes all of them, because one app logs the text another one wrote. It is a scan, with no expression that backtracks (`objects_cost`);
- **the cap of 200 fields is for the app's fields**: the ones the SDK itself puts in the item (`dt`, `level`, `message`, `service`, `env`, `release`, `user_id`, `trace_id`, `span_id`, `logger`, `flag.<name>` and, on a device, `screen`) do not count and are never cut. Counted together, a log with 200 fields lost its own message;
- **the email address stays**, in the text and in the field (decided on December 17, 2026): many people need it in their own logs, and the Fita dashboard masks it. Whoever does not want to send it hides the field with `redact: ['email']`, and changes the text in `beforeSend`.

**Version 2** (December 24, 2026), in the `v2` block: `true`, `false` and a count of tokens stay under a credential's name, personal data counts as a whole word of the name (`discard` stays), and `allow` releases any exact name, with a warning. Every SDK drops the cases listed in `replaces` and runs the ones in `v2`.

## `traces.json`

Trace sampling: the `trace_id`, the rate and whether it is in. The cutoff is the same in every language, and not the one from each OpenTelemetry's `TraceIdRatioBased`, which reads different bits in each one (the first 8 bytes in .NET, the last 8 in Java and Go): with the same cutoff, a trace that goes through one service in Python and another in .NET, with the same rate, is sampled in both or in neither. It is 52 bits, not 64, to fit without loss in JavaScript's number.

In `names`, the span name, the event name and the status message go through redaction, like the attributes. The name is deceptive: it looks fixed, and there is instrumentation that puts the whole URL in it, `?token=` included.

The rest of the rule for traces (the wait of the unsampled one, what counts as an error and the caps) depends on each language's OpenTelemetry types and stays in each package's tests, following the list in `docs/new-language.md`.

## `driver_text.json`

`passwords`, `rows` and `statements` are texts that go through the redaction, where a value becomes `[redacted]`. `queries`, `query_names` and `query_spans` are for the languages with traces: the query attributes, the operation and the name of a database span, where a value becomes `?`, as in OpenTelemetry's own sanitised queries. They run on every span on its way out, before the redaction, because the app may have written the values in the query. `redis_commands`, `redis_modules`, `mongodb_commands` and `mongodb_on_collection` are the lists the rule uses: the SDK has its own copy, and the test compares them. A language may hide more for the libraries of its own world, and the cases here still give the same result. A language that already cleaned the query in an instrumentation of its own does it here instead.

## `metrics.json`

The aggregator: what `fita.metric` and the automatic metrics add up in the process, and the point that comes out of each series. The file's `about` has the whole rule. Only the server SDKs run it: the browser and mobile use the public key, which does not send metrics.

To run the cases, the aggregator takes the caps as a parameter (one case brings `limits` smaller than the real ones) and lets the period be closed on the spot, without waiting for the minute. Four details that catch whoever ports it:

- **the buckets are fixed**, by unit, and the same in every language. Fita adds up the series of a metric bucket by bucket: with each library's default buckets, the p95 of two services together would come out wrong;
- **the upper bound is part of the bucket** (`value <= bound`), as in OpenTelemetry;
- **redaction comes before the series**, in the name and in the label value, and after the number becomes text: two different tokens, or two CPFs given as numbers, become the same `[redacted]`, and therefore a single series;
- **the cap counts the series over the life of the process** (it starts over every 24 h), not the ones of the period. Counted per period, a label that changes on every request would create 500 new series per minute, forever.

## `text.json`

An emoji cut in half becomes a lone `\ud83d` in the JSON (or a stray byte, in UTF-8), and Fita rejects the whole request: the good items of the same batch are lost, and an error is lost silently, with a 200. The SDK leaves no half behind when it cuts, and replaces with U+FFFD one that already came from the app, in the value and in the field name. Broken text does not fit in JSON, so it comes as units: `utf16` or `utf8`, depending on how the language stores text.

Three details that catch whoever ports it:

- **repair everything that goes out**, in a single place (the queue or the JSON writer), not field by field: the service name, the metric name and the span name do not go through redaction;
- **a backslash written in the text** (`C:\ud83d`) is not a half: whoever repairs the finished JSON reads one escape at a time;
- **the `length` in the error's envelope** is counted after the repair, unless the repair does not change the number of bytes.

Every language runs the file.

## `browser.json`

It applies to a device's SDK: the browser, and mobile when it sends traces or reads the settings.

**The mark.** The device sends the `traceparent`, and the server's entry span gets a parent Fita does not know: without the mark, the request stops being a root and disappears from the request list. Every span id created on the device, including the one in the `traceparent`, starts with `span_id_prefix`. The browser and the four mobile SDKs send it; where is in `docs/new-language.md`, "The browser and mobile `traceparent`".

**The settings.** Whoever runs the project chooses in Fita how much to record and how much to measure, and the device asks `GET /v1/browser?key=<public>`. The cases say who wins.

**What the SDK picks up on its own** (`collect`): the console, the unhandled errors, the page views and the Web Vitals, chosen in the same answer. Off on either side is off, what Fita chose wins over the code, and what nobody chose (`null`) follows the code. Until the answer, what the SDK picked up waits (up to 3 s in the browser); what the code asks for never waits and is never filtered.

## `routine.json`

The routine nobody is behind. Kubernetes calls the health probe every few seconds in every pod, and a collector scrapes `/metrics` every 15 s: each call was a trace, hundreds an hour per service, spending the plan's quota and filling the search. The server SDKs leave them out by default, and the trace goes whole: the database ping the probe makes inside is left out with it. Two details:

- **the decision is the request span's**, taken when it starts, by its path; every span of that trace follows, sampled or not, the error included: a probe that fails is the orchestrator's business, and it already restarts the pod;
- **the app's list adds to the default one**: whoever names a path of their own (`/saude`) doesn't lose `/healthz`. To see them all again, `trace_routine` empties the list.

The Elixir SDK also leaves out, under the same `trace_routine`, the routine of the libraries that run in the background with no request or job behind them (Oban's plugins, a query with no parent). That depends on each language's libraries and stays in its tests.

## `log-lines.json`

Structured loggers write one JSON object per line to the console. Read as text, the whole JSON was the message: no field could be filtered, and `"severity":"warning"` arrived as `info`. The SDK reads the line when it is written alone; Fita does the same at the door for the line that arrives from a collector, so the rule is the same on both sides.

**Version 2** (December 22, 2026): an object without `message` or `msg` is read too. The line, trimmed, is the message, and the level and the fields come out as with any other line. Loggers that write only an event and its data (`{"level":"info","event":"request","status":200}`) arrived as plain text, and moving an app to Fita meant changing its logger. Fita reads version 2 at the door. Every SDK that reads log lines follows it (the cases marked `"since": 2`).
