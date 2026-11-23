#!/bin/bash
# Helpers for isolated-env addressing: per-IP mode (127.0.0.N:443) and ports
# mode (127.0.0.1:10000+N).
#
# Ports mode exists for Docker runtimes that cannot publish on a loopback alias.
# macOS lets an unprivileged process bind a port below 1024 only on the wildcard
# address, so Colima/Lima forwards every 127.0.0.N:443 through one *:443
# listener to whichever container holds 127.0.0.1:443 (the main site). Docker
# Desktop binds through a root helper and is not affected. Ports above 1024 bind
# on a specific address without privileges.
#
# Both modes share one slot space N (2-254), so an env keeps its number when it
# converts (127.0.0.58 becomes port 10058) and the two modes never collide.

ENV_PORT_BASE=10000

# Print one used slot per line, from the env compose files in <dir> and from
# <docker_ports>, the `docker ps --format '{{.Ports}}'` text (which covers
# stale or recreated envs whose compose file is gone). 127.0.0.1 is the main
# stack's address, never a slot.
env_used_slots() {
    local dir="$1" docker_ports="$2" f
    {
        for f in "$dir"/docker-compose.env-*.yml; do
            [[ -f "$f" ]] || continue
            grep -o '127\.0\.0\.[0-9]*' "$f" | head -1 | sed 's/^127\.0\.0\.//'
            grep -o 'NEWSPACK_ENV_HTTPS_PORT=[0-9]*' "$f" | head -1 | sed 's/.*=//'
        done
        printf '%s\n' "$docker_ports" | grep -o '127\.0\.0\.[0-9]*:[0-9]*->' | while IFS= read -r m; do
            m="${m%->}"
            if [[ "${m%%:*}" == 127.0.0.1 ]]; then
                [[ "${m#*:}" -gt "$ENV_PORT_BASE" ]] && echo "${m#*:}"
            else
                echo "${m%%:*}" | sed 's/^127\.0\.0\.//'
            fi
        done
    } | awk -v base="$ENV_PORT_BASE" '
        /^[0-9]+$/ {
            n = $1 + 0
            if (n > base) n -= base
            if (n >= 2 && n <= 254) print n
        }' | sort -nu
}

# Slots never handed out, because their ports-mode port is one Chromium (and so
# Chrome and Playwright) refuses to open: slot 80 is port 10080, on Chromium's
# restricted-ports list (Playwright fails with net::ERR_UNSAFE_PORT). Add any
# other slot whose port turns out to be restricted. Per-IP mode shares the slot
# space, so it skips these slots too; one slot costs one of 253.
ENV_BROWSER_BLOCKED_SLOTS=" 80 "

env_slot_browser_blocked() {
    [[ "$ENV_BROWSER_BLOCKED_SLOTS" == *" $1 "* ]]
}

# Smallest free slot given the used slots (any whitespace-separated list),
# skipping the browser-blocked ones.
env_next_slot() {
    local used n=2
    # Unquoted on purpose: collapses newlines and runs of spaces to one space.
    # shellcheck disable=SC2086
    used=" $(echo $1) "
    while [[ "$used" == *" $n "* ]] || env_slot_browser_blocked "$n"; do
        n=$((n + 1))
    done
    if [[ "$n" -gt 254 ]]; then
        echo "Error: no free env slots (2-254 exhausted)" >&2
        return 1
    fi
    echo "$n"
}

# The HTTPS port a ports-mode env publishes, or nothing for a per-IP env.
env_https_port_for() {
    grep -o 'NEWSPACK_ENV_HTTPS_PORT=[0-9]*' "$1" 2>/dev/null | head -1 | sed 's/.*=//'
}

env_site_url() {
    if [[ -n "$2" ]]; then
        echo "https://$1:$2"
    else
        echo "https://$1"
    fi
}

# Rewrite a per-IP compose file to ports mode on <port>: the two published
# lines become one HTTPS line on 127.0.0.1, and the port is recorded in the
# environment so later commands can read it. HTTP is not published: the site
# URL is HTTPS, and envs still reach each other on port 80 over newspack_envs.
# A file already in ports mode is left alone. A file whose ports block is not
# the generated shape (hand-edited) is left unchanged and returns 1: rewriting
# part of it would record a port the container does not publish.
env_compose_to_ports() {
    local file="$1" port="$2"
    grep -q 'NEWSPACK_ENV_HTTPS_PORT=' "$file" && return 0
    awk -v port="$port" '
        /^      - "127\.0\.0\.[0-9]+:80:80"$/ { n80++; next }
        /^      - "127\.0\.0\.[0-9]+:443:443"$/ {
            n443++
            print "      - \"127.0.0.1:" port ":" port "\""
            next
        }
        { print }
        /^      - HOST_PORT=/ { nhost++; print "      - NEWSPACK_ENV_HTTPS_PORT=" port }
        END { exit !(n443 == 1 && n80 <= 1 && nhost == 1) }
    ' "$file" > "$file.tmp" && mv "$file.tmp" "$file" || { rm -f "$file.tmp"; return 1; }
}

# A PCRE pattern (for `wp search-replace --regex`) matching <url> only where it
# ends: not followed by more host, port or label characters. A plain replace of
# https://x.test with https://x.test:10058 would also hit https://x.test:10058
# (doubling the port) and https://x.test.example. A period is allowed after the
# URL only when no label character follows it, so a URL ending a sentence
# ("... is: https://x.test.") is still rewritten.
env_url_regex() {
    local escaped
    escaped=$(printf '%s' "$1" | sed 's/[][\.^$*+?(){}|#/-]/\\&/g')
    printf '%s(?![\\w:-]|\\.[\\w-])\n' "$escaped"
}
