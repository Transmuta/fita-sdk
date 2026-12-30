#!/usr/bin/env bash
# What cannot go into a public repository or a published package. Runs in CI on every PR and on main, and
# before any publish. It looks at what git knows about (no node_modules or dist), whatever the file name and
# in binary files too, and at the messages of the commits that are not published yet (the ones not in
# origin/main).
#
#   - secrets: AWS, Stripe, GitHub, GitLab, Slack, Anthropic, npm, PyPI, NuGet and RubyGems keys, signed
#     JWTs, private keys, database URLs with a password, and Fita keys. The commit that added a secret and
#     the one that removed it both go public: what the new commits added is checked too;
#   - files that hold secrets (.env, keystores, .npmrc with a password) and closed packages (zip, aar…),
#     which nobody reads in a review;
#   - e-mail addresses other than Fita's contact ones or examples;
#   - anything that points inside Fita: paths and modules of the private repository, ADR numbers,
#     development ports, personal folders.
#
# Test keys say what they are: a Fita one starts with test, other, leaked, wrong, short or abc after the
# kind (fita_br_sec_test1234567890), and a database password is test, password, postgres or [redacted]. Any other
# finding is not silenced with an exception: take it out of the file. A secret finding only shows the
# place, because the CI log is public.
set -euo pipefail
cd "$(dirname "$0")/.."
export LC_ALL=C

fail=0
self=':!scripts/public-check.sh'
lock=':!js/pnpm-lock.yaml'

report() {
	echo "✕ $1:"
	sed 's/^/    /' <<<"$2"
	fail=1
}

# git grep finds the file whatever its name. 1 means "nothing found"; above that, the search did not run, and
# that cannot pass as clean.
search() {
	local code=0
	git -c core.quotePath=false grep "$@" || code=$?
	[ "$code" -le 1 ] || { echo "the search failed (git grep, $code)" >&2; exit 2; }
}

secret='AKIA[0-9A-Z]{16}|ASIA[0-9A-Z]{16}'
secret+='|[Aa][Ww][Ss][A-Za-z_]{0,20}([Ss][Ee][Cc][Rr][Ee][Tt]|[Kk][Ee][Yy])[A-Za-z_]{0,20}["'"'"']?[[:space:]]*[:=][[:space:]]*["'"'"']?[A-Za-z0-9/+]{40}'
secret+='|[rs]k_(live|test)_[0-9A-Za-z]{10,}|whsec_[0-9A-Za-z]{10,}'
secret+='|gh[pousr]_[0-9A-Za-z]{30,}|github_pat_[0-9A-Za-z_]{20,}|glpat-[0-9A-Za-z_-]{20,}'
secret+='|xox[abeprs]-[0-9A-Za-z-]{10,}|sk-ant-[0-9A-Za-z-]{10,}'
secret+='|npm_[0-9A-Za-z]{36}|pypi-AgE[0-9A-Za-z_-]{20,}|oy2[0-9a-z]{43}|rubygems_[0-9a-f]{48}'
secret+='|eyJ[0-9A-Za-z_-]{10,}\.eyJ[0-9A-Za-z_-]{10,}\.[0-9A-Za-z_-]{40,}'
secret+='|-----BEGIN [A-Z ]*PRIVATE KEY'
secret+='|(postgres|postgresql|mysql|mariadb|mongodb|mongodb\+srv|redis|rediss|amqp|amqps|clickhouse|sqlserver)://[^/[:space:]:@"]*:[^@[:space:]/"]+@'
secret+='|fita_[a-z]{2}_(sec|pub|api)_[0-9A-Za-z_-]{8,}'
# what has the shape of a secret and says it is a test one (the Portuguese words are from older samples)
sample='fita_[a-z]{2}_(sec|pub|api)_(test|other|leaked|wrong|short|abc|a-b_c)[0-9A-Za-z_-]*$|://[^/:@]*:(test|password|postgres|\[redacted\])@$'

internal='produto/|docs/adr|api/(lib|test|priv)/|web/src/|\bFita(Web)?\.[A-Z][A-Za-z]+\.|\bADR [0-9]{3}\b|\.worktree'
machine='localhost:44[0-9]{2}|127\.0\.0\.1:44[0-9]{2}|/home/[a-z]|/Users/[A-Za-z]|transmuta\.dev'
email='[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[a-z]{2,}'
# support@github.com is Dependabot's signature on its own commits; exemplo.com is in the flag cases, which Fita generates
public_email='^noreply@anthropic\.com$|^support@github\.com$|@example\.(com|test)$|@([A-Za-z0-9-]+\.)+example$|@exemplo\.com$'

# ----- the files -----

found=$(search -naoE -e "$secret" | { grep -vE "$sample" || true; } | cut -d: -f1,2 | sort -u)
[ -z "$found" ] || report "secret" "$found"

files=$(git -c core.quotePath=false ls-files)
found=$(grep -E '(^|/)\.env(\.[^/]*)?$|(^|/)(id_(rsa|dsa|ecdsa|ed25519)|\.netrc|\.pypirc)$|\.(pem|p12|pfx|jks|keystore|key|p8|mobileprovision)$' <<<"$files" |
	{ grep -vE '(^|/)\.env\.example$' || true; } || true)
[ -z "$found" ] || report "file that holds a secret" "$found"
found=$(search -nE -e '_(authToken|password|auth)[[:space:]]*=[[:space:]]*[^$[:space:]]' -- ':(glob)**/.npmrc' | cut -d: -f1,2)
[ -z "$found" ] || report "registry password in .npmrc" "$found"
found=$(grep -iE '\.(zip|jar|aar|apk|aab|ipa|tar|tgz|gz|bz2|xz|7z|whl|gem|nupkg|so|dylib|dll)$' <<<"$files" |
	{ grep -vE '(^|/)gradle/wrapper/gradle-wrapper\.jar$' || true; } || true)
[ -z "$found" ] || report "closed package, which nobody reads in a review" "$found"

found=$({ search -nIE -e "$internal" -- "$lock" "$self"; grep -E "$internal" <<<"$files" || true; })
[ -z "$found" ] || report "path or module of the private repository" "$found"
found=$(search -nIE -e "$machine" -- "$lock" "$self")
[ -z "$found" ] || report "development address or personal folder" "$found"
found=$(search -hoIE -e "$email" -- "$lock" "$self" | sort -u | { grep -vE "$public_email" || true; })
[ -z "$found" ] || report "e-mail other than the contact and example ones" "$found"

# ----- the commits not published yet -----

range=(HEAD)
if git rev-parse -q --verify origin/main >/dev/null; then range=(HEAD ^origin/main); fi

for commit in $(git rev-list "${range[@]}"); do
	short=${commit:0:9}
	message=$(git log -1 --format=%B "$commit")
	# no `grep -q`: it closes the pipe at the first match, and pipefail would read that as "nothing found"
	found=$(grep -oE -e "$secret" <<<"$message" | { grep -vE "$sample" || true; } || true)
	[ -z "$found" ] || report "secret in a commit message" "$short"
	found=$({
		grep -E "$internal|$machine" <<<"$message" || true
		grep -oE "$email" <<<"$message" | grep -vE "$public_email" || true
	})
	[ -z "$found" ] || report "something not public in the message of commit $short" "$found"
	# what it added, even if another one removed it later
	found=$(git show --format= --unified=0 --text --no-ext-diff --no-textconv "$commit" -- . "$self" |
		{ grep -aE '^\+' || true; } | { grep -aoE -e "$secret" || true; } | { grep -vE "$sample" || true; })
	[ -z "$found" ] ||
		report "secret in a commit not published yet (taking it out of the file is not enough: redo the commit)" "$short"
done

if [ "$fail" = 0 ]; then echo "nothing internal and no secret in what git knows about."; fi
exit "$fail"
