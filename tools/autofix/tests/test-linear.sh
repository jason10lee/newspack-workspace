#!/bin/bash
set -uo pipefail
cd "$(dirname "$0")" || exit 1; . ./helpers.sh
MOCK="$(mktemp -d)"; cp fixtures/viewer.json "$MOCK/"
export AUTOFIX_LINEAR_MOCK_DIR="$MOCK"
# Never let the operator's real secrets file satisfy a test.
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


# Live path with a stubbed curl that records the headers it was given.
STUB="$(mktemp -d)"
cat > "$STUB/curl" <<'CURL'
#!/bin/bash
for a in "$@"; do case "$prev" in -H) echo "$a" >> "${CURL_HDRS:?}";; esac; prev="$a"; done
printf '{"data":{"ok":true}}\n200'
CURL
chmod +x "$STUB/curl"
export CURL_HDRS="$STUB/hdrs"
# A workspace .env and a credentials file that both carry a key. Neither is a
# home for it any more, so a test that reaches curl with one of these values
# has read a file it must not.
FAKE_WS="$(mktemp -d)"
printf 'SOME_DOCKER_VAR=has spaces unquoted\nLINEAR_API_KEY=lin_api_from_dotenv\n' > "$FAKE_WS/.env"
CREDS="$(mktemp -d)"
printf 'OTHER_KEY=x\nLINEAR_API_KEY=lin_api_fake_credsfile\n' > "$CREDS/env"
EMPTY_SEC="$(mktemp -d)"

# secrets file: one key per file; first line, trimmed
SEC="$(mktemp -d)"; printf '  lin_api_fake_secretfile \nsecond line\n' > "$SEC/linear_api_key"
: > "$CURL_HDRS"
out="$(unset LINEAR_API_KEY AUTOFIX_LINEAR_MOCK_DIR; export AUTOFIX_WORKSPACE_ROOT="$FAKE_WS" NEWSPACK_CREDENTIALS_DIR="$CREDS" NEWSPACK_SECRETS_DIR="$SEC"; export PATH="$STUB:$PATH"; export CURL_HDRS
  bash -c '. ../bin/lib/common.sh; . ../bin/lib/linear.sh; linear_gql ping "query{}" 2>&1')" && rc=0 || rc=$?
assert_eq 0 "$rc" "secrets file: live call succeeds"
assert_eq "Authorization: lin_api_fake_secretfile" "$(head -1 "$CURL_HDRS")" "secrets file: first line, trimmed"
# a real environment variable wins over the secrets file
: > "$CURL_HDRS"
out="$(unset AUTOFIX_LINEAR_MOCK_DIR; export LINEAR_API_KEY=lin_api_fake_envvar AUTOFIX_WORKSPACE_ROOT="$FAKE_WS" NEWSPACK_SECRETS_DIR="$SEC"; export PATH="$STUB:$PATH"; export CURL_HDRS
  bash -c '. ../bin/lib/common.sh; . ../bin/lib/linear.sh; linear_gql ping "query{}" 2>&1')" && rc=0 || rc=$?
assert_eq 0 "$rc" "env var: live call succeeds"
assert_contains "$(cat "$CURL_HDRS")" "Authorization: lin_api_fake_envvar" "env var wins over secrets file"
# without the env var or a secrets file, a key in the workspace .env or in a
# credentials file is not read: the call dies before curl runs
for mode in absent empty unreadable; do
  case "$mode" in
    absent) S="$EMPTY_SEC" ;;
    empty) S="$(mktemp -d)"; : > "$S/linear_api_key" ;;
    unreadable) S="$(mktemp -d)"; printf 'lin_api_fake_unreadable\n' > "$S/linear_api_key"; chmod 000 "$S/linear_api_key" ;;
  esac
  : > "$CURL_HDRS"
  out="$(unset LINEAR_API_KEY AUTOFIX_LINEAR_MOCK_DIR; export AUTOFIX_WORKSPACE_ROOT="$FAKE_WS" NEWSPACK_CREDENTIALS_DIR="$CREDS" NEWSPACK_SECRETS_DIR="$S"; export PATH="$STUB:$PATH"; export CURL_HDRS
    bash -c 'set -euo pipefail; . ../bin/lib/common.sh; . ../bin/lib/linear.sh; linear_gql ping "query{}" 2>&1')" && rc=0 || rc=$?
  assert_eq 1 "$rc" "secrets file $mode: dies instead of reading .env or a credentials file"
  assert_contains "$out" "LINEAR_API_KEY not set" "secrets file $mode: names the missing key"
  assert_eq "" "$(cat "$CURL_HDRS")" "secrets file $mode: curl never called"
  [ "$mode" = unreadable ] && chmod 600 "$S/linear_api_key"
done
# the error names the places that are read, and not the ones that are not
out="$(unset LINEAR_API_KEY AUTOFIX_LINEAR_MOCK_DIR; export AUTOFIX_WORKSPACE_ROOT="$FAKE_WS" NEWSPACK_SECRETS_DIR="$EMPTY_SEC"; export PATH="$STUB:$PATH"; export CURL_HDRS
  bash -c '. ../bin/lib/common.sh; . ../bin/lib/linear.sh; linear_gql ping "query{}" 2>&1')" || true
assert_contains "$out" "$EMPTY_SEC/linear_api_key" "error names the secrets file"
hit=0; case "$out" in *.env*|*credentials*) hit=1 ;; esac
assert_eq 0 "$hit" "error mentions neither .env nor a credentials file"
finish
