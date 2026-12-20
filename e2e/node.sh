#!/usr/bin/env bash
# The end-to-end test scenario on Node (e2e/README.md): `scenario` or `crash`, with the built packages and tracing on,
# as a customer's app would run.
set -euo pipefail
cd "$(dirname "$0")/../js"
pnpm --silent --filter @fita-sh/node --filter @fita-sh/node-tracing build >/dev/null
tracing=packages/node-tracing/dist/register.js
case "${1:-}" in
	scenario) exec node --import "./$tracing" packages/node/e2e/scenario.mjs ;;
	crash) exec node --import "./$tracing" packages/node/e2e/crash.mjs ;;
	*) echo "usage: e2e/node.sh scenario|crash" >&2; exit 64 ;;
esac
