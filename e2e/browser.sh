#!/usr/bin/env bash
# The scenario of the end-to-end test in the browser (e2e/README.md, "In the browser"), with the built
# package in a real Chromium. In the browser, the unhandled error happens inside the scenario itself:
# `crash` has no process to bring down.
set -euo pipefail
cd "$(dirname "$0")/../js"
pnpm --silent --filter @fita-sh/browser --filter @fita-sh/browser-replay build >/dev/null
case "${1:-}" in
	scenario) exec node packages/browser/e2e/scenario.mjs ;;
	crash) echo "in the browser, the unhandled error is in the scenario"; exit 0 ;;
	*) echo "usage: e2e/browser.sh scenario|crash" >&2; exit 64 ;;
esac
