# Security

The SDKs run inside the server, the site and the app of whoever uses Fita. A defect here is a defect in all of them, which is why the rules below have no exceptions.

## How to report a vulnerability

Do not open a public issue. In the [Security](https://github.com/Transmuta/fita-sdk/security) tab of this repository, press **Report a vulnerability** and tell us what you found and how to reproduce it: only the people who maintain the packages read it. We respond within 2 business days, and the fix goes out before the disclosure.

## What the packages guarantee

- **No dependencies.** `@fita-sh/node` only imports modules from Node itself: whoever installs it receives no third-party code.
- **Nothing runs on install.** No package has `preinstall`, `install` or `postinstall`.
- **It never takes the app down.** An internal error becomes a warning in the console; with Fita down, the app carries on, and the flags answer the `fallback`.
- **The key only travels over HTTPS**, in the header, never in the URL. HTTP is only accepted for `localhost`.
- **Credentials do not leave.** Passwords, tokens and keys, by the field name, by the parameter name in a URL, and `Bearer …` or a JWT in the middle of a text become `[redacted]` before they enter the queue, including after `beforeSend`. In the JavaScript SDKs, an app can let one exact field name through (`redact.allow`), with a warning; `Bearer …` and a JWT have no such option. In the others, no option turns this off.
- **CPF, CNPJ (the Brazilian tax ids) and card numbers do not leave by default**, by the field name and by their format, in the value and in the field names. An email address the app writes in a log or an error does leave: the Fita dashboard masks it, and whoever does not want to send it hides the field with `redact: ['email']` and changes the text in `beforeSend`.
- **Outside text does not hang the app:** redaction is linear in the size of the text, and the contract measures it.
- **The published code is not minified**, so whoever audits it can read what will run.
- **Nothing internal goes along.** Every PR goes through `scripts/public-check.sh`, which rejects secrets (in any file, binary ones too, and in what one commit added and another removed), files that hold passwords, closed packages, people's e-mail addresses and any reference to Fita's internal systems. Commit messages go through the same check.

## How a package is published

1. The version gets into `main` through a reviewed PR (CI has to pass).
2. A tag makes CI run the whole verification and build the packages. No package is built on a personal machine, with one exception: the first version of the two Flutter ones, because pub.dev does not let a package be created from CI.
3. A person publishes. For almost all of them, they approve in GitHub's `publish` environment; on npm, Maven Central and Hex, they confirm again on the registry's site; on NuGet, they upload through the site the packages CI built.

Where the registry accepts it, CI identifies itself with the GitHub job's identity, with no stored password, and on npm the package shows which commit it came from (provenance). The token and the signing key for Maven Central, and the key of each PHP, Go and Swift mirror, are kept in the `publish` environment, which only opens with the approval.

The step by step is in `docs/publishing.md`.

## The CI

The CI actions are pinned by commit hash (the repository rejects any other form), and its token only reads. Besides GitHub's own actions, only three from outside are accepted, each one the official installer of its ecosystem: `pnpm/action-setup`, `astral-sh/setup-uv` (from the authors of uv) and `erlef/setup-beam` (from the Erlang Ecosystem Foundation). A new action gets on the list with its hash checked against the announced version and at least 7 days after its release.
