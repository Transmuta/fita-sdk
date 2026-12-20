#!/usr/bin/env bash
# The end-to-end test scenario in Go (e2e/README.md): `scenario` or `crash`, in a customer's app (go/e2e)
# with the SDK and the traces as dependencies, compiled and run like a real app.
# The versions come from the app's go.sum (-mod=readonly: nothing is downloaded beyond what is locked there).
set -euo pipefail
cd "$(dirname "$0")/../go/e2e"
case "${1:-}" in
	scenario | crash) ;;
	*) echo "usage: e2e/go.sh scenario|crash" >&2; exit 64 ;;
esac
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
go build -mod=readonly -o "$dir/app" "./$1"
code=0
"$dir/app" || code=$?
exit "$code"
