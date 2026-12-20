#!/usr/bin/env bash
# The end-to-end scenario in Elixir (e2e/README.md): `scenario` or `crash`, in a customer's app
# (elixir/e2e) with the SDK and the tracing package as dependencies, run the way a real app would.
set -euo pipefail
cd "$(dirname "$0")/../elixir/e2e"
export MIX_ENV="${MIX_ENV:-prod}"
mix deps.get >/dev/null
mix compile >/dev/null
case "${1:-}" in
	scenario) exec mix run scenario.exs ;;
	crash) exec mix run crash.exs ;;
	*) echo "usage: e2e/elixir.sh scenario|crash" >&2; exit 64 ;;
esac
