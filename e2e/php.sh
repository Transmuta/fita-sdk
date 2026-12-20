#!/usr/bin/env bash
# The end-to-end scenario in PHP (e2e/README.md): `scenario` or `crash`, in a customer's app (php/e2e) with the SDK
# and tracing installed by Composer like a real app (copied, not linked), pinned by composer.lock. PHP errors go to
# stderr, as with the production php.ini.
set -euo pipefail
cd "$(dirname "$0")/../php/e2e"
composer install --no-interaction --no-progress --quiet
# the package from the repository goes in again on every run: the test runs the current code
composer reinstall --no-interaction --no-progress --quiet fita-sh/fita fita-sh/fita-tracing
run() { exec php -d display_errors=0 -d log_errors=1 -d error_log= "$@"; }
case "${1:-}" in
	scenario) run scenario.php ;;
	crash) run crash.php ;;
	*) echo "usage: e2e/php.sh scenario|crash" >&2; exit 64 ;;
esac
