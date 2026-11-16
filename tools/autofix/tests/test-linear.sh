#!/bin/bash
set -uo pipefail
cd "$(dirname "$0")" || exit 1; . ./helpers.sh
MOCK="$(mktemp -d)"; cp fixtures/viewer.json "$MOCK/"
export AUTOFIX_LINEAR_MOCK_DIR="$MOCK"
# Never let the operator's real credentials or secrets file satisfy a test.
NEWSPACK_CREDENTIALS_DIR="$(mktemp -d)"; export NEWSPACK_CREDENTIALS_DIR
NEWSPACK_SECRETS_DIR="$(mktemp -d)"; export NEWSPACK_SECRETS_DIR
. ../bin/lib/common.sh
. ../bin/lib/linear.sh

out="$(linear_gql viewer 'query{viewer{id}}')"
assert_contains "$out" 56b3262a "mock mode returns fixture"
assert_contains "$(cat "$MOCK/requests.log")" viewer "request logged"
assert_eq 56b3262a-bf16-4c9f-8c0f-8580fc5f6fea "$(linear_viewer_id)" "viewer id helper"

# missing fixture → non-zero, so callers see failures
linear_gql nope 'query{}' >/dev/null 2>&1 && rc=0 || rc=$?
assert_eq 1 "$rc" "missing mock fixture fails"


# .env fallback: key read from workspace .env when env var unset (live path, stubbed curl)
FAKE_WS="$(mktemp -d)"
printf 'SOME_DOCKER_VAR=has spaces unquoted\nLINEAR_API_KEY=lin_api_from_dotenv\n' > "$FAKE_WS/.env"
STUB="$(mktemp -d)"
cat > "$STUB/curl" <<'CURL'
#!/bin/bash
for a in "$@"; do case "$prev" in -H) echo "$a" >> "${CURL_HDRS:?}";; esac; prev="$a"; done
printf '{"data":{"ok":true}}\n200'
CURL
chmod +x "$STUB/curl"
export CURL_HDRS="$STUB/hdrs"; : > "$CURL_HDRS"
out="$(unset LINEAR_API_KEY AUTOFIX_LINEAR_MOCK_DIR; export AUTOFIX_WORKSPACE_ROOT="$FAKE_WS"; export PATH="$STUB:$PATH"; export CURL_HDRS
  bash -c '. ../bin/lib/common.sh; . ../bin/lib/linear.sh; linear_gql ping "query{}" 2>&1')" && rc=0 || rc=$?
assert_eq 0 "$rc" ".env fallback: live call succeeds"
assert_contains "$(cat "$CURL_HDRS")" "Authorization: lin_api_from_dotenv" ".env fallback: key from workspace .env used"
# credentials file: used when the env var is unset, and wins over workspace .env
CREDS="$(mktemp -d)"
printf 'OTHER_KEY=x\nLINEAR_API_KEY=lin_api_fake_credsfile\n' > "$CREDS/env"
: > "$CURL_HDRS"
out="$(unset LINEAR_API_KEY AUTOFIX_LINEAR_MOCK_DIR; export AUTOFIX_WORKSPACE_ROOT="$FAKE_WS" NEWSPACK_CREDENTIALS_DIR="$CREDS"; export PATH="$STUB:$PATH"; export CURL_HDRS
  bash -c '. ../bin/lib/common.sh; . ../bin/lib/linear.sh; linear_gql ping "query{}" 2>&1')" && rc=0 || rc=$?
assert_eq 0 "$rc" "credentials file: live call succeeds"
assert_contains "$(cat "$CURL_HDRS")" "Authorization: lin_api_fake_credsfile" "credentials file: key from it wins over workspace .env"
# a real environment variable still wins over the credentials file
: > "$CURL_HDRS"
out="$(unset AUTOFIX_LINEAR_MOCK_DIR; export LINEAR_API_KEY=lin_api_fake_envvar AUTOFIX_WORKSPACE_ROOT="$FAKE_WS" NEWSPACK_CREDENTIALS_DIR="$CREDS"; export PATH="$STUB:$PATH"; export CURL_HDRS
  bash -c '. ../bin/lib/common.sh; . ../bin/lib/linear.sh; linear_gql ping "query{}" 2>&1')" && rc=0 || rc=$?
assert_eq 0 "$rc" "env var: live call succeeds"
assert_contains "$(cat "$CURL_HDRS")" "Authorization: lin_api_fake_envvar" "env var wins over credentials file"
# a credentials file without the key, or one that cannot be read, falls through to .env
for mode in nokey unreadable; do
  C2="$(mktemp -d)"; printf 'OTHER_KEY=x\n' > "$C2/env"
  [ "$mode" = unreadable ] && { printf 'LINEAR_API_KEY=lin_api_fake_unreadable\n' > "$C2/env"; chmod 000 "$C2/env"; }
  : > "$CURL_HDRS"
  out="$(unset LINEAR_API_KEY AUTOFIX_LINEAR_MOCK_DIR; export AUTOFIX_WORKSPACE_ROOT="$FAKE_WS" NEWSPACK_CREDENTIALS_DIR="$C2"; export PATH="$STUB:$PATH"; export CURL_HDRS
    bash -c 'set -euo pipefail; . ../bin/lib/common.sh; . ../bin/lib/linear.sh; linear_gql ping "query{}" 2>&1')" && rc=0 || rc=$?
  assert_eq 0 "$rc" "credentials file ($mode): live call succeeds"
  assert_contains "$(cat "$CURL_HDRS")" "Authorization: lin_api_from_dotenv" "credentials file ($mode): falls through to .env"
  chmod 600 "$C2/env"
done
# secrets file: one key per file; wins over the credentials file and .env
SEC="$(mktemp -d)"; printf '  lin_api_fake_secretfile \nsecond line\n' > "$SEC/linear_api_key"
: > "$CURL_HDRS"
out="$(unset LINEAR_API_KEY AUTOFIX_LINEAR_MOCK_DIR; export AUTOFIX_WORKSPACE_ROOT="$FAKE_WS" NEWSPACK_CREDENTIALS_DIR="$CREDS" NEWSPACK_SECRETS_DIR="$SEC"; export PATH="$STUB:$PATH"; export CURL_HDRS
  bash -c '. ../bin/lib/common.sh; . ../bin/lib/linear.sh; linear_gql ping "query{}" 2>&1')" && rc=0 || rc=$?
assert_eq 0 "$rc" "secrets file: live call succeeds"
assert_eq "Authorization: lin_api_fake_secretfile" "$(head -1 "$CURL_HDRS")" "secrets file: first line, trimmed, wins over credentials file"
: > "$CURL_HDRS"
out="$(unset AUTOFIX_LINEAR_MOCK_DIR; export LINEAR_API_KEY=lin_api_fake_envvar AUTOFIX_WORKSPACE_ROOT="$FAKE_WS" NEWSPACK_SECRETS_DIR="$SEC"; export PATH="$STUB:$PATH"; export CURL_HDRS
  bash -c '. ../bin/lib/common.sh; . ../bin/lib/linear.sh; linear_gql ping "query{}" 2>&1')" && rc=0 || rc=$?
assert_contains "$(cat "$CURL_HDRS")" "Authorization: lin_api_fake_envvar" "env var wins over secrets file"
# an empty secrets file falls through to the credentials file
: > "$SEC/linear_api_key"; : > "$CURL_HDRS"
out="$(unset LINEAR_API_KEY AUTOFIX_LINEAR_MOCK_DIR; export AUTOFIX_WORKSPACE_ROOT="$FAKE_WS" NEWSPACK_CREDENTIALS_DIR="$CREDS" NEWSPACK_SECRETS_DIR="$SEC"; export PATH="$STUB:$PATH"; export CURL_HDRS
  bash -c 'set -euo pipefail; . ../bin/lib/common.sh; . ../bin/lib/linear.sh; linear_gql ping "query{}" 2>&1')" && rc=0 || rc=$?
assert_eq 0 "$rc" "empty secrets file: live call succeeds"
assert_contains "$(cat "$CURL_HDRS")" "Authorization: lin_api_fake_credsfile" "empty secrets file: falls through to credentials file"
( unset LINEAR_API_KEY AUTOFIX_LINEAR_MOCK_DIR
  AUTOFIX_WORKSPACE_ROOT="$(mktemp -d)"; export AUTOFIX_WORKSPACE_ROOT; export PATH="$STUB:$PATH"
  bash -c '. ../bin/lib/common.sh; . ../bin/lib/linear.sh; linear_gql ping "query{}"' ) >/dev/null 2>&1 && rc2=0 || rc2=$?
assert_eq 1 "$rc2" "no env var, credentials file or .env still dies"
finish
