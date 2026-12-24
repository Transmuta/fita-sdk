#!/usr/bin/env bash
# The end-to-end test scenario (e2e/README.md) in a SvelteKit app built with adapter-node (js/e2e/sveltekit), with
# @fita-sh/node's SvelteKit hooks, @fita-sh/node-tracing and @fita-sh/browser's client hook (in a real Chromium), as a
# customer's app runs: `scenario` or `crash`.
set -euo pipefail
cd "$(dirname "$0")/../js"
pnpm --silent --filter @fita-sh/node --filter @fita-sh/node-tracing --filter @fita-sh/browser build >/dev/null
(cd e2e/sveltekit && pnpm --silent exec vite build >/dev/null)
case "${1:-}" in
	scenario | crash) exec node e2e/sveltekit/drive.mjs "$1" ;;
	*) echo "usage: e2e/sveltekit.sh scenario|crash" >&2; exit 64 ;;
esac
