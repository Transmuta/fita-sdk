#!/usr/bin/env bash
# The end-to-end test scenario (e2e/README.md) in a Next app (js/e2e/next), built with `next build` and served with
# `next start`, with @fita-sh/node in instrumentation.ts, @fita-sh/node-tracing and @fita-sh/browser's error boundary
# helper (in a real Chromium), as a customer's app runs: `scenario` or `crash`. Next writes the page's public variables
# into the build, so the page's key and host are set here: the public key (FITA_PUBLIC_KEY), or a placeholder that the
# driver answers for (js/e2e/browser.mjs).
set -euo pipefail
cd "$(dirname "$0")/../js"
pnpm --silent --filter @fita-sh/node --filter @fita-sh/node-tracing --filter @fita-sh/browser build >/dev/null
(cd e2e/next && NEXT_TELEMETRY_DISABLED=1 \
	NEXT_PUBLIC_FITA_KEY="${FITA_PUBLIC_KEY:-fita_br_pub_test1234567890}" \
	NEXT_PUBLIC_FITA_HOST="${FITA_HOST:-http://127.0.0.1:9}" \
	NEXT_PUBLIC_FITA_RELEASE="${FITA_RELEASE:-}" \
	pnpm --silent exec next build >/dev/null)
case "${1:-}" in
	scenario | crash) exec node e2e/next/drive.mjs "$1" ;;
	*) echo "usage: e2e/next.sh scenario|crash" >&2; exit 64 ;;
esac
