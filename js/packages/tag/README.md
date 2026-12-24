# The site tag

Fita's SDK for the browser (`@fita-sh/browser`) and session replay (`@fita-sh/browser-replay`) in a script tag, for a site that doesn't use npm. It is the same code as the two packages, in a single file, with no imports, served by Fita.

```html
<script
	src="https://fita.sh/v1.1.js"
	integrity="sha384-…"
	crossorigin="anonymous"
	data-key="fita_br_pub_…"
	defer
></script>
```

Once loaded, `window.fita` is the whole client, as in the package: `fita.track`, `fita.identify`, `fita.info`, `fita.captureError`, `fita.flag`, `fita.consent`…

| Attribute                                                                | What it does                                                                                         | Without it                   |
| ------------------------------------------------------------------------ | ---------------------------------------------------------------------------------------------------- | ---------------------------- |
| `data-key`                                                               | the project's **public** key (the secret one is refused)                                             | the tag stays off            |
| `data-host`                                                              | another ingest host, such as a proxy on the site's domain                                            | the one for the key's region |
| `data-env`                                                               | the environment                                                                                      | `production`                 |
| `data-release`                                                           | the site's release                                                                                   | none                         |
| `data-consent`                                                           | `pending` holds everything until `fita.consent(true)`                                                | `granted`                    |
| `data-console`                                                           | `all` sends the whole console, `off` sends nothing                                                   | warnings and errors          |
| `data-keep-properties`                                                   | the user's properties Fita keeps, separated by commas (`plan,country`); the others only decide flags | none                         |
| `data-replay`                                                            | `off` turns session replay off                                                                       | on                           |
| `data-replay-sample-rate`                                                | the fraction of visits that are recorded                                                             | `0.1`                        |
| `data-replay-on-error`                                                   | the fraction of the others that start recording at the first error                                   | `1`                          |
| `data-mask-text`                                                         | `false` shows the page's text (form fields never leave)                                              | hidden                       |
| `data-block-media`                                                       | `false` shows images and video                                                                       | hidden                       |
| `data-replay-pages`                                                      | the only pages recorded, by path with `*`, comma separated                                           | all of them                  |
| `data-replay-ignore-pages`                                               | the pages never recorded, likewise                                                                   | none                         |
| `data-region`                                                            | the region (`br`, `us`, `de`); the key's is the one used                                             | the key's                    |
| `data-service`                                                           | the site's name in logs and errors                                                                   | `browser`                    |
| `data-log-level`                                                         | the minimum log level (`debug`, `info`, `warn`, `error`)                                             | `info` in production         |
| `data-session-sample-rate`                                               | the fraction of visits that go to Analytics                                                          | `1`                          |
| `data-vitals`                                                            | `off` doesn't measure Web Vitals                                                                     | measured                     |
| `data-traces`                                                            | `off` turns browser traces off on this site                                                          | what was chosen in Fita      |
| `data-breadcrumbs`                                                       | `off` sends errors without the page's last steps                                                     | with the steps               |
| `data-batch-interval-ms`, `data-batch-max-items`, `data-batch-max-bytes` | the batch                                                                                            | `1000`, `100`, `61440`       |

How much to record and how many traces to send is chosen in the Fita dashboard, on the connect data page (Conectar dados), under Analytics, without touching the tag: the choice made there wins over `data-replay-sample-rate`, `data-replay-on-error` and `data-replay-pages`, and the pages never recorded chosen there add up with `data-replay-ignore-pages`. The same goes for what the tag picks up on its own: the console, the unhandled errors, the page views and the Web Vitals (see the `@fita-sh/browser` README). An `off` in the tag always applies.

## The browser checks the file

On the connect data page (Conectar dados), Fita gives you the line with the version in the address (`https://fita.sh/v1.1.js`) and its fingerprint (`integrity="sha384-…" crossorigin="anonymous"`). With both, the browser only runs the published file: if someone replaces it, even on Fita's server, the browser refuses it. A published version never changes, and a fix arrives by changing the line. There is no address that updates itself.

## Stacks in your original code

If the site's code goes through a bundler, Sentry's plugins for Vite and webpack send the source map to Fita in the build and put an id in each file; the tag sends the ids of the files in the stack along with the error. The plugin's configuration is in the `@fita-sh/browser` README.

## The file

`pnpm build` generates `dist/v1.js`, minified, which is the one served (the site loads the file directly, with no bundler to minify it), and `dist/v1.readable.js`, the same code without minifying, for whoever wants to read what runs. The whole LICENSE goes at the start of both, with the notices of rrweb and base64-arraybuffer, which are embedded.

This package is not published to npm: if you use npm, install `@fita-sh/browser` and `@fita-sh/browser-replay`.
