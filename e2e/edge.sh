#!/usr/bin/env bash
# The end-to-end test scenario (e2e/README.md) in a Cloudflare Worker (js/e2e/edge) on workerd, Cloudflare's runtime,
# with the built @fita-sh/edge: `scenario` or `crash`.
set -euo pipefail
cd "$(dirname "$0")/../js"
pnpm --silent --filter @fita-sh/edge build >/dev/null
case "${1:-}" in
	scenario | crash) exec node e2e/edge/drive.mjs "$1" ;;
	*) echo "usage: e2e/edge.sh scenario|crash" >&2; exit 64 ;;
esac
