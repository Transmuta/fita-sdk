#!/usr/bin/env bash
# The identity of this GitHub job, signed for a single registry (the audience), which exchanges it for a
# permission that lasts a few minutes. This is what removes the need for a stored password. Each one can only
# be used once.
#
#   scripts/publish/identity.sh <audience>     # in a job with the id-token: write permission
set -euo pipefail

: "${ACTIONS_ID_TOKEN_REQUEST_TOKEN:?this job does not have the id-token: write permission}"
identity="$(curl -fsS -G --data-urlencode "audience=$1" \
	-H "Authorization: Bearer $ACTIONS_ID_TOKEN_REQUEST_TOKEN" "$ACTIONS_ID_TOKEN_REQUEST_URL" | jq -er .value)"
# not on stdout, so the caller captures only the identity; GitHub hides the value in the log
echo "::add-mask::$identity" >&2
echo "$identity"
