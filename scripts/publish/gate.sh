#!/usr/bin/env bash
# The gate of every publish: the first job of each publish-*.yml, when a tag arrives. It rejects the tag if
# any of these is missing:
#   - the repository is public (the registry shows where the package came from, and the protections only
#     exist there);
#   - the "publish" environment exists and requires a person's approval. Without this, GitHub would create
#     the environment by itself, open, and the publish would go out with nobody looking;
#   - the tag's commit is on main, which only changes with a review;
#   - the tag's version is the one written in the code;
#   - the version has its entry in the language's CHANGELOG.md, with a "Breaking" section when it may break
#     (scripts/publish/changelog.py, docs/versioning.md).
#
#   scripts/publish/gate.sh <language> <version>     # with GH_TOKEN and GITHUB_REPOSITORY
set -euo pipefail

language="$1" version="$2"
root="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$root"

reject() {
	echo "::error::not publishing: $1"
	exit 1
}

[ "$(gh api "repos/$GITHUB_REPOSITORY" --jq .visibility)" = public ] ||
	reject "the repository is still private. Publishing only opens on the day it becomes public (docs/publishing.md)"

reviewers="$(gh api "repos/$GITHUB_REPOSITORY/environments/publish" \
	--jq '[.protection_rules[]? | select(.type == "required_reviewers") | .reviewers[]] | length' 2>/dev/null || true)"
[[ "$reviewers" =~ ^[1-9][0-9]*$ ]] ||
	reject "the \"publish\" environment does not exist or does not require a person's approval (docs/publishing.md)"

git merge-base --is-ancestor HEAD origin/main || reject "the tag's commit is not on main"

scripts/publish/versions.py "$language" "$version" >/dev/null || reject "the tag's version ($version) is not the one in the code"

why="$(scripts/publish/changelog.py "$language" "$version" 2>&1 >/dev/null)" || reject "the CHANGELOG does not hold $version as it should: $why"

echo "gate open: $language $version, with a person's approval still ahead"
