#!/bin/bash
# Sends Fita the dSYMs of the build, so that the stack of a crash and of an error arrives with the function, the
# file and the line. It is an Xcode build phase (Run Script), the last one of the app's target:
#
#   "${BUILD_DIR%/Build/*}/SourcePackages/checkouts/fita-swift/symbols.sh"
#
# The step by step is in the README. It only sends a build that generates a dSYM (DEBUG_INFORMATION_FORMAT =
# dwarf-with-dsym, the default in Release); in Debug, it does nothing.
#
#   FITA_KEY       the project's SECRET key (fita_br_sec_…), from the CI secrets. Without it, the build on a
#                  developer's machine goes on with a warning, and CI's (the CI variable) fails
#   FITA_HOST      another address for Fita
#   FITA_RELEASE   another version (default: the app's, "2.14.1+88", as the SDK sends it)
#
# Outside Xcode, the folder with the .dSYMs goes as an argument: symbols.sh MyApp.xcarchive/dSYMs
#
# It uses the bash, the curl and the zip that come with macOS. The key never goes to the log, to the address or to
# the arguments of a process. Exits with 0 only when Fita has read the files.
# bash -x would write the key to the log
{ set +x; } 2>/dev/null
set -euo pipefail
export LC_ALL=C

max_upload=${FITA_SYMBOLS_MAX:-95000000}
retries=3
polls=450

key=""
# what goes to the log never carries the key, not even when the answer gives it back
clean() {
	local text="$*"
	if [ -n "$key" ]; then text="${text//"$key"/[redacted]}"; fi
	printf '%s\n' "$text"
}
say() { clean "[fita] $*"; }
# Xcode shows "error:" and "warning:" in the build's list of issues
fail() {
	clean "error: [fita] $*" >&2
	exit 1
}

folder="${1:-${DWARF_DSYM_FOLDER_PATH:-}}"
if [ -z "${1:-}" ]; then
	[ -n "$folder" ] || fail "run it in an Xcode build phase, or give the folder: symbols.sh MyApp.xcarchive/dSYMs"
	if [ "${DEBUG_INFORMATION_FORMAT:-}" != dwarf-with-dsym ]; then
		say "this build (${CONFIGURATION:-no configuration}) does not generate a dSYM: nothing to send."
		exit 0
	fi
fi

# ── the key and the address ─────────────────────────────────────────────

key=$(printf '%s' "${FITA_KEY:-}" | tr -d '[:space:]')
if [ -z "$key" ]; then
	if [ -n "${CI:-}" ] || [ -n "${1:-}" ]; then
		fail "no key. Put the project's secret key in FITA_KEY."
	fi
	echo "warning: [fita] without FITA_KEY, the dSYMs of this build were not sent: its stacks arrive as addresses."
	exit 0
fi
if [[ $key =~ ^fita_[a-z]{2}_api_ ]]; then
	fail "the public API key does not send data: use the project's ingest key, the secret one."
elif [[ $key =~ ^fita_([a-z]{2})_pub_ ]]; then
	fail "the key in FITA_KEY is the public one, which goes in the app and cannot send symbols. Use the secret one (fita_${BASH_REMATCH[1]}_sec_…), kept in the CI secrets."
elif [[ ! $key =~ ^fita_([a-z]{2})_sec_[A-Za-z0-9_-]{8,200}$ ]]; then
	fail "the key in FITA_KEY is not in Fita's format (fita_br_sec_…)."
fi
host="https://in-${BASH_REMATCH[1]}.fita.sh"
if [ -n "${FITA_HOST:-}" ]; then
	host="${FITA_HOST%/}"
	secure='^https://[A-Za-z0-9.-]+(:[0-9]+)?(/[A-Za-z0-9._~/-]*)?$'
	local_only='^http://(localhost|127\.0\.0\.1|\[::1\])(:[0-9]+)?(/[A-Za-z0-9._~/-]*)?$'
	if [[ $host =~ $local_only ]]; then
		# without TLS, the key does not go through the environment's proxy
		export no_proxy="*" NO_PROXY="*"
	elif [[ ! $host =~ $secure ]]; then
		fail "FITA_HOST must use HTTPS (HTTP only for the machine itself): the key cannot go unencrypted."
	fi
fi

# the version as the SDK sends it: the version and the build, or only the version when both are the same
version="${MARKETING_VERSION:-}"
build="${CURRENT_PROJECT_VERSION:-}"
if [ -n "$version" ] && [ -n "$build" ] && [ "$build" != "$version" ]; then version="$version+$build"; fi
release="${FITA_RELEASE:-$version}"

# ── sending ─────────────────────────────────────────────────────────────

tmp=$(mktemp -d "${TMPDIR:-/tmp}/fita-symbols.XXXXXX")
trap 'rm -rf "$tmp"' EXIT

# each byte becomes %XX: the "+" in the version and an accent in the name arrive as they are
encode() { printf '%s' "$1" | od -An -v -tx1 | tr -d ' \n' | sed 's/../%&/g'; }

# a text field of the answer's JSON (Fita writes it on a single line)
field() {
	sed -nE 's/.*"'"$1"'": *"(([^"\\]|\\.)*)".*/\1/p' "$tmp/answer" | head -1 | sed -e 's/\\"/"/g' -e 's/\\\\/\\/g'
}

message() {
	local text
	text=$(field message)
	printf '%s' "${text:-Fita answered $status}"
}

# ask <name> <method> <path> [file]: the answer stays in $tmp/answer and the status in $status. Again up to 3 times
# when Fita is unreachable or the network drops
status=""
ask() {
	local name="$1" method="$2" path="$3" attempt=0 wait problem
	local args=(-q -sS -X "$method" --connect-timeout 30 --max-time 900 -o "$tmp/answer" -D "$tmp/headers" -w '%{http_code}')
	if [ -n "${4:-}" ]; then args+=(-H 'Content-Type: application/octet-stream' -H 'Expect:' --data-binary "@$4"); fi
	while :; do
		: >"$tmp/answer"
		: >"$tmp/headers"
		# the key goes in through a configuration file read from the input, not through the arguments, which ps shows
		status=$(printf 'header = "Authorization: Bearer %s"\nuser-agent = "fita-sh-swift-symbols"\n' "$key" |
			curl "${args[@]}" -K - "$host$path" 2>"$tmp/problem") || status=000
		case "$status" in
		2??) return ;;
		3??) fail "$host answered with a redirect, which the upload does not follow. Check FITA_HOST." ;;
		# a 422 is the file Fita could not read, and the rest of the 4xx, the rejection: repeating does not change it
		4??) fail "$name: $(message)" ;;
		000) problem="no answer from $host ($(head -1 "$tmp/problem"))" ;;
		*) problem=$(message) ;;
		esac
		[ "$attempt" -lt "$retries" ] || fail "$name: $problem. Gave up after $((retries + 1)) attempts."
		wait=$(tr -d '\r' <"$tmp/headers" | sed -nE 's/^[Rr][Ee][Tt][Rr][Yy]-[Aa][Ff][Tt][Ee][Rr]: *([0-9]{1,4})$/\1/p' | tail -1)
		wait=${wait:-$((2 << attempt))}
		[ "$wait" -le 300 ] || wait=300
		say "$name: $problem. Trying again in $wait s."
		sleep "$wait"
		attempt=$((attempt + 1))
	done
}

# send <zip> <name>
send() {
	local query state id i=0
	query="name=$(encode "$2")"
	if [ -n "$release" ]; then query="$query&release=$(encode "$release")"; fi
	ask "$2" POST "/v1/symbols?$query" "$1"
	state=$(field state)
	while [ "$state" = processing ]; do
		id=$(field id)
		if [ -z "$id" ] || [ "$i" -ge "$polls" ]; then
			fail "$2: Fita is still reading the files after 15 minutes. Run it again later."
		fi
		i=$((i + 1))
		sleep 2
		ask "$2" GET "/v1/symbols/$(encode "$id")"
		state=$(field state)
	done
	[ "$state" = ready ] || fail "$2: $(message)"
	say "$2: ready${release:+ (version $release)}."
}

[ -d "$folder" ] || fail "the dSYM folder does not exist: $folder"
cd "$folder"
dsyms=()
for dsym in *.dSYM; do
	if [ -d "$dsym" ]; then dsyms+=("./$dsym"); fi
done
if [ "${#dsyms[@]}" = 0 ]; then
	fail "found no .dSYM in $folder. In the build phase, add to Input Files \$(DWARF_DSYM_FOLDER_PATH)/\$(DWARF_DSYM_FILE_NAME)/Contents/Resources/DWARF/\$(PRODUCT_NAME): without it, Xcode runs the script before generating the dSYM."
fi

size() { wc -c <"$1" | tr -d ' '; }

zip -qr -X "$tmp/dSYMs.zip" "${dsyms[@]}"
if [ "$(size "$tmp/dSYMs.zip")" -le "$max_upload" ]; then
	send "$tmp/dSYMs.zip" dSYMs.zip
	exit 0
fi
# together, they are over the cap of one upload: one at a time
rm -f "$tmp/dSYMs.zip"
for dsym in "${dsyms[@]}"; do
	name="${dsym#./}"
	zip -qr -X "$tmp/one.zip" "$dsym"
	if [ "$(size "$tmp/one.zip")" -gt "$max_upload" ]; then
		fail "$name is over 95 MB compressed. Send it with sentry-cli debug-files upload (https://fita.sh/docs/sdk)."
	fi
	send "$tmp/one.zip" "$name.zip"
	rm -f "$tmp/one.zip"
done
