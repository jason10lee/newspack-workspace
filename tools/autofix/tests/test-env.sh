#!/bin/bash
set -uo pipefail
cd "$(dirname "$0")" || exit 1; . ./helpers.sh
E=../bin/env.sh; L=../bin/ledger.sh
export AUTOFIX_ROOT; AUTOFIX_ROOT="$(mktemp -d)"
export AUTOFIX_WORKSPACE_ROOT; AUTOFIX_WORKSPACE_ROOT="$(mktemp -d)"
# env.sh reads the dev-dependency check from the workspace it serves, so the
# fake workspace carries the real one.
mkdir -p "$AUTOFIX_WORKSPACE_ROOT/bin"; cp ../../../bin/_common.sh "$AUTOFIX_WORKSPACE_ROOT/bin/"
STUB="$(mktemp -d)"
# Resolve the real git binary BEFORE the stub dir goes on PATH, so the stub's
# pass-through fallback (for calls it doesn't specifically simulate, e.g. the
# destroy-path anchor-tag/ls-remote calls against a real repo below) invokes
# the actual tool rather than recursing into itself.
REAL_GIT="$(command -v git)"; export REAL_GIT
export PATH="$STUB:$PATH"
cat > "$STUB/n" <<'EOF'
#!/bin/bash
. "$(dirname "$0")/n-env-list.sh"
echo "n $*" >> "${N_LOG:?}"
case "$1 $2" in
  # N_MKTHEME makes `env create` leave a theme worktree behind, bare or built,
  # the way n env create's worktree step would.
  "env create")
    if [ -n "${N_MKTHEME:-}" ]; then
      wt="$(printf '%s\n' "$@" | grep -A1 -x -- --worktree | tail -1)"
      d="$AUTOFIX_WORKSPACE_ROOT/worktrees/$(printf '%s' "${wt#*:}" | tr '/' '-')/themes/${wt%%:*}"
      mkdir -p "$d"; [ "$N_MKTHEME" = built ] && : > "$d/style.css"
    fi ;;
  "env up")
    [ -n "${N_UP_OUT:-}" ] && printf '%s\n' "$N_UP_OUT"
    [ -n "${N_EXIT_UP:-}" ] && exit "$N_EXIT_UP" ;;
  "env list") n_env_list ;;
esac
exit "${N_EXIT:-0}"
EOF
# Every n stub below answers `env list --porcelain` the way a ports-mode env
# lists itself, from the names `env create` was called with.
cat > "$STUB/n-env-list.sh" <<'EOF'
n_env_list() {
  local name
  for name in $(grep -o 'env create [^ ]*' "${N_LOG:?}" | awk '{print $3}'); do
    [ -n "${N_NO_URL:-}" ] && url="" || url="https://$name.test:10042/"
    printf '%s\trunning\t%s\t-\tshared\n' "$name" "$url"
  done
  # A later env's row, written after a pause as the real listing does after a
  # per-env docker inspect: a reader that stops at its match has closed the
  # pipe by then.
  sleep 0.2
  printf 'zz-other-env\trunning\thttps://zz-other-env.test:10043/\t-\tshared\n'
}
EOF
chmod +x "$STUB/n"
export N_LOG="$STUB/n.log"; : > "$N_LOG"

# The probe request lands in the env's access log, which the workspace mounts at
# logs/env-<name>/apache2/. CURL_MISS stands for a request answered by another
# site: nothing reaches the env's log.
cat > "$STUB/curl" <<'EOF'
#!/bin/bash
echo "curl $*" >> "${CURL_LOG:?}"
url="${*: -1}"; host="${url#https://}"; name="${host%%.test*}"
[ -n "${CURL_MISS:-}" ] && exit 0
d="$AUTOFIX_WORKSPACE_ROOT/logs/env-$name/apache2"; mkdir -p "$d"
printf '%s:443 127.0.0.1 - - [x] "GET /%s HTTP/1.1" 200 1\n' "$host" "${url#*.test*/}" >> "$d/other_vhosts_access.log"
exit 0
EOF
chmod +x "$STUB/curl"
export CURL_LOG="$STUB/curl.log"; : > "$CURL_LOG"
# docker exec runs WP-CLI in the env's container. DOCKER_INACTIVE makes the
# plugin read as inactive after activation; DOCKER_BADPASS makes a password
# check fail.
cat > "$STUB/docker" <<'EOF'
#!/bin/bash
echo "docker $*" >> "${DOCKER_LOG:?}"
case "$*" in
  *"plugin is-active"*) [ -n "${DOCKER_INACTIVE:-}" ] && exit 1; exit 0 ;;
  *"check-password"*) [ -n "${DOCKER_BADPASS:-}" ] && exit 1; exit 0 ;;
  *"user get"*) [ -n "${DOCKER_USER_EXISTS:-}" ] && { echo 7; exit 0; }; exit 1 ;;
esac
exit 0
EOF
chmod +x "$STUB/docker"
export DOCKER_LOG="$STUB/docker.log"; : > "$DOCKER_LOG"
export AUTOFIX_PROBE_WAIT=0

# Base-ref discipline stub: `env.sh create` now fetches origin/main and
# pre-creates the run branch from it (see the fork-trunk leak guard, PR #723
# incident) BEFORE invoking `n env create`. Simulate that narrowly — only the
# exact calls env.sh's new create-path code makes — and pass everything else
# (worktree setup/teardown below, the real destroy-path git calls) through to
# the real git so those tests are unaffected.
cat > "$STUB/git" <<'EOF'
#!/bin/bash
echo "git $*" >> "${GIT_LOG:?}"
case "$*" in
  *"rev-parse -q --verify refs/heads/"*)
    exit "${STUB_BRANCH_EXISTS_EXIT:-1}" ;;  # default: branch doesn't exist yet
  *"rev-parse -q --verify origin/main")
    exit "${STUB_REVPARSE_EXIT:-0}" ;;
  *"fetch origin main")
    exit "${STUB_FETCH_EXIT:-0}" ;;
  *" branch "*" origin/main")
    exit 0 ;;
esac
exec "${REAL_GIT:?}" "$@"
EOF
chmod +x "$STUB/git"
export GIT_LOG="$STUB/git.log"; : > "$GIT_LOG"

bash "$L" init run-a NPPM-2993 operator-named >/dev/null
bash "$L" set run-a '.decisions += [{key:"branch_stem", value:"nppm-2993-bug-jetpack"}]'

bash "$E" create run-a newspack-multibranded-site -- --block-theme
assert_contains "$(cat "$N_LOG")" "env create autofix-nppm-2993-" "n env create called with derived name"
assert_contains "$(cat "$N_LOG")" "--worktree newspack-multibranded-site:nppm-2993-bug-jetpack-" "worktree branch carries 4hex suffix"
assert_contains "$(cat "$N_LOG")" "setup --env autofix-nppm-2993-" "n setup called"
assert_contains "$(bash "$L" get run-a '.env.name')" autofix-nppm-2993 "ledger records env"
assert_eq 1 "$(bash "$L" get run-a '.attempts.provisioning')" "attempt counted"
assert_eq "$AUTOFIX_WORKSPACE_ROOT/worktrees/$(bash "$L" get run-a .branch | tr '/' '-')" \
  "$(bash "$L" get run-a .worktree)" "create records .worktree"
# base-ref discipline (fork-trunk leak guard, PR #723 incident): the run
# branch is fetched-then-cut from upstream origin/main, BEFORE `n env
# create` runs — never from this machine's local trunk `main`.
assert_contains "$(cat "$GIT_LOG")" "fetch origin main" "origin/main fetched before worktree creation"
assert_contains "$(cat "$GIT_LOG")" "branch nppm-2993-bug-jetpack-a origin/main" \
  "run branch pre-created from origin/main, not local HEAD"
fetch_line="$(grep -n "fetch origin main" "$GIT_LOG" | head -1 | cut -d: -f1)"
branch_line="$(grep -n "branch nppm-2993-bug-jetpack-a origin/main" "$GIT_LOG" | head -1 | cut -d: -f1)"
assert_eq true "$([ "$fetch_line" -lt "$branch_line" ] && echo true || echo false)" \
  "fetch precedes branch pre-creation in the git log"

# A branch_stem rewritten after Stage 1 (how a secure run used to neutralize
# its branch name) leaves two decisions. The latest wins.
bash "$L" init run-dup NPPM-2996 operator-named >/dev/null
bash "$L" set run-dup '.decisions += [{key:"branch_stem", value:"nppm-2996-old-title-slug"}]'
bash "$L" set run-dup '.decisions += [{key:"branch_stem", value:"nppm-2996"}]'
: > "$N_LOG"
bash "$E" create run-dup newspack-multibranded-site >/dev/null 2>&1
# Anchored at the line end, so a longer stem that merely starts the same way fails.
assert_eq 1 "$(grep -cE -- '--worktree newspack-multibranded-site:nppm-2996-dup( |$)' "$N_LOG")" "duplicate branch_stem: the latest decision names the branch"
assert_eq "" "$(grep old-title-slug "$N_LOG" || true)" "duplicate branch_stem: the superseded stem is not used"

# Provisioning builds the run's unit in the env before n setup, through
# `n env up --build-worktrees`, which never installs at the workspace root.
setup_run() { bash "$L" init "$1" "$2" operator-named >/dev/null; bash "$L" set "$1" ".decisions += [{key:\"branch_stem\", value:\"$3\"}]"; }
line_of() { grep -n -- "$1" "$N_LOG" | head -1 | cut -d: -f1; }
setup_run run-bld NPPM-3010 nppm-3010-bld
: > "$N_LOG"; bash "$E" create run-bld newspack-popups >/dev/null 2>&1
assert_eq "" "$(grep 'env create autofix-nppm-3010.*--up' "$N_LOG" || true)" "create does not pass --up"
assert_contains "$(cat "$N_LOG")" "env up autofix-nppm-3010-" "create starts the env through n env up"
assert_contains "$(grep 'env up autofix-nppm-3010-' "$N_LOG")" "--build-worktrees" "and builds its worktree units"
assert_eq true "$([ "$(line_of 'env create autofix-nppm-3010')" -lt "$(line_of 'env up autofix-nppm-3010')" ] && [ "$(line_of 'env up autofix-nppm-3010')" -lt "$(line_of 'setup --env autofix-nppm-3010')" ] && echo true || echo false)" \
  "order: env create, env up --build-worktrees, then n setup"

setup_run run-bf NPPM-3011 nppm-3011-bf
: > "$N_LOG"; out="$(N_EXIT_UP=1 bash "$E" create run-bf newspack-popups 2>&1)"; rc=$?
assert_eq 1 "$rc" "a failed build fails the create"
assert_contains "$out" "n env up --build-worktrees failed" "and says which step failed"
assert_eq "" "$(grep 'setup --env' "$N_LOG" || true)" "a failed build stops before n setup"
assert_eq true "$(bash "$L" get run-bf '.env != null')" "a failed build leaves the env recorded, so a destroy can find it"

# A build failure whose cause env up names can't pass on a retry, and its fix
# (an install, or updating the root) changes the root checkout every env
# shares. So the run escalates at once instead of retrying or acting on it.
setup_run run-bm NPPM-3014 nppm-3014-bm
: > "$N_LOG"; out="$(N_EXIT_UP=1 N_UP_OUT="Error: build failed for newspack-popups: the branch imports a module the root has not installed; run an install deliberately (cause: missing-module)" bash "$E" create run-bm newspack-popups 2>&1)"; rc=$?
assert_eq 1 "$rc" "a missing-module build failure fails the create"
assert_eq escalated "$(bash "$L" get run-bm '.terminal')" "a missing-module build failure escalates the run"
assert_contains "$out" "do not install packages, update the root checkout or rebase" "and tells the run not to act on the hint"
assert_contains "$out" "the branch imports a module the root has not installed" "and keeps the cause"
err="$(printf '%s\n' "$out" | grep 'ERROR:')"
assert_contains "$err" "the branch imports a module the root has not installed" "the escalation names the cause itself"
case "$err" in *"install deliberately"*) echo "FAIL  the escalation drops the hint's remedy"; FAILURES=$((FAILURES+1)) ;; *) echo "ok    the escalation drops the hint's remedy" ;; esac
assert_eq 1 "$(bash "$L" get run-bm '.attempts.provisioning')" "a missing-module build failure uses one attempt"

setup_run run-rb NPPM-3015 nppm-3015-rb
: > "$N_LOG"; out="$(N_EXIT_UP=1 N_UP_OUT="Error: build failed for newspack-popups: the root checkout is behind the branch (a workspace package lacks an export it imports); update the root or rebase (cause: root-behind)" bash "$E" create run-rb newspack-popups 2>&1)"; rc=$?
assert_eq 1 "$rc" "a root-behind build failure fails the create"
assert_eq escalated "$(bash "$L" get run-rb '.terminal')" "a root-behind build failure escalates the run"

# The tag, not the hint's wording, decides: a reworded hint still escalates.
# A unit built from its branch's own root reports a missing export as the
# branch's: nothing on the root side can fix it, so it escalates too.
setup_run run-be NPPM-3018 nppm-3018-be
: > "$N_LOG"; out="$(N_EXIT_UP=1 N_UP_OUT="Error: build failed for newspack-popups: x (cause: branch-export)" bash "$E" create run-be newspack-popups 2>&1)"; rc=$?
assert_eq escalated "$(bash "$L" get run-be '.terminal')" "a branch-export build failure escalates the run"
assert_contains "$(printf '%s\n' "$out" | grep 'ERROR:')" "the branch's own workspace packages lack an export a unit imports" "and names the cause"

setup_run run-rw NPPM-3017 nppm-3017-rw
: > "$N_LOG"; out="$(N_EXIT_UP=1 N_UP_OUT="Error: build failed for newspack-popups: some new wording (cause: root-behind)" bash "$E" create run-rw newspack-popups 2>&1)"; rc=$?
assert_eq escalated "$(bash "$L" get run-rw '.terminal')" "a reworded hint with its cause tag still escalates"
assert_contains "$(printf '%s\n' "$out" | grep 'ERROR:')" "the root checkout is behind the branch" "and names the cause from the tag, not the wording"

setup_run run-gb NPPM-3016 nppm-3016-gb
: > "$N_LOG"; out="$(N_EXIT_UP=1 N_UP_OUT="Error: build failed for newspack-popups: see the build output above" bash "$E" create run-gb newspack-popups 2>&1)"; rc=$?
assert_eq 1 "$rc" "an unnamed build failure fails the create"
assert_eq null "$(bash "$L" get run-gb '.terminal')" "an unnamed build failure leaves the run free to retry"

setup_run run-th NPPM-3012 nppm-3012-th
: > "$N_LOG"; out="$(N_MKTHEME=bare bash "$E" create run-th newspack-theme 2>&1)"; rc=$?
assert_eq 1 "$rc" "an unbuilt theme fails the create"
assert_contains "$out" "theme newspack-theme is not built (no style.css)" "and says the theme is not built"
assert_eq "" "$(grep 'setup --env' "$N_LOG" || true)" "an unbuilt theme stops before n setup"

setup_run run-tb NPPM-3013 nppm-3013-tb
: > "$N_LOG"; N_MKTHEME=built bash "$E" create run-tb newspack-theme >/dev/null 2>&1; rc=$?
assert_eq 0 "$rc" "a built theme provisions"
assert_contains "$(cat "$N_LOG")" "setup --env autofix-nppm-3013-" "and reaches n setup"

# Under Colima every 127.0.0.N:443 reaches whichever container holds
# 127.0.0.1:443, so a per-IP env answers with another site. Create makes the
# env in ports mode and records the URL `n env list` gives it.
setup_run run-pm NPPM-3020 nppm-3020-pm
PM="$AUTOFIX_WORKSPACE_ROOT/worktrees/nppm-3020-pm-pm/plugins/newspack-story-budget"; mkdir -p "$PM"
: > "$N_LOG"; : > "$DOCKER_LOG"; : > "$CURL_LOG"
bash "$E" create run-pm newspack-story-budget >/dev/null 2>&1; rc=$?
assert_eq 0 "$rc" "a plugin run provisions"
assert_contains "$(grep 'env create autofix-nppm-3020' "$N_LOG")" "--ports" "create makes the env in ports mode"
assert_eq "https://autofix-nppm-3020-pm.test:10042/" "$(bash "$L" get run-pm '.env.url')" "and records its URL from n env list"
# n setup activates only its default plugins, so the run's own plugin would be
# left inactive.
assert_contains "$(cat "$DOCKER_LOG")" "exec newspack_env_autofix_nppm_3020_pm" "the plugin is activated in the env's container"
assert_contains "$(cat "$DOCKER_LOG")" "plugin activate newspack-story-budget" "the run's plugin is activated"
assert_contains "$(cat "$DOCKER_LOG")" "plugin is-active newspack-story-budget" "and checked"
probe="$(grep -o 'autofix-probe=[A-Za-z0-9]*' "$CURL_LOG" | head -1)"
assert_contains "$probe" "autofix-probe=" "a probe request goes to the env's URL"
assert_contains "$(cat "$CURL_LOG")" "https://autofix-nppm-3020-pm.test:10042/" "at the recorded URL"
assert_contains "$(bash "$L" get run-pm '[.stage_history[]? | .outcome] | join(" ")')" "env-reachable" "and the ledger records that it reached the env"

setup_run run-pi NPPM-3021 nppm-3021-pi
mkdir -p "$AUTOFIX_WORKSPACE_ROOT/worktrees/nppm-3021-pi-pi/plugins/newspack-story-budget"
out="$(DOCKER_INACTIVE=1 bash "$E" create run-pi newspack-story-budget 2>&1)"; rc=$?
assert_eq 1 "$rc" "a plugin that stays inactive fails the create"
assert_contains "$out" "newspack-story-budget is not active" "and says so"

setup_run run-np NPPM-3022 nppm-3022-np
: > "$DOCKER_LOG"
bash "$E" create run-np newspack-theme-x >/dev/null 2>&1
assert_eq "" "$(grep 'plugin activate' "$DOCKER_LOG" || true)" "a unit that is not a plugin is not activated"

setup_run run-pr NPPM-3023 nppm-3023-pr
out="$(CURL_MISS=1 bash "$E" create run-pr newspack-popups 2>&1)"; rc=$?
assert_eq 1 "$rc" "a probe that never reaches the env's access log fails the create"
assert_contains "$out" "do not reach env autofix-nppm-3023-pr" "and names the env"
assert_eq true "$(bash "$L" get run-pr '.env != null')" "with the env recorded, so a destroy can find it"

setup_run run-nu NPPM-3024 nppm-3024-nu
out="$(N_NO_URL=1 bash "$E" create run-nu newspack-popups 2>&1)"; rc=$?
assert_eq 1 "$rc" "an env with no URL in n env list fails the create"
assert_contains "$out" "no URL" "and says so"

# The tester's account: the password reaches WP-CLI as an argument, never a
# pipe (a `docker exec` without -i drops piped input), and is checked before
# it is handed on. It goes to a file in the run dir, never to stdout.
RD="$AUTOFIX_ROOT/runs/run-pm"
: > "$DOCKER_LOG"
out="$(bash "$E" tester run-pm 2>&1)"; rc=$?
assert_eq 0 "$rc" "tester creates an account"
assert_contains "$(cat "$DOCKER_LOG")" "user create tester" "with WP-CLI's user create"
assert_contains "$(cat "$DOCKER_LOG")" "--role=administrator" "as an administrator"
assert_contains "$(cat "$DOCKER_LOG")" "check-password tester" "and checks the password"
pw="$(grep '^PASSWORD=' "$RD/tester.env" | cut -d= -f2)"
assert_eq true "$([ ${#pw} -ge 16 ] && echo true || echo false)" "the password is written to the run dir"
assert_eq "https://autofix-nppm-3020-pm.test:10042/" "$(grep '^URL=' "$RD/tester.env" | cut -d= -f2)" "with the site URL"
assert_eq 600 "$(stat -f %Lp "$RD/tester.env" 2>/dev/null || stat -c %a "$RD/tester.env")" "readable by the owner only"
case "$out" in *"$pw"*) echo "FAIL  the password stays off stdout"; FAILURES=$((FAILURES+1)) ;; *) echo "ok    the password stays off stdout" ;; esac
assert_contains "$out" "$RD/tester.env" "stdout names the file instead"
: > "$DOCKER_LOG"
DOCKER_USER_EXISTS=1 bash "$E" tester run-pm >/dev/null 2>&1
assert_contains "$(cat "$DOCKER_LOG")" "user update tester" "an existing tester gets a new password"
out="$(DOCKER_BADPASS=1 bash "$E" tester run-pm 2>&1)"; rc=$?
assert_eq 1 "$rc" "a password that fails its check fails the command"
assert_contains "$out" "check-password" "and says which check failed"

# failure path: N_EXIT=1 twice more → third create attempt dies at cap
export N_EXIT=1
bash "$E" create run-a newspack-multibranded-site >/dev/null 2>&1 || true
bash "$E" create run-a newspack-multibranded-site >/dev/null 2>&1 && rc=0 || rc=$?
assert_eq 1 "$rc" "provisioning cap enforced"
assert_eq 3 "$(bash "$L" get run-a '.attempts.provisioning')" "attempts capped at 3"

# regression: at cap, create dies BEFORE running any n command (even if n would succeed)
unset N_EXIT
bash "$L" init run-b NPPM-2993 operator-named >/dev/null
bash "$L" set run-b '.decisions += [{key:"branch_stem", value:"nppm-2993-bug-jetpack"}]'
bash "$L" set run-b '.attempts.provisioning = 3'
lines_before="$(wc -l < "$N_LOG")"
bash "$E" create run-b newspack-multibranded-site >/dev/null 2>&1 && rc=0 || rc=$?
assert_eq 1 "$rc" "at-cap create dies even when n would succeed"
assert_eq "$lines_before" "$(wc -l < "$N_LOG")" "at-cap create runs no n command"

# regression: destroy with recorded branch but missing worktree dir dies, no n env destroy
log_before="$(cat "$N_LOG")"
bash "$E" destroy run-a >/dev/null 2>&1 && rc=0 || rc=$?
assert_eq 1 "$rc" "destroy dies when worktree dir missing for recorded branch"
assert_eq "$log_before" "$(cat "$N_LOG")" "missing-worktree destroy runs no n command"

# CRITICAL 1 regression: a slashed branch's worktree lives at the SANITIZED
# path (n's safe_branch=$(tr '/' '-')) — destroy must find it there and run
# the anchor-tag + push-check safeguard (RAW branch ref for ls-remote), not
# take the missing-worktree death path.
ORIGIN="$(mktemp -d)"; git init --bare -q "$ORIGIN"
SLASH_WT="$AUTOFIX_WORKSPACE_ROOT/worktrees/jason-nppm-1-fix"
mkdir -p "$SLASH_WT"
( cd "$SLASH_WT" && git init -q \
    && git -c user.email=t@example.com -c user.name=t commit --allow-empty -qm init \
    && git remote add origin "$ORIGIN" \
    && git push -q origin HEAD:refs/heads/jason/nppm-1-fix )

bash "$L" init run-slash NPPM-9 operator-named >/dev/null
bash "$L" set run-slash '.env = {name:"autofix-env-slash"}'
bash "$L" set run-slash '.branch = "jason/nppm-1-fix"'
log_before="$(cat "$N_LOG")"
bash "$E" destroy run-slash >/dev/null 2>&1 && rc=0 || rc=$?
assert_eq 0 "$rc" "slashed branch: destroy succeeds (worktree found at sanitized path)"
assert_contains "$(git -C "$SLASH_WT" tag -l)" "autofix-anchor-run-slash" \
  "slashed branch: anchor tag created in the sanitized worktree dir"
assert_eq "n env destroy autofix-env-slash" "$(grep 'env destroy autofix-env-slash' "$N_LOG")" \
  "slashed branch: n env destroy invoked (push-check passed via RAW branch ls-remote)"
assert_eq "null" "$(bash "$L" get run-slash '.env')" \
  "destroy clears .env so sweeps don't retry a completed destroy"

# Squash merge deletes the remote branch. GitHub keeps refs/pull/<n>/head, so
# a tip contained there is preserved and destroy may proceed; before this every
# merged run read as "never pushed" and the sweep could not clean it up.
ORIGIN2="$(mktemp -d)"; git init --bare -q "$ORIGIN2"
MERGED_WT="$AUTOFIX_WORKSPACE_ROOT/worktrees/nppm-7-merged"
mkdir -p "$MERGED_WT"
( cd "$MERGED_WT" && git init -q \
    && git -c user.email=t@example.com -c user.name=t commit --allow-empty -qm fix \
    && git remote add origin "$ORIGIN2" \
    && git push -q origin HEAD:refs/pull/77/head )
bash "$L" init run-merged NPPM-7 operator-named >/dev/null
bash "$L" set run-merged '.env = {name:"autofix-env-merged"} | .branch = "nppm-7-merged" | .pr = {number:77}'
bash "$E" destroy run-merged >/dev/null 2>&1 && rc=0 || rc=$?
assert_eq 0 "$rc" "merged PR (remote branch deleted): destroy accepts a tip preserved in refs/pull/<n>/head"
assert_eq "n env destroy autofix-env-merged" "$(grep 'env destroy autofix-env-merged' "$N_LOG")" "merged PR: n env destroy invoked"

# ...but a commit made after the PR head was last pushed is still unpushed.
( cd "$MERGED_WT" && git -c user.email=t@example.com -c user.name=t commit --allow-empty -qm later )
bash "$L" set run-merged '.env = {name:"autofix-env-merged2"}'
bash "$E" destroy run-merged >/dev/null 2>&1 && rc=0 || rc=$?
assert_eq 1 "$rc" "tip ahead of the PR head: destroy still refuses"
assert_eq "" "$(grep 'autofix-env-merged2' "$N_LOG" || true)" "tip ahead of the PR head: no n env destroy"

# No branch and no PR number recorded: refuse, as before.
bash "$L" set run-merged '.pr = null'
bash "$E" destroy run-merged >/dev/null 2>&1 && rc=0 || rc=$?
assert_eq 1 "$rc" "no remote branch and no PR number: destroy refuses"

# base-ref discipline: a branch that already exists locally (e.g. a resumed
# run re-invoking create) is left alone — `n branch` is only run to CREATE
# it, never to reset an existing one.
bash "$L" init run-c NPPM-2994 operator-named >/dev/null
bash "$L" set run-c '.decisions += [{key:"branch_stem", value:"nppm-2994-bug-existing"}]'
: > "$GIT_LOG"
STUB_BRANCH_EXISTS_EXIT=0 bash "$E" create run-c newspack-multibranded-site -- --block-theme >/dev/null
assert_contains "$(cat "$GIT_LOG")" "fetch origin main" "existing-branch case still fetches origin/main"
assert_eq "" "$(grep 'branch nppm-2994-bug-existing-c origin/main' "$GIT_LOG" || true)" \
  "existing-branch case does NOT re-create an already-existing branch"

# base-ref discipline: origin/main fetch failure is tolerated only when
# origin/main already resolves locally; if it can't resolve at all, die
# rather than falling back to the local trunk HEAD.
bash "$L" init run-d NPPM-2995 operator-named >/dev/null
bash "$L" set run-d '.decisions += [{key:"branch_stem", value:"nppm-2995-bug-nofetch"}]'
: > "$GIT_LOG"
STUB_FETCH_EXIT=1 STUB_REVPARSE_EXIT=1 \
  bash "$E" create run-d newspack-multibranded-site >/dev/null 2>&1 && rc=0 || rc=$?
assert_eq 1 "$rc" "unresolvable origin/main (fetch fails, no cached ref) dies rather than guessing the base"
assert_eq "" "$(grep 'branch nppm-2995' "$GIT_LOG" || true)" \
  "unresolvable origin/main: branch never pre-created"
# --- profiles -----------------------------------------------------------------
PROF="$(mktemp)"; cat > "$PROF" <<'EOF'
{ "newspack-workspace": { "base": {"ref":"origin/main","fetch":"origin main"}, "env": true,
    "path_scope": ["plugins/{affected_repo}/"], "commands": [], "suite": null, "lint": "phpcs", "push_remote": "origin" },
  "noenv": { "base": {"ref":"main","fetch":null}, "env": false, "path_scope": ["tools/"],
    "commands": [], "suite": null, "lint": "none", "push_remote": "fork" } }
EOF
export AUTOFIX_PROFILES="$PROF"
bash "$L" init rune NPPM-7 forge >/dev/null
bash "$L" set rune '.decisions += [{key:"branch_stem", value:"nppm-7-x"}, {key:"profile", value:"noenv"}]'
: > "$N_LOG"
out="$(bash "$E" create rune newspack-plugin 2>&1)" && rc=0 || rc=$?
assert_eq 1 "$rc" "env.sh create refuses a profile without an env"
assert_contains "$out" "has no env" "refusal says the profile has no env"
assert_eq "" "$(cat "$N_LOG")" "no n env call for an env-less profile"
unset AUTOFIX_PROFILES
# A new env's worktree has no dev dependencies, so create installs them for the
# affected unit when it declares Composer packages and has none installed.
# `n composer` resolves its project from the cwd, so it runs from that unit.
cat > "$STUB/n" <<'EOF'
#!/bin/bash
. "$(dirname "$0")/n-env-list.sh"
echo "n $*" >> "${N_LOG:?}"
[ "$1 $2" = "env list" ] && n_env_list
[ "$1" = composer ] && echo "$PWD" >> "${N_CWD_LOG:?}"
exit "${N_EXIT:-0}"
EOF
chmod +x "$STUB/n"
export N_CWD_LOG="$STUB/n-cwd.log"
bash "$L" init run-cmp NPPM-3001 operator-named >/dev/null
bash "$L" set run-cmp '.decisions += [{key:"branch_stem", value:"nppm-3001-x"}]'
P="$AUTOFIX_WORKSPACE_ROOT/worktrees/nppm-3001-x-cmp/plugins/my-plugin"; mkdir -p "$P"; echo '{}' > "$P/composer.json"
: > "$N_LOG"; : > "$N_CWD_LOG"
bash "$E" create run-cmp my-plugin >/dev/null 2>&1; rc=$?
assert_eq 0 "$rc" "create succeeds with a Composer unit"
assert_contains "$(cat "$N_LOG")" "n composer install" "and installs its dev dependencies"
assert_eq "$P" "$(cat "$N_CWD_LOG")" "from the unit's directory in the run's worktree"
assert_eq 2 "$(grep -c -E '^n (env create|setup)' "$N_LOG")" "after the env is created and set up"

bash "$L" init run-cmq NPPM-3002 operator-named >/dev/null
bash "$L" set run-cmq '.decisions += [{key:"branch_stem", value:"nppm-3002-x"}]'
Q="$AUTOFIX_WORKSPACE_ROOT/worktrees/nppm-3002-x-cmq/plugins/my-plugin"; mkdir -p "$Q/vendor/composer"; echo '{}' > "$Q/composer.json"
# Env up leaves a runtime-only vendor/; installed.json's top-level "dev" flag
# is what tells it apart from a complete one.
printf '{\n    "packages": [],\n    "dev": false,\n    "dev-package-names": []\n}\n' > "$Q/vendor/composer/installed.json"
: > "$N_LOG"; bash "$E" create run-cmq my-plugin >/dev/null 2>&1
assert_eq 1 "$(grep -c 'composer install' "$N_LOG")" "a runtime-only vendor/ still gets its dev dependencies"
printf '{\n    "packages": [],\n    "dev": true,\n    "dev-package-names": []\n}\n' > "$Q/vendor/composer/installed.json"
bash "$L" set run-cmq '.attempts.provisioning = 0'
: > "$N_LOG"; bash "$E" create run-cmq my-plugin >/dev/null 2>&1
assert_eq 0 "$(grep -c 'composer' "$N_LOG")" "a unit with dev dependencies installed is left alone"

# A forge run's pinned tooling holds only tools/ and .claude/skills/, so the
# dev-dependency check has to come from the workspace, not from beside env.sh.
PIN="$(mktemp -d)"; mkdir -p "$PIN/tools"; cp -R "$(cd .. && pwd)" "$PIN/tools/autofix"
bash "$L" set run-cmq '.attempts.provisioning = 0'
: > "$N_LOG"; bash "$PIN/tools/autofix/bin/env.sh" create run-cmq my-plugin >/dev/null 2>&1
assert_eq 0 "$(grep -c 'composer' "$N_LOG")" "pinned tooling reads the dev-dependency check from the workspace"

bash "$L" init run-cmr NPPM-3003 operator-named >/dev/null
bash "$L" set run-cmr '.decisions += [{key:"branch_stem", value:"nppm-3003-x"}]'
mkdir -p "$AUTOFIX_WORKSPACE_ROOT/worktrees/nppm-3003-x-cmr/plugins/my-plugin"
: > "$N_LOG"; bash "$E" create run-cmr my-plugin >/dev/null 2>&1
assert_eq 0 "$(grep -c 'composer' "$N_LOG")" "so is a unit without composer.json"

bash "$L" init run-cms NPPM-3004 operator-named >/dev/null
bash "$L" set run-cms '.decisions += [{key:"branch_stem", value:"nppm-3004-x"}]'
S="$AUTOFIX_WORKSPACE_ROOT/worktrees/nppm-3004-x-cms/themes/my-theme"; mkdir -p "$S"; echo '{}' > "$S/composer.json"
# A built theme, so the create gets past the style.css check to its composer step.
: > "$S/style.css"
cat > "$STUB/n" <<'EOF'
#!/bin/bash
. "$(dirname "$0")/n-env-list.sh"
echo "n $*" >> "${N_LOG:?}"
[ "$1 $2" = "env list" ] && n_env_list
[ "$1" = composer ] && exit 3
exit 0
EOF
: > "$N_LOG"; out="$(bash "$E" create run-cms my-theme 2>&1)"; rc=$?
assert_eq 1 "$rc" "a failed install fails the create"
assert_contains "$out" "composer install failed" "and says so"
assert_eq true "$(bash "$L" get run-cms '.env != null')" "with the env recorded, so a destroy can find it"

finish
