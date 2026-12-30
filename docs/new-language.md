# A new language

How a new SDK gets into this repository, and when it is ready. The Node SDK (`js/packages/node` and `js/packages/node-tracing`) is the reference: when in doubt, it decides.

## Where it lives

| What | Where |
|---|---|
| the package | `<language>/` (for example `python/`, `elixir/`) |
| the end-to-end test scenario | `e2e/<language>.sh`, with the commands `scenario` and `crash` (`e2e/README.md`) |
| the CI | `.github/workflows/<language>.yml`, a file for that language only |
| publishing | `.github/workflows/publish-<language>.yml` and the places where the version is written in `scripts/publish/versions.py` (`docs/publishing.md`) |

What is shared by all of them (`contract/`, `e2e/README.md`, `scripts/public-check.sh` and `ci.yml`, which only runs it) does not change along with a new language. If the language needs a new rule, the rule goes into the contract first, for all of them.

## Ready when

### The contract
- [ ] it reads `contract/flags.json`, `redact.json`, `keys.json`, `errors.json`, `text.json`, `traces.json`, `person.json`, `sending.json`, `burst.json`, `ignore_errors.json`, `error_details.json`, `driver_text.json` and, on the server, `devices.json`, `metrics.json`, `routine.json`, `static-assets.json`, `breadcrumbs.json`, `targets.json` and `heartbeats.json` in the test (the file, not a copy) and passes every case; where the language has a console or a logger that writes text, `log-lines.json` too; where it decides flags on the server, `flag_rules.json`;
- [ ] the names are the contract's, in the language's style: `init`, `debug/info/warn/error`, `capture_error`, `identify`, `track`, `metric` (server), `flag`, `variant`, `with_user`, `ready`, `flush`, `close`;
- [ ] the environment variables win over the code: `FITA_KEY`, `FITA_HOST`, `FITA_SERVICE`, `FITA_ENV`, `FITA_RELEASE`, `FITA_LOG_LEVEL`, `FITA_ENABLED`, `FITA_SAMPLE_RATE`, `FITA_METRICS` and, on the server, `FITA_IGNORE_PATHS` and `FITA_TRACE_ROUTINE`;
- [ ] without a release (none given and none the deploy platform reports), it warns once at the start, outside `development`, and sends no version of its own: a fixed version (the package's, the build's) looks real and never changes, and Fita can't tell which deploy an error started in.

### It never gets in the app's way
- [ ] an app value that cannot be read (a getter that throws, a broken `toString`, an endless list) hides only itself, as `[unreadable]`: the rest of the log goes out, and the app does not notice;
- [ ] no public call throws; an internal error becomes a warning in the console, once a minute per subject;
- [ ] without a key, with the API key (`_api_`) or with an HTTP `host` outside the machine itself, the SDK does not start and warns once;
- [ ] the queue has a cap (10 MB on the server), batches and sends every 1 s, 500 items or 1 MB with the secret key (100 items or 60 KB with the public one: from a page or a device, Fita takes at most 100 at once and drops the rest), retries after 1, 2, 4 s… up to 5 min (respecting `Retry-After`), and drops a 4xx with a warning, without retrying; when full, it drops `debug` first, and errors last;
- [ ] what runs in the background does not keep the process open: the test mutes **all** of Fita's routes (the flags one too) and checks that the script that only starts the SDK ends right away (or within 2 s, where the process metrics go out at the end), the one with full queues within 2 s, with its own exit code, and `close` within the deadline it asked for. The exit deadline is a single one, for everything, and a queue that failed does not retry;
- [ ] the unhandled error is sent, and the process ends as it would end without the SDK (the same exit code), waiting at most 2 s for the send; if the app handles its own error, the app decides;
- [ ] at the end of the process and on `SIGTERM`, it waits up to 2 s for the send, without changing how the process ends;
- [ ] a defect in the tracing package never reaches the app.

### Security
- [ ] the key goes in the header, never in the URL, and only over HTTPS (HTTP only on `localhost`, `127.0.0.1` and `[::1]`); a redirect is not followed, and counts as a rejection (it warns and does not retry);
- [ ] the contract's redaction runs on every send, after `before_send`, on the value and on the field **name**; `allow` releases an exact name, a credential's included, with a warning (version 2 of `redact.json`: drop the cases in its `replaces`), but never `Bearer …` and a JWT in the middle of a text;
- [ ] an object turned into text is redacted too (`objects` in `redact.json`), in every text that goes out: the log message, the error message, the field, the span name and status, the metric label. An object the app passes in place of the message goes through field redaction before it becomes text;
- [ ] redaction is linear in the size of the text: the time of the `cost` and `objects_cost` cases in `redact.json` grows with the text and no faster (`cost_growth`; how to measure it is in `contract/README.md`). A slow expression hangs the app of whoever uses the SDK with a single request;
- [ ] an error's stack carries file, line and function, never the value of a variable or the source code;
- [ ] the main package uses only the standard library, with no dependencies;
- [ ] the tracing package has no dependency of its own: OpenTelemetry belongs to the app (a peer dependency, an extra or a version range, with a minimum and a ceiling), wired only through its public API, and an app that already has OpenTelemetry adds Fita's processor to its own, instead of starting a second one;
- [ ] CI tests tracing with the minimum version of the range and with the newest one that the range and the 7-day quarantine allow;
- [ ] third-party code that has to go inside a package is bundled, at the checked version, with each author's license notice in the LICENSE and a test that fails if the final file carries code from anywhere else;
- [ ] no new dependency less than 7 days after its release (the quarantine), and no script that runs on install;
- [ ] `scripts/public-check.sh` passes.

### What goes to Fita

| What | Where to | How |
|---|---|---|
| logs | `POST /v1/logs` | a JSON list; each log with `dt`, `level`, `message`, `service`, `env`, `release`, `user_id`, `flag.<name>`, `trace_id`, `span_id`, `logger` and the caller's fields |
| errors | `POST /api/1/envelope/` | the Sentry envelope (`errors.json`), with `X-Sentry-Auth: Sentry sentry_version=7, sentry_key=<key>, sentry_client=<sdk>/<version>`; the event with `platform`, `environment`, `release`, `exception.values` (the last one with `mechanism`), `tags` (`service` and `flag.<name>`), `user`, `contexts.trace` |
| events | `POST /v1/events` | a JSON list: `identify`, `event`, `exposure`; on the server, `visitor_id` is the user and `session_id` is `server` |
| flag rules | `GET /v1/flags/rules?env=<environment>` | with `If-None-Match`, every 30 s (±10%); the decision is local, following `flags.json`; a cohort rule asks `POST /v1/flags`, with a 60 s cache; a body in a `schema` other than 1 is not used, and its ETag is not kept (`flag_rules.json`) |
| traces | `POST /v1/traces` | OTLP in JSON (`{"resourceSpans": [...]}`), through the same queue and redaction |
| metrics | `POST /v1/metrics` | OTLP in JSON (`{"resourceMetrics": [...]}`), one send per minute, in a queue of its own (**Metrics**, below) |

Every call carries `Authorization: Bearer <key>` (except the envelope, which carries `X-Sentry-Auth`) and `User-Agent: fita-sh-<language>/<version>`. The `202` (or `200`) response only goes out after the data is written.

### The user and the errors
- [ ] the ids of `contract/person.json` (`ids`): with nobody signed in, `with_user` runs the function with no user, and `identify` sends nothing;
- [ ] an error that gathers others (`AggregateError`, `ExceptionGroup`, `errors.Join`) goes with them, right before it, and takes their messages when it has none;
- [ ] the code and names the driver put on the error, or on what caused it, go in `extra` as `error.<name>`, from a closed list (`js/packages/shared/src/error-details.ts`): never the row's values, the query or the request;
- [ ] capturing nothing (`null`) says `No error was given`, and an error in place of a log's fields goes as `error`;
- [ ] a call before `init` warns once.

### Flags
- [ ] `flag` and `variant` answer right away, with the rules in memory; before they arrive, the `fallback`;
- [ ] the exposure (`exposure`) goes out once per flag, user and variant every 24 h: a user whose variant changed counts in the new one too. For a cohort rule, only after Fita answers: before that, the variant may be about to change;
- [ ] after `close`, the flag keeps answering, with the last rules (or, on a device, the last answer), without asking Fita and without sending an exposure: an app that is shutting down does not change behavior halfway through. A cohort rule nobody has answered yet decides as if the user were not in the cohort;
- [ ] inside `with_user`, the variant goes on every log, error and span of that user.

### Traces
- [ ] on a server, an outgoing HTTP call carries the `traceparent` only to the addresses in `trace_propagation_targets` (an exact host, `*.domain`, the beginning of a URL, a regular expression or `*`), and to none by default; the call is a span all the same, and a job in the app's own queue always carries it (`js/packages/shared/src/targets.ts`, `php/fita-tracing/src/Targets.php`);
- [ ] a block or a job that returns something that only runs when awaited (a lazy query, a future not started yet) is measured until it ends, and its failure marks the span and the heartbeat;
- [ ] in a separate, optional package (in Python, the extra `fita-sh[tracing]`), through the language's OpenTelemetry;
- [ ] spans go out through the main package's queue, key and redaction, without a second network path;
- [ ] the span name, the event name and the status message go through redaction too, not only the attributes (`names` in `traces.json`, from the span to the request body);
- [ ] the values in the query of a database span (`db.query.text`, `db.statement`, and the name when it is taken from the query, and the commands of Redis and MongoDB that don't exist, also in `db.operation.name`) become `?`, for every span whatever made it, before the redaction and before any cut (`queries`, `query_names` and `query_spans` in `driver_text.json`; `js/packages/shared/src/query-text.ts`);
- [ ] the cases of `driver_text.json`, and any comparison with the JS SDK on random texts, go through the whole redaction of a text, and not only through the driver's rule: a shortcut before it (a short text, a first character that no sentence has) skips a sentence without the test seeing it (`it started at position 7 in SQL select ana`);
- [ ] no secret is broken apart by the rule of the statements, which takes a number out of the middle of one: `Bearer …` and a JWT are hidden before it, and the value of a secret field goes whole, in the log, the breadcrumb, the error's message, `where` and the query of a span. Fuzz it with tokens that have groups of digits between dashes, slashes and dots;
- [ ] the debug log of the language's own ORMs loses its values and keeps the query (`query_logs`, `query_loggers` and `items` in `driver_text.json`; `js/packages/shared/src/query-log.ts`): run each ORM against a real database, with a value that has a quote, a line break and a bracket in it, and compare what it logs with the cases. The log's logger goes along to the redaction, and to the step of the trail; the record's own fields (`params`, `binds`, `args`) go too;
- [ ] where a statement ends is not certain, so the text is read in more than one way and what any reading hides is hidden (`readings_about` in `driver_text.json`; `hideKnown` in `js/packages/shared/src/driver-text.ts`). Compare on random texts, one log and two joined, counting the distinct ones: none may show more than the version before;
- [ ] in a server language, the log of the commands of MongoDB's drivers, at debug, loses its values, as a text and as fields (an SDK for phones may go without it, as Swift, Android and Flutter do: only a server writes this log, and the test skips the one case of `statements` that needs it, with the reason beside it) (`command_log.json`; `js/packages/shared/src/command-log.ts`): run the language's own driver with its log on against a real MongoDB, with nested documents, an update, a duplicate key and documents over the driver's limit, which it cuts;
- [ ] ordinary logs stay as they are: run the redaction before and after the rule over a lot of plain text (the documentation and the sources of the language's packages), and look at every line that changed;
- [ ] the spaces are the ones in `v2.spaces` of `redact.json`, written out, and not the language's own `\s`;
- [ ] the SDK's own sends run outside tracing;
- [ ] the user (`enduser.id`) and the variant (`flag.<name>`) go on the active span and on the request's root span.

#### Sampling and the trace with an error

The rule is the same in every language, and Node is the reference (`js/packages/node-tracing/src/sampling.ts`):

- [ ] the sampler records every span and decides only the `sampled` flag. The child of a span from the same process follows its parent; with no parent, or with a parent that comes from outside (the `traceparent`), sampling is by `trace_id`, following `contract/traces.json`. The flag that comes from outside does not decide: the browser and mobile send every `traceparent` flagged (and the browser keeps sending it that way even when its own sampling leaves the trace out, so as not to take down the traces of a server that follows the flag), and following it would turn every request of a site with the tag into a trace, whatever the rate. Because the cutoff is the same in every language, two services with the same rate decide alike for the same trace, and the one with the higher rate samples everything the one with the lower rate sampled;
- [ ] the rate comes from `FITA_SAMPLE_RATE`, then from `init`, then from the tracing package's option; with none of them, 1;
- [ ] a sampled span goes out when it ends. One from an unsampled trace waits: if any span of the trace had an error, the trace goes whole (what was waiting and what is still to end); if this process's root span ends without any error, the trace leaves memory without being sent;
- [ ] an error is the `ERROR` status, the `error.type` attribute, the `exception` event, or a server span with `http.response.status_code` (or the old `http.status_code`) of 500 or more;
- [ ] the caps on the wait are the same in every language: 1,000 spans per trace, 1,000 traces waiting, 50,000 spans kept in total and a 60 s wait; the decision for the last 10,000 traces is remembered, for a span that ends after the root. Past a cap, the trace is decided by what has been seen so far (it goes if it already had an error; otherwise, it is left out), and the SDK warns once per cap. `flush` and `close` do not send a trace without an error that is still waiting.

### Metrics

Server only: the public key does not send metrics, so the browser and mobile do not have `metric`. In Node, it is three files: `js/packages/node/src/metrics.ts` (the aggregator and OTLP), `runtime.ts` (the process ones) and `requests.ts` (the request ones). All of it with the standard library, in the main package, without OpenTelemetry.

#### The call
- [ ] `metric(name, value, labels?, { type?, unit? })`, in the language's style (in Python, `fita.metric("orders", 1, {"gateway": "pix"}, type="counter")`; in Go, `fita.Metric("orders", 1, fita.Labels{"gateway": "pix"}, fita.Counter)`). `type` is `gauge` (the default), `counter` or `histogram`;
- [ ] it never throws and never waits for the network: it only adds up in memory, and takes calls from several threads at the same time. A value that is not a number, a changed type and a cap become a warning, once a minute per subject;
- [ ] it does not go through `before_send` (like traces): what goes out is the sum of many calls. The redaction in `redact.json` always applies, to the metric name and to the label names and values (the number becomes text first);
- [ ] the user from `with_user` and the flags do **not** go into the labels: each user would be a series.

#### The aggregator and the send
- [ ] it passes every case in `metrics.json`;
- [ ] every 60 s (a timer that does not hold the process), it closes the period and puts in the queue an item with up to 500 points. The period starts over from zero: the sum and the distribution go as **delta** (`aggregationTemporality: 1`), with `startTimeUnixNano` and `timeUnixNano`. As a cumulative total, two processes of the same service on the same machine would fight over the same series;
- [ ] the metrics queue is separate, with a quarter of the cap, and follows the rules of the others (retry with backoff, a 4xx dropped with a warning). The point keeps the time when the period closed, not the time of the send;
- [ ] the `resource` carries `service.name`, `deployment.environment.name`, `service.version` (the app's version) and `host.name`. In a function (`AWS_LAMBDA_FUNCTION_NAME`, `VERCEL`, `K_SERVICE`, `FUNCTIONS_WORKER_RUNTIME` or `NETLIFY` in the environment), `host.name` is not sent: each instance has one, and each would be a series;
- [ ] `flush` closes the period and sends the app's metrics and the request ones, but does **not read the process ones**: in a function that calls `flush` on every request, they would go out on every one;
- [ ] `close` and the end of the process close the period and read the process ones for the last time, only once.

#### What turns on
- [ ] the `metrics` option and the `FITA_METRICS` variable, which wins over it: `all` (the default), `app` (only the ones from `metric`) or `off`; `true` and `false` count as `all` and `off`;
- [ ] in `development`, nothing goes out: the console says how many would.

#### The request ones
- [ ] `http.server.request.duration`, a distribution in seconds, one measurement per request the app receives, with `http.request.method`, `http.response.status_code` and `http.route` (the cases are in `requests`). There is no separate counter: Fita takes the throughput from the distribution's count;
- [ ] `http.route` is the route template (`/orders/:id`, in the format the framework uses). **The URL never becomes a label**, not even as a fallback: without the template, the label is not sent;
- [ ] the duration runs until the response finishes going out. A client that gave up before the response counts, without the status;
- [ ] it comes from where the SDK already is in the request: the middleware or the framework integration. The tracing package is not needed, and a request whose trace is not sampled is measured too.

#### The process ones
- [ ] with OpenTelemetry's names and units, read once per send, with no labels other than the ones in the table. `process.cpu.utilization` is the period's CPU time, divided by the wall clock time and by the cores the process can use (from 0 to 1);
- [ ] nothing from `system.*`: inside a container, the process sees the host's CPU and memory. The machine's metrics are sent by the collector;
- [ ] in a function (the variables above), none.

| Language | All | Besides them |
|---|---|---|
| Node | `process.cpu.utilization` (`1`), `process.memory.usage` (`By`) | `v8js.memory.heap.used` (`By`), `v8js.gc.duration` (`s`, distribution, `v8js.gc.type`), `nodejs.eventloop.utilization` (`1`), `nodejs.eventloop.delay.p99` (`s`) |
| Python | the same | `cpython.gc.collections` (counter, `generation`), `process.thread.count` |
| Ruby | the same | `process.thread.count`, `ruby.gc.duration` (`s`, a counter of the time, from `GC.stat`), `ruby.memory.live_objects` |
| Go | the same | `go.memory.used` (`By`), `go.goroutine.count`, `go.gc.duration` (`s`, distribution of the pauses) |
| JVM | the same | `jvm.memory.used` (`By`, `jvm.memory.type`), `jvm.gc.duration` (`s`, distribution, `jvm.gc.name`), `jvm.thread.count` |
| .NET | the same | `dotnet.gc.collections` (counter, `gc.heap.generation`), `dotnet.gc.last_collection.heap.size` (`By`), `dotnet.thread_pool.thread.count`, `dotnet.thread_pool.queue.length` |
| Elixir | the same (memory is the BEAM's, `:erlang.memory(:total)`, when the system's is not at hand) | `beam.process.count`, `beam.memory.used` (`By`, `beam.memory.type`), `beam.run_queue.length` |
| PHP | none (the process belongs to the request) | none |

A number the standard library does not give is left out, with no dependency added to get it, and the package's README says which one. A runtime counter that already comes as a total (the GC collections) goes into the aggregator as the difference since the last reading.

#### PHP-FPM, and anything that serves each request in a process
The process dies on every request, and the aggregator cannot live in it: one send per request would be one point per request, which the contract forbids. On PHP-FPM, the period's sum lives in a file owned by the process's own user, next to the queue the SDK already keeps, with a lock (`flock`) for requests running at the same time. The request that finds the period more than 60 s old closes it and sends it after the response. The sum, the buckets and the caps are the contract's; the gauge is the one from the last request that called it.

On a server with several processes (Gunicorn, Puma, Node's cluster), each process aggregates its own: the delta sum lets the sends be added together in Fita, and the gauge becomes the average between them.

#### The browser and mobile `traceparent`

The device sends the `traceparent` in the calls to the app's API, but Fita does not receive from it the span that is in the header. With an entirely random id, the server's entry span gets a parent nobody knows, stops being the root and **the request disappears from the Requests list**, from the numbers and from the map, without a warning: the trace still opens by its id. That is why the span id carries a mark:

- [ ] in the `traceparent`, `00-<trace_id>-<span_id>-01`, the `span_id` is `f17af17a` plus 8 random hexadecimal digits (the `span_id_prefix` from `contract/browser.json`, read in the test, not copied). It is the same 16 digits as always, and the rest of the header does not change: the `trace_id` still has 32 random digits, because the server's sampling comes from it, and the `-01` flag stays;
- [ ] the mark only goes on the id the SDK itself creates. A `traceparent` the app already set goes on as it came, and the server SDK **never** uses the mark: it says the span is from a device;
- [ ] the test checks the header against the contract's prefix.

| Where | Status |
|---|---|
| browser (`js/packages/browser/src/traces.ts`) | done |
| React Native (`js/packages/react-native/src/network.ts` and `traces.ts`) | done |
| Android (`android/fita-android-okhttp`, `FitaInterceptor.traceparent()`) | done |
| iOS (`swift/Sources/Fita/Client.swift`, `traceparent(for:)`) | done |
| Flutter (`flutter/fita_sh/lib/src/client.dart`, `traceparent`) | done |

That is all it takes for the request to be back in the list, and a mobile SDK does not have to send any span for it.

#### The device's session recording

Off by default, and turned on in Fita (`contract/device_replay.json`). Android is the reference (`android/fita-android-replay`): iOS, Flutter and React Native follow it, and React Native uses the native ones (`js/packages/react-native-replay`): on iOS, its views are read in `ios/ReactViews.mm`, by the same rules as `ReactViews.java`, and the Swift package is only in the pod of `@fita-sh/react-native`, because two copies of it in the app would be two SDKs. iOS (`swift/Sources/FitaReplay`) keeps every decision out of UIKit, so that what is covered is tested without a phone; SwiftUI says nothing of what is in it, and is one block. Flutter draws everything itself, in a single native view, and reads its own tree (`flutter/fita_sh_replay`), the same way on Android and iOS: the native side only draws the blocks it is given and makes the file, and the queue is the one in Dart. Fita can't check whether a picture was covered, so what is below is tested on a device, by the picture that leaves.

- [ ] the picture is **drawn by the SDK, not copied and then covered**: flat blocks, from the place of each thing in the tree (views, widgets, semantics). What was forgotten is then missing from the picture, and not readable in it. The screen itself is only looked at for colours, in a small copy (a point for every 6 points or more of the screen), in one buffer that is never written, sent or logged. Where the tree itself says the colours (Flutter, iOS), the screen isn't looked at;
- [ ] what isn't known is one block. The list of what is recognized grows; there is no list of what to cover;
- [ ] what the user types, picks or answers is always the same grey, whole, whatever it holds: a field (also a password's dots, and with its length), a picker, a check box, a switch, a progress, the selected item of anything that the app doesn't say is a tab (by the class or by the role, never by where it is or how wide: a Yes and a No at the bottom of the screen look the same as tabs), with the options next to it. Their colours say what was picked, so the grey has square corners and nothing of what is behind it shows. The same grey for a web page, a map, a video, a camera and the keyboard's place;
- [ ] a line of text is a bar, and its width goes in steps of several characters, so that a PIN and the end of a card don't say how many they are. The bar isn't cut at the edge of its own view, which is often exactly as wide as the text, and it grows from the side or the middle of the box around it: the left edge of a centred text tells its width as well;
- [ ] the colour of a block doesn't tell what is in it: a text is grey or of one of a few colours, by the colour the text has and not by how much ink there is; an image is one average, in few tones;
- [ ] a touch goes with its place only when the place says nothing: not on an option to pick (nor on the text next to its box), not on a key with a single character, not on a keypad (the text of the keys, or a grid of equal keys with no text), not on a web page or a large drawing. When the tree changed since it was last read, read it again before telling, or drop the touch;
- [ ] a framework with one kind of view for everything (React Native, and Flutter without semantics) says what is picked by its accessibility props, for the ones not chosen as well. Where an app gives none, things to press side by side that don't all look the same are covered, and the README says what is still not recognized;
- [ ] a cover also covers what the framework takes out of the covered view: React Native's new architecture puts the children of a view with only a role or a `testID` next to it;
- [ ] what goes past the edge of a view that cuts it isn't on the screen: a piece to show is limited by it;
- [ ] an SDK on top of the native one tells it whose visit it is, again on each return to the foreground, and tells each error once. The recording has one queue, the native one;
- [ ] a piece the app asks to show is copied apart, only that piece, and only when nothing was drawn between the reading and the copy and no finger is down; otherwise it is a block. A field inside it, and what may be drawn over it, stay covered;
- [ ] dialogs, sheets and menus are in the picture, over the screen behind them; a window protected from screenshots is one block;
- [ ] a picture on its way when the screen changes is thrown away, and so is what is within 1 s of a screen that is never recorded;
- [ ] it can be followed by whoever watches: the shapes of the lists, the buttons, the selected tab, the dialog, the keyboard's place and how far it scrolled;
- [ ] the first chunk that leaves for each `view` has the size, the snapshot and the `nav`, also after a chunk was dropped by a limit or let go by the minute that waits for an error;
- [ ] only the reading of the tree is on the main thread. The SDK measures all that it takes, on every thread and with the sending (what only counts its own two threads says half of it), slows down by itself (also on battery saver and when warm), and stops for the visit when it is too much;
- [ ] the test opens each screen with two different secrets of the same length, and a different answer in each thing to pick, and compares the pictures, which have to be the same; and, while something scrolls, animates or turns, looks for strokes as thin as a letter's. A control with the real screen proves that the search finds them (`android/e2e/src/main/java/sh/fita/scenario/ReplaySteps.java`, and `swift/e2e/Sources/FitaE2EApp/Replay.swift` with `swift/scripts/check-replay.py`).

#### The device's own spans

Off by default, and turned on in Fita: the screen until its first drawing, the request (also the one that never reached the server) and the app's start. React Native is the reference (`js/packages/react-native/src/traces.ts`, `settings.ts`, `network.ts` and `drawing.ts`, and `Starts.java` and `FitaStarts.mm` for the start); Android, iOS and Flutter are to follow.

- [ ] every case of `contract/device_spans.json`, from `happened` to `span`, and the `urls`, `screens`, `settings` and `sending` ones;
- [ ] Fita is asked only with consent, after `init` returns; the answer is good for 5 minutes, also in the next launch, and the last one of the run applies while a new one doesn't come. No answer is asked again after 1, 2, 4… up to 60 s, and what happened meanwhile (up to 30 spans) waits in memory;
- [ ] a refusal (`401`, `403`, `404`, a redirect) turns them off until the next launch, and what was waiting is thrown away;
- [ ] the span is decided at its end: consent, then the rate, then the draw by the `trace_id`; a failed request goes at any rate above 0, and an aborted one follows the draw;
- [ ] the beginning comes from the device's clock, and the duration from one that never goes back;
- [ ] the queue is apart from the others (512 KB, 24 h, 5 s, at most 100 spans and 60 KB each time), and never takes the place of an error. What was stored goes only after Fita's answer, and consent withdrawn deletes it;
- [ ] the ids of the span are the ones in the `traceparent` when the request goes to a target;
- [ ] `offline` and `dns` told apart by the system, not by the error: a name that was not found is the same error with and without internet (`getaddrinfo`, and what is built on it). Where the platform has no error of its own for being offline, ask it for a route (a UDP `connect` to a documentation address sends nothing), off the main thread; with no answer, it is `network`;
- [ ] with the traces off, in Fita or in the code, everything else is as if they did not exist;
- [ ] a time with no known beginning is not sent;
- [ ] the app's start follows the rules below, one by one.

##### The app's start

The three platforms have to measure the same thing, so these are the exact rules. When one of them is not met, nothing is sent: a wrong time is worse than none.

**The end**, for both kinds: the end of the first drawing with the app's own content. The system's splash screen and an empty window are not content. In React Native, it is the drawing after the first view of React's enters the activity or the window (`CONTENT_APPEARED`, `RCTContentDidAppearNotification`); in Flutter, the first drawing of the activity's window after Flutter has a frame (Flutter keeps the window from being drawn until then, so the end of its own frame is too early), and on iOS, the end of that frame; in a native app, the first drawing of the first activity or window. On Android, "drawn" is `registerFrameCommitCallback` (API 29 and later; before it, the message in front of the queue after `onDraw`, which leaves the render thread out); on iOS, the second `CADisplayLink` frame. Both are right to within one or two frames.

**Cold: the process was born to open the app.** From the birth of the process (Android: `Process.getStartElapsedRealtime()`; iOS: `p_starttime`) to the end. At most one per process, and only with all of these:

| | Android | iOS |
|---|---|---|
| the system started it for a screen | the importance is `IMPORTANCE_FOREGROUND`, read before the app's own code (a `ContentProvider`); and, from API 35 on, when `ApplicationStartInfo` has this process, its reason is the launcher, the recent apps or the start of an activity | `ActivePrewarm` is not `1` in the environment, read in `+load` (iOS takes it out after the launch) |
| the screen came right away | at most 2 s between the end of the app's `onCreate` (the first message of the main thread) and its first activity | at most 2 s between `didFinishLaunching` and the first time in the foreground |
| the person waited | the app did not go to the background before the end | the same |
| nothing else was shown before | the content is in the first activity to appear. One that only forwards to the next, without being resumed, is part of the start; after a splash activity that was shown, there is no start | the content is the first thing in the app's windows |
| in a hybrid app, no native screen came before | the framework's view is visible in the first drawing of the activity that has any content. The engine can be ready long before, behind a native screen: its first frame would count the time the person took to get there. The same for a warm one | the framework's view is visible in the first content of the app's windows |
| the SDK was on | `init` was called before the end | the same |
| it makes sense | at most 60 s | the same |

**Warm: the app had been drawn in this process, and has to put its screen up again.** At most 10 s, with the SDK on, and without going to the background before the end:

- **Android:** no activity of the app was left, and one is created. From its creation (`onActivityPreCreated` from API 29 on, `onActivityCreated` before) to the end;
- **iOS:** the app was in the background (`didEnterBackground`) and comes back. From `willEnterForeground` to the end.

**What is not a start:**

- on Android, coming back to an activity that was still there (`onStart` without `onCreate`), one created again by a change of configuration (`isChangingConfigurations`), and another activity on top;
- on iOS, coming back from the notification center, the control center or a call (`willResignActive` without `didEnterBackground`);
- the first screen of a process born for something else (a push, a service, a job, a prewarmed process), cold or warm. After it is drawn, the next ones count as warm.

A warm start on iOS is only the way back, since the window is never destroyed, and on Android the activity is built again: **compare the warm starts of one system with themselves**, not with the other's.

The start is measured where the system tells about it, in native code, and nothing is stored or sent there: the one that ends with the SDK off is thrown away. The consent, the rate and the sampling are the same as for every span, at the end. A hybrid SDK with a newer half than its native one (an update over the air) sends no starts, and says nothing.

### The end-to-end test
- [ ] `e2e/<language>.sh scenario` and `crash` follow `e2e/README.md`, with nothing but the environment;
- [ ] Fita runs the scenario against a real instance and checks through the same path its dashboard uses, and every check passes. The unit tests and the contract come before, and do not replace this one. The metrics checks only run for the languages in the `WITH_METRICS` list of Fita's `bin/sdk-e2e`: whoever has just ported them asks for theirs to be added;

### The rest
- [ ] the language's CI runs the tests and the contract on the minimum supported version and on the current ones;
- [ ] the package's `README.md`, short, like Node's, and the MIT license inside the package;
- [ ] the version starts at `0.1.0`, like the others.
