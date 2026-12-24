#!/usr/bin/env bash
# The end-to-end test scenario (e2e/README.md) in a Nuxt app built for Node (js/e2e/nuxt), with @fita-sh/node's Nitro
# plugin, @fita-sh/node-tracing and @fita-sh/browser's Nuxt plugin (in a real Chromium), as a customer's app runs:
# `scenario` or `crash`.
set -euo pipefail
cd "$(dirname "$0")/../js"
pnpm --silent --filter @fita-sh/node --filter @fita-sh/node-tracing --filter @fita-sh/browser build >/dev/null
(cd e2e/nuxt && NUXT_TELEMETRY_DISABLED=1 pnpm --silent exec nuxt build >/dev/null)
case "${1:-}" in
	scenario | crash) exec node e2e/nuxt/drive.mjs "$1" ;;
	*) echo "usage: e2e/nuxt.sh scenario|crash" >&2; exit 64 ;;
esac
