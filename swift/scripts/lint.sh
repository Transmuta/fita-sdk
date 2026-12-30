#!/usr/bin/env bash
# The analyzer: the swift-format that comes with Swift (the style, and what the code cannot have, such as `!` and
# `try!` without the reason written beside it) and the compiler's warnings as errors. The warnings go here, not in
# Package.swift: a package with `unsafeFlags` cannot be anyone's dependency.
#   scripts/lint.sh             checks
#   scripts/lint.sh fix         puts in style what can be fixed automatically
# Extra build options (a build folder, for example) go in SWIFT_BUILD_FLAGS.
set -euo pipefail
cd "$(dirname "$0")/.."

# The Apple/ folders are left out of the style check: they only compile on a Mac, and whoever changes them needs one.
files=()
while IFS= read -r file; do files+=("$file"); done < <(
	find Package.swift Sources Tests fita-swift-log e2e -name .build -prune -o -name '*.swift' ! -path 'Sources/*/Apple/*' -print | sort
)
if [ "${1:-}" = fix ]; then
	swift format --configuration scripts/swift-format.json --in-place "${files[@]}"
fi
swift format lint --strict --configuration scripts/swift-format.json "${files[@]}"
# shellcheck disable=SC2086
swift build ${SWIFT_BUILD_FLAGS:-} --build-tests -Xswiftc -warnings-as-errors -Xcc -Wall -Xcc -Wextra -Xcc -Werror
