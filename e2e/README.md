# The end-to-end test

An SDK is only ready after it sends real data to a real Fita, and that data shows up there the way it does for anyone using it. Unit tests prove the package; this one proves the whole path.

The scenario is the same in every language. Each one has an `e2e/<language>.sh` with two commands, and they only know what a customer's app knows: the environment variables.

| Variable | What it is |
|---|---|
| `FITA_KEY` | the secret key of the test project |
| `FITA_HOST` | the test ingest host |
| `FITA_SERVICE` | `scenario` |
| `FITA_RELEASE` | the code of the run, which marks everything it sends |
| `FITA_SAMPLE_RATE` | `0`: no trace is sampled, and only the one from the request with an error arrives (whole) |

## `scenario`

In this order, and it exits with 0 only if every answer from the SDK is the expected one:

1. starts the SDK without passing anything in code (everything comes from the environment);
2. `flag('new-checkout', false)` right after `init`, before the rules arrive: `false`;
3. `ready(5000)`: `true`;
4. inside an HTTP request that the app itself receives (on a server of the scenario, on a free port, called with `?token=must-not-leak` in the URL), as the user `u_4932` (`withUser` or the language's way):
   - `flag('new-checkout', false)` and `flag('internal-limit', false)`: `true` for both (the server receives every flag);
   - `identify('u_4932', { email: 'ana@example.com', company: 'Shop X' })`;
   - `track('purchased', { revenue: 129.9, order: 88231 })`;
   - `info('charging order', { order: 88231, password: 'must-not-leak', cpf: '529.982.247-25' })`;
   - through the log the language already has (`console` in Node, `logging` in Python…): `order 88231 confirmed`;
   - a `check stock` span, opened by the app's OpenTelemetry inside the request and closed without an error;
   - `captureError` of an error `gateway down <run>`, caused by another one, `database timeout`, with `{ order: 88231 }`;
   - the metrics, in the languages that already have them: `metric('orders.paid', 1, { gateway: 'pix', password: 'must-not-leak' }, { type: 'counter' })` twice, `metric('queue.emails', 7)` and `metric('charge.duration', 0.2, {}, { type: 'histogram', unit: 's' })`;
   - the request responds 502;
5. a second request, `/v1/stock`, which only does `info('stock checked')` and responds 200, without an error;
6. `close(10000)`: `true`.

## `crash`

Starts the SDK and lets an error `unhandled crash <run>` escape without being handled. The process has to exit with the code it would exit with without the SDK (1; in Go, 2, the panic's; in PHP, 255, the fatal error's; in .NET, 134, that of the `SIGABRT` the runtime ends with on Linux), and the error has to arrive.

## What Fita has to show afterwards

- the log `charging order` with the user `u_4932` and the variant `on` of `new-checkout`, the password hidden, the CPF as `[redacted]`, and neither of them in clear text anywhere. In the server SDKs and in Flutter, also `prompt_tokens`, `hasPassword` and the `token_count` that `allow` lets through, all in the clear, and `reset_token` hidden;
- the request's trace, with the same `trace_id` as the log: with the user `u_4932`, the error, the variant `on` of `new-checkout` on the span, the log inside it, and the `token` in the URL hidden;
- that trace whole, even with rate 0: the `check stock` span, which had no error, is in it;
- the log `stock checked` with its `trace_id`, and no trace with that id: the request without an error, not sampled, does not become a trace;
- the log `order 88231 confirmed`, which came from the language's own log;
- both errors, each with its message;
- the user `u_4932` with the company `Shop X`, the email masked and the event `purchased` of 129.90;
- the exposure of both flags, with the user in the variant `on` of each;
- the handled error and the request counted in the variant `on` of `new-checkout` (the flag read before them, for the same user);
- with the public key, only the flag `new-checkout` (marked for the browser); with the secret one, both;
- in the languages that already have metrics: `orders.paid` as a counter, with a single row, the sum 2, the `gateway` and the password hidden; `queue.emails` at 7; `charge.duration` as a distribution, in seconds; `http.server.request.duration` with both requests, one with status 502 and the other with 200, and without the URL in any label; and `process.memory.usage` (except in PHP, which has no process metrics). All of them with `service` `scenario`.

## In a framework and on the edge

`e2e/sveltekit.sh`, `e2e/nuxt.sh` and `e2e/next.sh` run the server scenario in an app of each framework, built and served as in production, with tracing on (`node --import @fita-sh/node-tracing/register`): SvelteKit with adapter-node (`js/e2e/sveltekit`, with `fitaHandle` and `fitaHandleError`), Nuxt on Nitro's node-server (`js/e2e/nuxt`, with `fitaNitro` and `fitaNuxtPage`) and Next with `next start` (`js/e2e/next`, with `onRequestError` in `instrumentation.js`). The three share one driver (`js/e2e/drive.mjs`). Besides the requests above, it calls `/v1/boom`, a route that throws as the session's user (the error has to arrive once, as unhandled, with that user and the route's method and path), `/orders/1` and `/orders/2` (the request metric has to carry the route, `/orders/[id]` or `/orders/:id`, never the id), and a page that doesn't exist (its 404 isn't an error). The request with the user comes with a session cookie, which the app turns into the user (SvelteKit's hook, Nuxt's `user` option, Next's `withUser` in the route).

Then the browser's half, in a real Chromium (`js/e2e/browser.mjs`): on `/shop`, a click to `/shop/88231` breaks in the browser (a `load` in SvelteKit, a page's setup in Nuxt, a client component under an error boundary in Next), and a click to `/shop/missing` is the app's 404. The page has to send `client crashed <run>` once, as unhandled, with the framework's mechanism (`sveltekit`, `nuxt`, `nextjs`) and the route's template (`/shop/[item]`, `/shop/:item`) in place of the address; the 404 sends nothing, and the SDK writes nothing to the page's console. The page needs the **public** key: with `FITA_PUBLIC_KEY` (and `FITA_SITE_PORT`, the app's port, as in the browser's scenario, for the address the project accepts), it talks to the test Fita, and Fita has to show that error in Errors once, unhandled, and no second copy of it (Fita drops the copy of an event it already has, and counts it in the ingest's `errors_repeated`). The driver's own count can't see a request the page sends as it goes away, and the tab leaves `/shop/88231` right after the error, while Fita has not answered yet: only Fita's count shows whether the SDK sent it again. Without it, the page gets a placeholder public key and the driver plays Fita's part for the page, checking what it sent.

Nitro and Next keep the process up when an error escapes, as they do without the SDK: in `crash`, the run waits for the SDK to send it, then exits with 1 and writes `unhandled crash <run>`, as a process the error ended would.

`e2e/edge.sh` runs it in a Cloudflare Worker on workerd (`js/e2e/edge`), with `withFita`. What doesn't exist on the edge is left out: the `check stock` span, the metrics and the language's own log (the line `order 88231 confirmed` is a log of its own). In `crash`, the error escapes the handler: the Worker answers 500, and the run exits with 1 and writes `unhandled crash <run>`, as a process the error ended would. Fita has to show the same, without traces and without metrics.

## In the browser

The scenario runs in a fake shop (`FITA_SITE_PORT`), opened in a real Chromium, with the **public** key (`FITA_PUBLIC_KEY`). The test Fita allows browser logs from the shop's address, and in it the project is set to record every visit and to send every browser trace. On the page, in this order:

1. `init` with the public key, `FITA_HOST`, `FITA_RELEASE` and session replay (`replay({ sampleRate: 0, onError: 0 })`, from `@fita-sh/browser-replay`: by the code it records nothing, and what turns it on is the choice made in Fita); the page view goes out by itself;
2. `flag('new-checkout', false)` before the flags arrive: `false`; `ready(5000)`: `true`;
3. `identify('u_4932', { email: 'ana@example.com', company: 'Shop X' })` and `ready` again;
4. `flag('new-checkout', false)`: `true`; `flag('internal-limit', false)`: `false`, because it is not marked for the browser;
5. `track`, `info('charging order', …)` and the error with a cause, as on the server; the browser's log is `console.warn('order 88231 confirmed')`;
6. an error `unhandled crash <run>` escapes in a `setTimeout`, unhandled;
7. a call `fetch('/api/order?token=…')` to the shop itself, which has to receive the `traceparent`, with the browser's mark in the span id (`contract/browser.json`);
8. a click on the Buy button, which calls `POST /api/checkout?token=…` and gets 201;
9. `close(10000)`: `true`; and the SDK wrote nothing to the site's console.

Afterwards, Fita has to show the same as on the server (the log, the redaction, the errors, the user with the page view, the exposure of `new-checkout` only); the replay of the visit, from the user `u_4932`, with the error marked, and the error in Errors leading to it; and the visit's traces: the page load, and the click on Buy with the purchase under it, without the `token` anywhere. A browser-only trace does not count in the server's requests. When the shop's server sends its part (the test Fita plays that role, with the id that arrived in the `traceparent`), the request shows up in the list like any other, and when opened it shows the click on top.

## On mobile

Android, iOS, Flutter and React Native use the **public** key (`FITA_PUBLIC_KEY`), like the browser, with `FITA_HOST` and `FITA_RELEASE`. The app runs on a real or emulated device; the address of the test Fita is the machine's (`127.0.0.1`), which the emulator reaches through `adb reverse` on Android. `e2e/<language>.sh` builds and installs the test app, runs each step and returns 0 only if every answer from the SDK is the expected one. There are three commands:

**`scenario`**, in this order:
1. `init` with the public key, `FITA_HOST` and `FITA_RELEASE`;
2. `flag('new-checkout', false)` before the flags arrive: `false`; `ready(5000)`: `true`;
3. `identify('u_4932', { email: 'ana@example.com', company: 'Shop X' })` and `ready` again;
4. `flag('new-checkout', false)`: `true`; `flag('internal-limit', false)`: `false`, because it is not marked for the browser and mobile;
5. the `checkout` screen appears, through whatever the SDK uses to catch screens by itself on the platform (the `Activity`, the `UIViewController`, the `Navigator`, React Navigation); only where there is no way to do that, through the screen call;
6. `track('purchased', { revenue: 129.9, order: 88231 })`, `info('charging order', { order: 88231, password: 'must-not-leak', cpf: '529.982.247-25' })` and the error `gateway down <run>` with a cause, as on the server; on iOS, Flutter and React Native, also a log with `Bearer must-not-leak1` in a 30 KB text built to hang a regular expression, which returns in less than 1 s;
7. through the log the SDK catches by itself on the platform: `order 88231 confirmed`;
8. the `traceparent` of a call to the app's API carries the device's mark in the span id (`contract/browser.json`): on Android and React Native, a fake shop checks the header that arrived; on iOS and Flutter, it is what `Fita.traceparent` returns;
9. `close(10000)`: `true`.

**`crash`**: starts the SDK and lets an error `unhandled crash <run>` escape without being handled. The app closes as it would close without the SDK, and the error is kept on the device. `e2e/<language>.sh` checks that the app went down the platform's way and exits with 0 only then.

**`reopen`**: opens the app again, starts the SDK, which sends the error it kept, and `close(10000)`: `true`. Exits with 0.

Afterwards, Fita has to show the same as in the browser (the log, the redaction, both errors, the user with the screen view, the exposure of `new-checkout` only) and, on Android, Flutter and React Native, the device's traces: the app's start, the `/checkout` screen and a request with its status. On Android, and on Flutter and React Native for Android, also the recording of the visit, which the project turns on, from the user `u_4932`.

**`symbols`** (Android, Flutter and React Native), the only one with the **secret** key, in `FITA_KEY`: sends the symbols of the built app, as a customer does in CI. It exits with 0 only when Fita has read the files, and the stack of the errors then shows the file and line of the test app. On Flutter and React Native, it is the package's command, and the errors are the two from the scenario.

On Android, the symbols go out in the build itself, through the Gradle plugin: `symbols` builds the app again, minified and with the run's version, checks that the key is not in the APK, and runs in it a handled Java error (`insufficient funds <run>`), a native crash and the next launch. Fita has to show the stack of both translated: `checkBalance` and `charge` in `Payment.java`, with the type `InsufficientFunds`, and `approve` and `charge_card` in `checkout.c`, with the user and the version from when the app closed.

On Flutter and React Native, `starts` opens and leaves the app in each way and checks which of them become an `app.start` of the device traces (`docs/new-language.md`, "The app's start"). It needs a Fita that asks for all of them: the device traces on in the project, at 100%, or `e2e/fake_fita.py`, which always answers that.

On React Native for Android, `traces` goes through the screens (one of them takes 300 ms to draw) and makes requests that answer, answer late, fail, are aborted and time out. `e2e/fake_fita.py traces <folder>` then checks each span and its time.

On React Native for Android, `replay` does the same as the Android one below, with React Native's own views: every screen with two secrets and two different answers, in an app as it is and in one R8 went through. It brings its own stand-in for Fita (`e2e/fake_fita.py`), and `js/e2e/react-native-replay.mjs` follows the app, touches it and compares the pictures in Chromium. `FITA_PICTURES` says where the pictures, real and sent, go. On the iOS simulator (`e2e/react-native-ios.sh replay`) it is the same test, against the `e2e/fake_fita.py` of the other steps; the app touches itself, because nothing outside does, and the build only goes on with a single copy of the Swift package in the app.

On Android, `replay` opens screens with a secret in every kind of view, twice, each time with another secret, and compares the pictures that leave: they have to be the same. It also scrolls, animates, turns the device and changes screens while it records. `e2e/android-weight.sh` measures what the recording weighs on a real phone, with it and without it in turns, and removes the app at the end.

On Flutter, `replay` does the same on Android, in debug and in release, with a Fita inside the app: each screen with two secrets and two answers, dialogs, menus, the keyboard, a view of Android's and a protected window, and then what scrolls, animates, turns and changes. The same comparison runs on the real screens, where it has to find the difference. It also says what each part of the recording takes, and `FITA_KEEP=<folder>` keeps the pictures.

On Android, `starts` and `traces` bring a fake Fita inside the app: `starts` compares each launch with the time Android itself gives (`am start -W`), and `traces` checks the screens, the requests and why each one had no answer, offline included, in debug and with R8.

The test Fita, the account and the checks are set up by Fita itself, outside this repository.
