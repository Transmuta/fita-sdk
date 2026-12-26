#!/usr/bin/env bash
# The end-to-end test scenario in Python (e2e/README.md): `scenario` or `crash`, with the package installed
# (not editable) and the tracing extra, as a customer's app would run. The environment lives in a .venv only
# for the end-to-end test, locked by uv.lock.
set -euo pipefail
cd "$(dirname "$0")/../python"
export UV_PROJECT_ENVIRONMENT="$PWD/.venv-e2e"
# reinstalled every time: uv keeps the wheel of a version it has already built, even when the code changed
run() { exec uv run --quiet --frozen --no-dev --no-editable --extra tracing --reinstall-package fita-sh "$@"; }
case "${1:-}" in
	scenario) run python e2e/scenario.py ;;
	# crash turns the SDK on through fita-run, without a line of Fita in the code
	crash) run fita-run python e2e/crash.py ;;
	*) echo "usage: e2e/python.sh scenario|crash" >&2; exit 64 ;;
esac
