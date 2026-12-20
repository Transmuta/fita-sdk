#!/usr/bin/env bash
# Builds pcov, which measures the coverage (coverage.php), in the given folder, and prints its path. It does not turn it
# on in php.ini: only whoever measures loads it, through PCOV_SO.
#
#   PCOV_SO="$(php/scripts/pcov.sh /tmp/pcov)" php php/scripts/coverage.php fita 90
#
# The last published version (1.0.12) does not compile on PHP 8.6. This is the commit of November 25, 2026, which does,
# and git checks it by its own hash. When a new version comes out, replace it with that version's commit.
set -euo pipefail
commit=3795c08561d69ca7f55f693492de59a65a6a182d
dir="${1:?usage: pcov.sh <folder>}"
mkdir -p "$dir"
cd "$dir"
{
	git init -q .
	git fetch -q --depth 1 https://github.com/krakjoe/pcov "$commit"
	git checkout -q "$commit"
	phpize
	./configure --enable-pcov
	make
} >&2
echo "$PWD/modules/pcov.so"
