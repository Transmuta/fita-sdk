#!/usr/bin/env bash
# The test of public-check.sh: in a fake repository, every leak has to be rejected, and what is public has
# to pass. The leaks are put together here, from pieces, on the spot: none is written in this file, which is
# checked too.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.com GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.com
failures=0 count=0

# `n` characters from an alphabet, always the same ones
chars() {
	local n=$1 alphabet=$2 out='' i
	for ((i = 0; i < n; i++)); do out+=${alphabet:$(((i * 7 + 3) % ${#alphabet})):1}; done
	printf '%s' "$out"
}
alnum=ABCDEFGHJKLMNPQRSTUVWXYZabcdefghjkmnpqrstuvwxyz0123456789
hex=0123456789abcdef

fresh() {
	rm -rf "$root/r"
	mkdir -p "$root/r/scripts"
	cp "$here/public-check.sh" "$root/r/scripts/"
	cd "$root/r"
	git init -q -b main
	git add -A
	git commit -qm 'start'
	git update-ref refs/remotes/origin/main HEAD
}

# run <name> <reject|pass> [what the output must not show]
run() {
	local name=$1 want=$2 hidden=${3:-} code=0 out got=pass
	count=$((count + 1))
	out=$(bash scripts/public-check.sh 2>&1) || code=$?
	[ "$code" -eq 0 ] || got=reject
	if [ "$got" != "$want" ] || [ "$code" -gt 1 ]; then
		echo "✕ $name: expected $want, got $got ($code)"
		printf '%s\n' "$out" | sed 's/^/      /'
		failures=$((failures + 1))
	elif [ -n "$hidden" ] && [[ $out == *"$hidden"* ]]; then
		echo "✕ $name: the secret showed up in the output"
		failures=$((failures + 1))
	fi
}

# a file with this text, in the index
file() {
	mkdir -p "$(dirname "$1")"
	printf '%s\n' "$2" >"$1"
	git add -A
}

# leak <name> <secret>: in a text, in a file with a difficult name (spaces and accents), in a binary, and in a
# commit message
leak() {
	local name=$1 value=$2
	fresh && file 'docs/a.md' "before $value after" && run "$name" reject "$value"
	fresh && file 'docs/a space and ação.md' "$value" && run "$name, in a name with a space and an accent" reject "$value"
	fresh && mkdir d && printf 'a\0b\0%s\0c' "$value" >d/data.bin && git add -A && run "$name, in a binary" reject "$value"
	fresh && git commit -q --allow-empty -m "fix" -m "used $value" && run "$name, in the message" reject "$value"
	fresh && file a.txt "$value" && git commit -qm one && git rm -q a.txt && git commit -qm two &&
		run "$name, in a commit that another one undid" reject "$value"
}

fresh && run 'the clean repository' pass

jwt="eyJ$(chars 20 $alnum).eyJ$(chars 30 $alnum).$(chars 43 $alnum)"
leak 'AWS key' "AKIA$(chars 16 ABCDEFGHJKLMNPQRSTUVWXYZ234567)"
leak 'AWS secret' "aws_secret_access""_key = \"$(chars 40 "$alnum/+")\""
leak 'npm' "npm_$(chars 36 $alnum)"
leak 'PyPI' "pypi-AgE$(chars 60 $alnum)"
leak 'NuGet' "oy2$(chars 43 abcdefghijklmnopqrstuvwxyz0123456789)"
leak 'RubyGems' "rubygems_$(chars 48 $hex)"
leak 'GitLab' "glpat-$(chars 20 $alnum)"
leak 'GitHub' "ghp_$(chars 36 $alnum)"
leak 'signed JWT' "$jwt"
leak 'database with a password' "postgres://app:$(chars 12 $alnum)@db.internal/app"
leak 'database without a user' "redis://:$(chars 12 $alnum)@cache.internal"
leak 'private key' "-----BEGIN ""RSA PRIVATE KEY-----"
leak 'Fita key, the usual length' "fita_br_""sec_$(chars 32 abcdefghjkmnpqrstvwxyz23456789)"
leak 'Fita key, another length' "fita_us_""pub_$(chars 18 ghjkmnpqrstvwxyz23456789)"
leak 'Fita key next to a test one' "fita_br_sec_test1234567890 and fita_br_""sec_$(chars 32 ghjkmnpqrstvwxyz23456789)"

# what holds a secret judging by the name alone, and the closed package
for name in .env api/.env.production certs/app.pem android/shop.jks '.npmrc' 'a folder with ação/.env' docs/print.zip libs/x.aar; do
	fresh
	text=nothing
	[ "$name" = .npmrc ] && text="//registry.npmjs.org/:_authToken=$(chars 20 $alnum)"
	file "$name" "$text" && run "the file $name" reject
done
for name in .env.example gradle/wrapper/gradle-wrapper.jar; do fresh && file "$name" nothing && run "the file $name" pass; done

# what points inside, in the file, in its name and in the message
adr="ADR"" 042"
mail="someone@""company.com.br"
for text in "see $adr" "in /home""/ana/x" "$mail" "port localhost:""4401" "ana@""my-example.com" "ana@""example.com.br"; do
	fresh && file 'á é.md' "$text" && run "internal: $text" reject
	fresh && git commit -q --allow-empty -m "change" -m "$text" && run "internal, in the message: $text" reject
done
fresh && file "docs/""adr/x.md" nothing && run 'internal, in the file name' reject

# what is already published is not held against the message again
fresh && git commit -q --allow-empty -m "see $adr" && git update-ref refs/remotes/origin/main HEAD && run 'the message already published' pass
# without origin/main, the whole history counts
fresh && git commit -q --allow-empty -m "see $adr" && git commit -q --allow-empty -m 'another' && git update-ref -d refs/remotes/origin/main &&
	run 'without origin/main, the whole history' reject

# what is public, or says it is a test one (the samples in Portuguese are older ones, still accepted)
for text in 'fita_br_sec_test1234567890' 'fita_br_sec_other1234567' 'fita_us_pub_leaked1234567' 'fita_br_sec_wrong1234567' \
	'fita_br_sec_short123' 'fita_br_sec_abc12345' \
	'postgres://postgres:test@postgres:5432/jobs' 'postgres://app:password@db/app' 'postgres://localhost/app' \
	'bia@example.com and ana@example.com' 'ana@shop.example' 'ana@collector.shop.example' 'ana@exemplo.com' 'npm_config_registry' 'eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxIn0.signature' \
	'commit 9f2c52998224725ab3e0d4c1f7a6b8e9d0c2f4a6' 'fita_br_sec_…'; do
	fresh && file x.md "$text" && run "public: $text" pass
done
fresh && git commit -q --allow-empty -m 'change' -m 'Co-Authored-By: Claude <noreply@anthropic.com>' && run 'the co-author trailer' pass
fresh && git commit -q --allow-empty -m 'bump' -m 'Signed-off-by: dependabot[bot] <support@github.com>' && run "Dependabot's signature" pass

# a search that does not run does not pass as clean
fresh && sed -i.bak "s/^secret='/secret='(/" scripts/public-check.sh && rm scripts/public-check.sh.bak
count=$((count + 1))
if bash scripts/public-check.sh >/dev/null 2>&1; then echo '✕ the broken expression passed as clean' && failures=$((failures + 1)); fi

echo "$((count - failures)) of $count passed."
[ "$failures" -eq 0 ]
