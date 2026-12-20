#!/usr/bin/env bash
# The repositories that PHP, Go and Swift download straight from git, read-only: each one is a folder from
# here, with one commit per version and its tag. `build` writes the folder as the mirror would receive it
# (that is the rehearsal); `push` makes the commit and the tag.
#
#   scripts/publish/mirror.sh build <mirror> <target>
#   scripts/publish/mirror.sh push <mirror> <version>     # with MIRROR_KEY in the environment
set -euo pipefail

command="$1" mirror="$2" target="$3"
root="$(cd "$(dirname "$0")/../.." && pwd)"

# the folder here, what is left out of it, and the tags the version gets
excluded=()
case "$mirror" in
fita-php) folder=php/fita tags=(v) ;;
fita-php-tracing) folder=php/fita-tracing tags=(v) ;;
# each Go submodule has its own tag; the main one goes first
fita-go) folder=go excluded=(e2e scripts) tags=(v tracing/v fitazap/v fitazerolog/v fitagin/v fitaecho/v) ;;
fita-swift) folder=swift excluded=(e2e scripts fita-swift-log) tags=('') ;;
fita-swift-log) folder=swift/fita-swift-log tags=('') ;;
*)
	echo "unknown mirror: $mirror" >&2
	exit 1
	;;
esac

# what is in the commit, not what was left over in the folder
build() {
	mkdir -p "$1"
	git -C "$root" archive --format=tar "HEAD:$folder" | tar -x -C "$1"
	for f in "${excluded[@]}"; do rm -rf "${1:?}/$f"; done
}

case "$command" in
build)
	if [ -e "$target" ] && [ -n "$(ls -A "$target")" ]; then
		echo "$target already has files" >&2
		exit 1
	fi
	build "$target"
	;;
push)
	version="$target"
	work="$(mktemp -d)"
	trap 'rm -rf "$work"' EXIT
	# the key only writes to this mirror, and GitHub is recognized by the key published at api.github.com/meta
	(umask 077 && printf '%s\n' "$MIRROR_KEY" >"$work/key")
	echo "github.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl" >"$work/known_hosts"
	export GIT_SSH_COMMAND="ssh -l git -i $work/key -o IdentitiesOnly=yes -o UserKnownHostsFile=$work/known_hosts -o StrictHostKeyChecking=yes"
	# the test pushes to a repository on the machine itself
	origin="${MIRROR_ORIGIN:-ssh://github.com/Transmuta/$mirror.git}"
	git clone -q "$origin" "$work/repo"
	cd "$work/repo"
	git checkout -q -B main
	# a published version never changes
	for t in "${tags[@]}"; do
		if [ -n "$(git tag -l "$t$version")" ]; then
			echo "the tag $t$version already exists in $mirror: a published version does not change" >&2
			exit 1
		fi
	done
	git rm -rfq --ignore-unmatch . >/dev/null
	build "$work/repo"
	git add -A
	# the author is GitHub's bot, not someone's account
	git -c user.name='github-actions[bot]' -c user.email='41898282+github-actions[bot]@users.noreply.github.com' commit -q --allow-empty \
		-m "Version $version" -m "Generated from https://github.com/Transmuta/fita-sdk, commit $(git -C "$root" rev-parse HEAD)."
	refs=()
	for t in "${tags[@]}"; do
		git tag "$t$version"
		refs+=("refs/tags/$t$version")
	done
	# all or nothing: main and the tags together
	git push -q --atomic origin main "${refs[@]}"
	echo "$mirror: $version"
	;;
*)
	echo "unknown command: $command" >&2
	exit 1
	;;
esac
