#!/usr/bin/env bash
# The coverage of the SDK's two packages, adding each one's tests to the integrations': Phoenix, Ecto,
# Oban and the HTTP clients only run for real there. Fails if a package falls below its floor (the
# `test_coverage` in mix.exs). The line-by-line report is in `<package>/cover/`.
#
# Ecto needs a Postgres (FITA_SDK_TEST_DATABASE_URL, see integrations/test/test_helper.exs).
set -euo pipefail
cd "$(dirname "$0")/.."

rm -rf fita_sh/cover fita_sh_tracing/cover
for package in fita_sh fita_sh_tracing; do
	(cd "$package" && mix test --cover --export-coverage "$package")
done
(cd integrations && mix test --cover)

# both reports, even if the first one doesn't reach the floor
failed=0
for package in fita_sh fita_sh_tracing; do
	(cd "$package" && MIX_ENV=test mix test.coverage) || failed=1
done
exit "$failed"
