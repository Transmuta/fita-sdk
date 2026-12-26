# @fita-sh/browser

The browser SDK for [Fita](https://fita.sh): product analytics, errors, logs and feature flags, with the project's **public** key. No dependencies.

```sh
npm install @fita-sh/browser@~0.2.0
```

```js
import { fita } from '@fita-sh/browser';

fita.init({
	key: 'fita_br_pub_…',
	service: 'shop-web', // the site's name in Fita: `browser` without it
	release: import.meta.env.VITE_RELEASE // the deploy's version (the commit), so Fita tells which deploy an error started in
});

signIn.onsuccess = (user) => fita.identify(user.id, { email: user.email, company: user.company });
if (fita.flag('new-checkout', false)) showNewCheckout();
fita.track('purchased', { revenue: 129.9, order: 88231 });
```

- **Automatic:** page views (also on SPA navigation), Web Vitals (LCP, INP, CLS, TTFB and FCP, measured by the browser itself), unhandled errors with the last 100 steps on the page (pages, clicks, `console` and requests, with the URL without its query), `console.warn` and `console.error` (`console: 'all'` sends everything), and the `traceparent` on requests to your own site, which links the request to the server's trace.
- **Traces and session replay are turned on in Fita,** in the Analytics settings of the dashboard, without deploying the site again: the fraction of visits to record, and the fraction of traces that start in the browser (the page load, the click or the screen change, and the request with its status). What is chosen there wins over the code, except for turning things off: `traces: false`, and a replay left out of `init`, stay off. Traces are off by default; once on, sampling is by `trace_id`, the same as on the server, and a failed request is always sent.
- **What it picks up on its own is chosen in Fita too,** item by item, in the same settings: the console (off, warnings and errors, or everything), the unhandled errors, the page views and the Web Vitals. Each visit asks Fita once (the answer is cached by the browser for 5 minutes); on the first page, what the SDK picked up waits for the answer, up to 3 s, and goes by the code if none comes. The same rule: what was chosen in Fita wins, off on either side is off, and what nobody chose follows the code (`console`, `captureUncaught`, `pageviews`, `vitals`). What the code asks for (`fita.info`, `captureError`, `track`) is never held back, and Fita stops storing what was turned off even from an SDK that does not ask.
- **Options:** `service` (the site's name in logs and errors; `browser` without it, so every site of the project lands in the same one), `release` (the deploy's version: give it at build time, from your CI's commit, as the browser has no environment to read it from), `host` (another address to send to: a proxy on the site's own domain, against ad blockers, or a Fita of your own; HTTPS, except for `localhost`), `sessionSampleRate` (the fraction of visits in Analytics), `logLevel`, `region`, `batch`, `vitals: false`, `breadcrumbs: false`. With `env: 'development'`, it writes what it would send to the console, and sends nothing.
- **Flags:** they answer right away, with the user's flags stored for 24 h; only the ones marked as available in the browser arrive. `await fita.ready()` waits for the first fetch. The exposure is sent once per flag, user and variant in each visit, even when the page changes. A page rendered on the server can hand over the flags the server already decided, so the first paint has the right variant: `fita.init({ key, bootstrap: { flags } })`, with `flags` from `fita.getBrowserFlags()` in `@fita-sh/node`, written in the page with its `toHtmlJson`. They apply until Fita's answer arrives, which replaces them.
- **Flags by what the app knows about the user:** `fita.identify(user.id, { properties: { plan: 'pro' } })`. The properties only decide flags; those named in `init({ keepProperties: ['plan'] })` are also kept and shown on the person's page in Fita.
- **Consent:** `fita.init({ key, consent: 'pending' })` holds back Analytics and browser traces, and stores nothing on the device, until `fita.consent(true)`. Errors and logs are always sent, without identifying the user.
- **Privacy:** what the user types is never sent (a click sends the text of the button or link, and nothing from inside `data-fita-block`); passwords, tokens, `Bearer …`, JWTs, card numbers and Brazilian documents (CPF and CNPJ) become `[redacted]` before sending, also in URLs, in an object the site writes into a text (a `JSON.stringify` in the message) and in the texts of the session replay. The `redact` option applies to all of it.
- **The secret key is rejected:** it cannot be in the code of a page.

## Frameworks

SvelteKit, Nuxt and Next catch what breaks while rendering or navigating in the browser, show their error page, and only write the error to the console: it never escapes to the page, so the SDK alone doesn't see it. Each one has a path of the package that hands it over, and none brings the framework (it belongs to the site). The error goes once, as unhandled, and only when it is a failure: an answer the site chose (SvelteKit's `error(404)`, a `createError` with a 3xx or 4xx in Nuxt, Next's `notFound()`) stays out. It carries the route's template (`/orders/[id]`) in place of the page's address; without a route, no address goes. The steps before it keep the pages' paths, as for any error on the page. Turning the unhandled errors off in Fita turns these off too. The server's half of each is in `@fita-sh/node`.

| Framework | How                                                                                                                                                 |
| --------- | --------------------------------------------------------------------------------------------------------------------------------------------------- |
| SvelteKit | `export const handleError = fitaHandleError(fita, yourHandleError)` in `src/hooks.client.ts`, from `@fita-sh/browser/sveltekit` (yours is optional) |
| Nuxt      | `fitaNuxt(fita, nuxtApp)` inside `defineNuxtPlugin` in `plugins/fita.client.ts`, from `@fita-sh/browser/nuxt`                                       |
| Next      | `captureBoundaryError(fita, error, { route })` in the effect of `app/error.tsx` and `app/global-error.tsx`, from `@fita-sh/browser/next`            |

**SvelteKit:** `fita.init` goes at the top of `src/hooks.client.ts`, which runs once when the site starts in the browser, with the public key from SvelteKit's public environment (`$app/env/public` in SvelteKit 3, declared in `src/env.ts`; `$env/static/public` in SvelteKit 2):

```ts
// src/hooks.client.ts
import * as env from '$app/env/public';
import { fita } from '@fita-sh/browser';
import { fitaHandleError } from '@fita-sh/browser/sveltekit';

fita.init({ key: env.PUBLIC_FITA_KEY ?? '', service: 'shop-web' });
export const handleError = fitaHandleError(fita, yourHandleError);
```

Your `handleError` still decides what the page shows, and keeps its type (`HandleClientError`); without one, the error is written to the console, as SvelteKit's own hook does.

**Nuxt:** it listens to Nuxt's `vue:error` and `app:error` hooks, and leaves Vue's `errorHandler`, Nuxt's error page and the console as they were. A computed that throws while rendering throws again as Vue renders the error page, as two errors broken at the same line: it goes once.

```ts
// plugins/fita.client.ts
import { fita } from '@fita-sh/browser';
import { fitaNuxt } from '@fita-sh/browser/nuxt';

export default defineNuxtPlugin((nuxtApp) => {
	fita.init({ key: useRuntimeConfig().public.fitaKey });
	fitaNuxt(fita, nuxtApp);
});
```

**Next:** `fita.init` runs once, in the browser, from a client component that the root layout renders (or in `instrumentation-client.ts`, from Next 15.3), with the public key from a `NEXT_PUBLIC_` variable, which Next writes into the build:

```tsx
// app/fita.tsx, rendered by app/layout.tsx
'use client';
import { fita } from '@fita-sh/browser';

if (typeof window !== 'undefined')
	fita.init({ key: process.env.NEXT_PUBLIC_FITA_KEY ?? '', service: 'shop-web' });

export function Fita() {
	return null;
}
```

Then, in each error boundary, as `@sentry/nextjs` documents with `captureException`. An error with a `digest` broke on the server, and the browser only gets a copy without its stack: `onRequestError` of `@fita-sh/node/next` already sent it, so it stays out. Next doesn't tell the browser the route's template: give it in `route`, or no address goes.

```tsx
// app/orders/[id]/error.tsx (and app/global-error.tsx)
'use client';
import { useEffect } from 'react';
import { fita } from '@fita-sh/browser';
import { captureBoundaryError } from '@fita-sh/browser/next';

export default function OrderError({ error }: { error: Error & { digest?: string } }) {
	useEffect(() => captureBoundaryError(fita, error, { route: '/orders/[id]' }), [error]);
	return <h1>Something broke</h1>;
}
```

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
