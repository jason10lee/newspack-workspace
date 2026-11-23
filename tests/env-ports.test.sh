#!/bin/bash
# Unit tests for bin/env-ports.sh pure helpers (slot allocation, ports-mode
# compose rewrite, site URL). The Apache and hosts side effects need a running
# env and are exercised by `n env up <name> --ports` by hand.
set -u
BIN="$(cd "$(dirname "$0")/../bin" && pwd)"
FIX="$(mktemp -d)"; trap 'rm -rf "$FIX"' EXIT
pass=0; fail=0
ok(){ if [ "$2" = "$3" ]; then echo "  PASS  $1"; pass=$((pass+1)); else echo "  FAIL  $1 (got [$2] want [$3])"; fail=$((fail+1)); fi; }

source "$BIN/env-ports.sh"

# --- env_used_slots / env_next_slot ----------------------------------------
cat > "$FIX/docker-compose.env-a.yml" <<'EOF'
    ports:
      - "127.0.0.2:80:80"
      - "127.0.0.2:443:443"
EOF
cat > "$FIX/docker-compose.env-b.yml" <<'EOF'
    ports:
      - "127.0.0.1:10003:10003"
    environment:
      - NEWSPACK_ENV_HTTPS_PORT=10003
EOF
# Running containers: the main stack on 127.0.0.1:80 (never a slot), a stale
# IP-mode env on .5 and a stale ports-mode env on 10004.
docker_ports='127.0.0.1:80->80/tcp, 127.0.0.1:443->443/tcp
127.0.0.5:443->443/tcp
127.0.0.1:10004->10004/tcp'

used=$(env_used_slots "$FIX" "$docker_ports" | sort -n | tr '\n' ',')
ok "used slots from IPs, ports and running containers" "$used" "2,3,4,5,"
ok "next slot skips both modes" "$(env_next_slot "2 3 4 5")" "6"
ok "next slot fills a gap" "$(env_next_slot "2 4")" "3"
ok "next slot on empty workspace" "$(env_next_slot "")" "2"
mkdir -p "$FIX/empty"
ok "main stack's 127.0.0.1 ports are not slots" "$(env_used_slots "$FIX/empty" "127.0.0.1:80->80/tcp, 127.0.0.1:443->443/tcp")" ""
ok "slot space exhausted fails" "$(env_next_slot "$(seq 2 254 | tr '\n' ' ')" 2>/dev/null; echo "rc=$?")" "rc=1"
ok "next slot skips the browser-blocked slot 80 (port 10080)" "$(env_next_slot "$(seq 2 79 | tr '\n' ' ')")" "81"
ok "slot space exhausted without slot 80 still fails" "$(env_next_slot "$(seq 2 254 | grep -vx 80 | tr '\n' ' ')" 2>/dev/null; echo "rc=$?")" "rc=1"
ok "slot 80 is browser-blocked" "$(env_slot_browser_blocked 80 && echo yes || echo no)" "yes"

# --- env_https_port_for / env_site_url -------------------------------------
ok "port read from ports-mode compose" "$(env_https_port_for "$FIX/docker-compose.env-b.yml")" "10003"
ok "no port for IP-mode compose" "$(env_https_port_for "$FIX/docker-compose.env-a.yml")" ""
ok "site url with port" "$(env_site_url x.test 10003)" "https://x.test:10003"
ok "site url without port" "$(env_site_url x.test "")" "https://x.test"

# --- env_compose_to_ports ---------------------------------------------------
cat > "$FIX/docker-compose.env-conv.yml" <<'EOF'
    ports:
      - "127.0.0.58:80:80"
      - "127.0.0.58:443:443"
    env_file:
      - default.env
    environment:
      - HOST_PORT=80
      - WP_DOMAIN=conv.test
EOF
env_compose_to_ports "$FIX/docker-compose.env-conv.yml" 10058
ok "publishes https port on 127.0.0.1 only" "$(grep -c '"127.0.0.1:10058:10058"' "$FIX/docker-compose.env-conv.yml")" "1"
ok "old per-IP lines gone" "$(grep -c '127.0.0.58' "$FIX/docker-compose.env-conv.yml")" "0"
ok "port recorded in environment" "$(env_https_port_for "$FIX/docker-compose.env-conv.yml")" "10058"
ok "rest of the file kept" "$(grep -c 'WP_DOMAIN=conv.test' "$FIX/docker-compose.env-conv.yml")" "1"
before=$(cat "$FIX/docker-compose.env-conv.yml")
env_compose_to_ports "$FIX/docker-compose.env-conv.yml" 10058
ok "conversion is idempotent" "$(cat "$FIX/docker-compose.env-conv.yml")" "$before"
ok "slot of a converted env stays used" "$(env_used_slots "$FIX" "" | grep -cx 58)" "1"

# A hand-edited ports block is refused whole, never half-converted.
cat > "$FIX/docker-compose.env-hand.yml" <<'EOF'
    ports:
      - 127.0.0.60:443:443
    environment:
      - HOST_PORT=80
EOF
before=$(cat "$FIX/docker-compose.env-hand.yml")
env_compose_to_ports "$FIX/docker-compose.env-hand.yml" 10060; rc=$?
ok "unexpected ports block is refused" "$rc" "1"
ok "refused file is unchanged" "$(cat "$FIX/docker-compose.env-hand.yml")" "$before"

# --- env_url_regex (WP-CLI search-replace --regex, PCRE) --------------------
re=$(env_url_regex "https://x.test")
sub(){ printf '%s' "$1" | perl -pe "s#$re#NEW#g"; }
ok "replaces the URL before a path" "$(sub 'a https://x.test/p b')" "a NEW/p b"
ok "replaces the URL at the end" "$(sub 'https://x.test')" "NEW"
ok "replaces the URL before a quote" "$(sub '"https://x.test"')" '"NEW"'
ok "leaves a URL that already has a port" "$(sub 'https://x.test:10058/')" "https://x.test:10058/"
ok "leaves a longer host" "$(sub 'https://x.test.example/')" "https://x.test.example/"
ok "leaves a longer label" "$(sub 'https://x.testing/')" "https://x.testing/"
ok "replaces the URL before a sentence-ending period" "$(sub 'address is: https://x.test.')" "address is: NEW."
ok "replaces the URL before a period and space" "$(sub 'see https://x.test. Next')" "see NEW. Next"
ok "dot in the old URL is literal" "$(sub 'https://xxtest/')" "https://xxtest/"
re2=$(env_url_regex "https://x.test:10058")
ok "old URL with a port stops at the port's end" "$(printf '%s' 'https://x.test:100581 https://x.test:10058/' | perl -pe "s#$re2#NEW#g")" "https://x.test:100581 NEW/"

echo ""
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
