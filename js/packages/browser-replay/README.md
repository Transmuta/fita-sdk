# @fita-sh/browser-replay

Session replay for the [Fita](https://fita.sh) browser SDK: the visit becomes a video you can watch in Fita, linked to its user, pages, clicks and errors.

```sh
npm install @fita-sh/browser@~0.2.0 @fita-sh/browser-replay@~0.2.0
```

```js
import { fita } from '@fita-sh/browser';
import { replay } from '@fita-sh/browser-replay';

fita.init({
	key: 'fita_br_pub_…',
	replay: replay({ sampleRate: 0.1, onError: 1 })
});
```

- **`sampleRate`:** the fraction of visits recorded from the start. `0.1` (10%) by default.
- **`onError`:** the fraction of the other visits that start recording at the first error, including the last minute before it. `1` (all of them) by default.
- **`ignorePages` and `pages`:** where to record, by path, with `*` for any stretch: `ignorePages: ['/account/*', '/admin/*']` never records those pages, and `pages: ['/checkout/*']` records only those. Never record wins over everything, the visit with an error included; the visit goes on, and the page shows up as not recorded. Nothing of a page that is not recorded stays in memory.
- **What is chosen in Fita wins:** choosing how many visits to record, in the Analytics settings of the dashboard, changes the site within 5 minutes, without deploying it again; the options above apply to whatever nobody chose there. Turned off in Fita, it does not record. The pages never recorded chosen there add up with `ignorePages`, and Fita refuses a chunk from them at the door, whatever the SDK's version.
- **Private by default:** all text is sent with `*` in place of each letter, and images, videos, `svg`, `canvas` and `iframe` become blocks of the same size. To show them, use `maskAllText: false`, `blockAllMedia: false`, or mark a part of the page with `data-fita-unmask`. To hide one more part, use `data-fita-block`. **Form fields are never sent**, not even with the options, and a credential, a card number or a Brazilian document (CPF or CNPJ) written on the page is sent as `[redacted]`, even in visible text. The `redact` option of `fita.init` applies here too.
- **Consent:** the recording follows the consent of `@fita-sh/browser`. With `consent: 'pending'`, it only starts after `fita.consent(true)`, and when consent is withdrawn it stops and throws away what it had stored.

Sending, the public key and the visit are those of `@fita-sh/browser`: this package opens no new network path.

## Third-party code

The recording uses [rrweb](https://github.com/rrweb-io/rrweb) (MIT), **bundled** in the package at exactly the version we checked: the package has no dependency to install. The license notices of what is bundled are in `LICENSE`. It is separate from `@fita-sh/browser` because it is most of the size: whoever does not record sessions loads none of it.
