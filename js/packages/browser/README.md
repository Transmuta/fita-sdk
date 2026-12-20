# @fita-sh/browser

The browser SDK for [Fita](https://fita.sh): product analytics, errors, logs and feature flags, with the project's **public** key. No dependencies.

```sh
npm install @fita-sh/browser
```

```js
import { fita } from '@fita-sh/browser';

fita.init({ key: 'fita_br_pub_…' });

signIn.onsuccess = (user) => fita.identify(user.id, { email: user.email, company: user.company });
if (fita.flag('new-checkout', false)) showNewCheckout();
fita.track('purchased', { revenue: 129.9, order: 88231 });
```

- **Automatic:** page views (also on SPA navigation), Web Vitals (LCP, INP, CLS, TTFB and FCP, measured by the browser itself), unhandled errors with the last 100 steps on the page (pages, clicks, `console` and requests, with the URL without its query), `console.warn` and `console.error` (`console: 'all'` sends everything), and the `traceparent` on requests to your own site, which links the request to the server's trace.
- **Traces and session replay are turned on in Fita,** in the Analytics settings of the dashboard, without deploying the site again: the fraction of visits to record, and the fraction of traces that start in the browser (the page load, the click or the screen change, and the request with its status). What is chosen there wins over the code, except for turning things off: `traces: false`, and a replay left out of `init`, stay off. Traces are off by default; once on, sampling is by `trace_id`, the same as on the server, and a failed request is always sent.
- **Options:** `sessionSampleRate` (the fraction of visits in Analytics), `logLevel`, `region`, `batch`, `vitals: false`, `breadcrumbs: false`. With `env: 'development'`, it writes what it would send to the console, and sends nothing.
- **Flags:** they answer right away, with the user's flags stored for 24 h; only the ones marked as available in the browser arrive. `await fita.ready()` waits for the first fetch. The exposure is sent once per flag and user in each visit, even when the page changes.
- **Consent:** `fita.init({ key, consent: 'pending' })` holds back Analytics and browser traces, and stores nothing on the device, until `fita.consent(true)`. Errors and logs are always sent, without identifying the user.
- **Privacy:** what the user types is never sent (a click sends the text of the button or link, and nothing from inside `data-fita-block`); passwords, tokens, `Bearer …`, JWTs, card numbers and Brazilian documents (CPF and CNPJ) become `[redacted]` before sending, also in URLs, in an object the site writes into a text (a `JSON.stringify` in the message) and in the texts of the session replay. The `redact` option applies to all of it.
- **The secret key is rejected:** it cannot be in the code of a page.

## Stack traces in your own source code

When a bundler builds your site or server, the error's stack arrives with the names and lines of the minified file. Upload the source map in the build, with Sentry's plugins for Vite and webpack (or with `sentry-cli sourcemaps inject` and `upload`), pointing to Fita's host and using the **secret** key, which stays only in CI:

```js
// vite.config.js
import { sentryVitePlugin } from '@sentry/vite-plugin';

export default {
	build: { sourcemap: 'hidden' },
	plugins: [
		sentryVitePlugin({
			url: 'https://in-br.fita.sh',
			authToken: process.env.FITA_KEY,
			org: 'my-company', // Fita does not use it: the project is the one the key belongs to
			project: 'my-shop',
			telemetry: false,
			sourcemaps: { filesToDeleteAfterUpload: ['dist/**/*.map'] }
		})
	]
};
```

The plugin puts an id in each file, and the SDK sends the ids of the files in the stack along with the error: no `release` needed. Without a plugin, nothing changes in what is sent.

Session replay comes in a separate package, because it includes third-party code. The full documentation is at https://fita.sh/docs/sdk.
