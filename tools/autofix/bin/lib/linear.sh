#!/bin/bash
# linear.sh — Linear GraphQL client. Source after common.sh.
LINEAR_ENDPOINT="${LINEAR_ENDPOINT:-https://api.linear.app/graphql}"

linear_gql() { # opname query [variables-json]
  local op="$1" q="$2" vars="${3:-"{}"}"
  if [ -n "${AUTOFIX_LINEAR_MOCK_DIR:-}" ]; then
    printf '%s\t%s\n' "$op" "$vars" >> "$AUTOFIX_LINEAR_MOCK_DIR/requests.log"
    # A <op>.seq/ directory answers successive calls with its files in name
    # order and repeats the last, for a read that changes between calls.
    local seq="$AUTOFIX_LINEAR_MOCK_DIR/$op.seq" next
    if [ -d "$seq" ]; then
      next="$(find "$seq" -type f -name '*.json' | sort | head -1)"
      [ -n "$next" ] || { log "empty mock sequence: $op"; return 1; }
      cat "$next"
      [ "$(find "$seq" -type f -name '*.json' | wc -l)" -gt 1 ] && rm -f "$next"
      return 0
    fi
    cat "$AUTOFIX_LINEAR_MOCK_DIR/$op.json" 2>/dev/null || { log "no mock fixture: $op"; return 1; }
    return 0
  fi
  # The secrets file holds one key per file, nothing else, in the directory
  # the devkit and Team OS skills are moving their Atomic API token to. The credentials file and the
  # workspace .env stay as fallbacks for setups that have not moved the key;
  # the credentials file comes before .env because docker compose loads .env
  # into every container's environment, where any code a reviewed branch runs
  # could read the key.
  local secret="${NEWSPACK_SECRETS_DIR:-${HOME:-}/.config/newspack/secrets}/linear_api_key"
  if [ -z "${LINEAR_API_KEY:-}" ] && [ -r "$secret" ]; then
    LINEAR_API_KEY="$(head -n 1 "$secret" | tr -d '[:space:]')" || LINEAR_API_KEY=""
  fi
  local creds="${NEWSPACK_CREDENTIALS_DIR:-${HOME:-}/.config/newspack-test-credentials}/env" src
  for src in "$creds" "$WORKSPACE_ROOT/.env"; do
    [ -n "${LINEAR_API_KEY:-}" ] && break
    # KEY=value lines with no shell quoting semantics: extract only this key.
    # An unreadable file is skipped rather than left to abort a set -e caller.
    [ -r "$src" ] || continue
    LINEAR_API_KEY="$(sed -n 's/^LINEAR_API_KEY=//p' "$src" | tail -1)" || LINEAR_API_KEY=""
  done
  [ -n "${LINEAR_API_KEY:-}" ] || die "LINEAR_API_KEY not set (env, $secret, $creds, or workspace .env; not in mock mode)"
  require curl; require jq
  local attempt=1 max="${AUTOFIX_MAX_ATTEMPTS:-3}" resp code body payload
  payload="$(jq -n --arg q "$q" --argjson v "$vars" '{query:$q, variables:$v}')"
  while :; do
    resp="$(curl -sS -w '\n%{http_code}' -H "Authorization: $LINEAR_API_KEY" \
      -H 'Content-Type: application/json' -d "$payload" "$LINEAR_ENDPOINT" || true)"
    code="${resp##*$'\n'}"; body="${resp%$'\n'*}"
    if [ "$code" = "200" ] && ! printf '%s' "$body" | jq -e '.errors' >/dev/null 2>&1; then
      printf '%s\n' "$body"; return 0
    fi
    if [ "$attempt" -ge "$max" ]; then
      log "linear_gql $op failed after $max attempts (http $code): $(printf '%s' "$body" | head -c 300)"
      return 1
    fi
    sleep $((attempt * 2)); attempt=$((attempt + 1))
  done
}

linear_viewer_id() {
  linear_gql viewer 'query { viewer { id } }' | jq -r '.data.viewer.id'
}
