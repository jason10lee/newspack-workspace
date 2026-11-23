#!/bin/bash

source "$(dirname "${BASH_SOURCE[0]}")/_common.sh"
source "$(dirname "${BASH_SOURCE[0]}")/repos.sh"
source "$(dirname "${BASH_SOURCE[0]}")/ssl-trust.sh"
source "$(dirname "${BASH_SOURCE[0]}")/env-hosts.sh"
source "$(dirname "${BASH_SOURCE[0]}")/env-ports.sh"

# Sanitize env name for use as a database name (replace dashes with underscores).
db_name_for_env() {
    echo "wordpress_$(echo "$1" | tr '-' '_')"
}

# The PHPUnit database for an env. Created lazily by the first `n test-php` run
# in the env, so it may not exist. Keep in step with bin/test-php.sh, which
# derives the same name inside the container from $MYSQL_DATABASE.
test_db_name_for_env() {
    echo "wp_tests_$(echo "$1" | tr '-' '_')"
}

# Find the next free env slot (2-254), shared by per-IP envs (127.0.0.N) and
# ports-mode envs (127.0.0.1:10000+N). Checks both compose files and running
# containers to avoid conflicts.
next_env_slot() {
    local used
    used=$(env_used_slots "$NABSPATH" "$(docker ps --format '{{.Ports}}' 2>/dev/null)")
    env_next_slot "$used" || exit 1
}

# Read domain from a compose file's WP_DOMAIN env var.
domain_for_env() {
    grep 'WP_DOMAIN=' "$1" | head -1 | sed 's/.*WP_DOMAIN=//'
}

# Read loopback IP from a compose file.
ip_for_env() {
    grep -o '127\.0\.0\.[0-9]*' "$1" | head -1
}

# Point a ports-mode env's NEWSPACK_URL at <site_url>. wp-config.php derives
# WP_HOME/WP_SITEURL from it, and init-wp.sh writes it once from WP_DOMAIN with
# no port. WordPress stores WP_SITEURL as the siteurl row at install, so this
# must run before `wp core install`; otherwise the row is portless and the next
# `n env up` search-replaces it into URLs that already carry the port.
set_ports_newspack_url() {
    local container="$1" site_url="$2" current
    current=$(docker exec "$container" wp --allow-root config get NEWSPACK_URL 2>/dev/null) || return 0
    [[ -n "$current" && "$current" != "$site_url" ]] || return 0
    docker exec "$container" wp --allow-root config set NEWSPACK_URL "'${site_url}'" --raw --type=constant >/dev/null \
        && echo "Set NEWSPACK_URL to $site_url"
}

# Parse a docker-compose volume line for a worktree mount and emit
# "repo|branch|kind" (kind ∈ monorepo|repos). Handles three shapes:
#   legacy (pre-monorepo): "- ./worktrees/<repo>/<branch>:/newspack-repos/<repo>"
#   monorepo:              "- ./worktrees/<safe_branch>/plugins/<repo>:/newspack-plugins/<repo>"
#                          "- ./worktrees/<safe_branch>/themes/<repo>:/newspack-themes/<repo>"
#   repos (standalone):    "- ./worktrees-repos/<repo>/<safe_branch>:/newspack-repos/{plugins,themes}/<repo>"
# Returns non-zero for lines that don't match any shape.
parse_worktree_mount() {
    local line="$1"
    # Standalone repos/ worktree. Both fields come from the host path, which is
    # always "worktrees-repos/<repo>/<safe_branch>" (neither segment has a slash);
    # the container side is always under /newspack-repos/.
    if [[ "$line" =~ ^[[:space:]]*-[[:space:]]+\./worktrees-repos/([^[:space:]/:]+)/([^[:space:]/:]+):/newspack-repos/ ]]; then
        local repos_repo="${BASH_REMATCH[1]}"
        local repos_branch="${BASH_REMATCH[2]}"
        [[ -n "$repos_repo" && -n "$repos_branch" ]] || return 1
        echo "$repos_repo|$repos_branch|repos"
        return 0
    fi
    # Use regex extraction so the parser tolerates exactly what the grep
    # admits (tabs / multi-space after the dash) and cuts cleanly at the
    # next `:` — so mount-mode suffixes (`:ro`, `:cached`) and trailing
    # comments don't fold into the captured fields.
    #
    # The emitted `branch` is the *mount-derived* identifier — the directory
    # name as it appears in the compose file's host path. Legacy mounts have
    # the unsanitized branch in the directory name; monorepo mounts have the
    # sanitized (safe) form. Use resolve_unsanitized_branch() to recover the
    # display form for the monorepo case. Keeping the parser mount-path-only
    # ensures filesystem operations (e.g., worktree.sh remove) get a stable
    # identifier that doesn't drift when the worktree's git state changes.
    [[ "$line" =~ ^[[:space:]]*-[[:space:]]+\./worktrees/([^[:space:]:]+):/newspack-(repos|plugins|themes)/([^[:space:]:]+) ]] || return 1
    local host_rel="worktrees/${BASH_REMATCH[1]}"
    local container_type="${BASH_REMATCH[2]}"
    local repo="${BASH_REMATCH[3]}"
    local branch=""
    case "$container_type" in
        repos)
            # Legacy: host = ./worktrees/<repo>/<branch> (slashes preserved in directory name).
            # NB: this legacy pre-monorepo mount is still emitted with kind
            # "monorepo" below, so on destroy it routes through `worktree.sh
            # remove` and no-ops (no monorepo worktrees/<branch> dir exists),
            # orphaning very old envs. Matches upstream; flagged for awareness.
            branch="${host_rel#worktrees/$repo/}"
            ;;
        plugins|themes)
            # Monorepo: host = ./worktrees/<safe_branch>/{plugins,themes}/<repo>.
            branch="${host_rel#worktrees/}"
            branch="${branch%/*/$repo}"
            ;;
    esac
    [[ -n "$repo" && -n "$branch" ]] || return 1
    echo "$repo|$branch|monorepo"
}

# Resolve the unsanitized git branch name for a worktree directory.
# Display-only — never use the result as a filesystem identifier. Falls back
# to the safe (directory-name) form when the worktree is missing or its branch
# ref can't be resolved (e.g., detached HEAD).
resolve_unsanitized_branch() {
    local safe_branch="$1"
    local repos_repo="$2"  # set for standalone repos/ worktrees.
    local wt_dir
    if [[ -n "$repos_repo" ]]; then
        wt_dir="$NABSPATH/worktrees-repos/$repos_repo/$safe_branch"
    else
        wt_dir="$NABSPATH/worktrees/$safe_branch"
    fi
    local resolved
    resolved=$(git -C "$wt_dir" branch --show-current 2>/dev/null)
    [[ -n "$resolved" ]] && echo "$resolved" || echo "$safe_branch"
}

# Iterate worktree mount lines in a compose file and yield "repo|branch|kind"
# triples (kind ∈ monorepo|repos), as emitted by parse_worktree_mount.
each_worktree_in_env() {
    local file="$1"
    while IFS= read -r line; do
        parse_worktree_mount "$line"
    done < <(grep -E '^[[:space:]]*-[[:space:]]+\./worktrees(-repos)?/[^[:space:]:]+:/newspack-(repos|plugins|themes)/[^[:space:]:]+' "$file" 2>/dev/null)
}

# True for an explicit help request in the name position. It matches -h and
# --help and nothing else, so `up --all` — the one other dash-leading token read
# from that position — still reaches its own branch below.
is_help_arg() {
    [[ "$1" == "-h" || "$1" == "--help" ]]
}

# Print a subcommand's usage and exit. Status 0 when the user asked for help,
# 1 when the name was simply missing — one usage string serves both, and the
# caller passes whatever it read positionally so this can tell them apart.
env_usage() {
    local name="$1"; shift
    printf '%s\n' "$@"
    is_help_arg "$name" && exit 0
    exit 1
}

# For subcommands that take nothing after the name. Without it, a mistyped or
# imagined flag is ignored and the command runs anyway, which on destroy drops
# the env's database and deletes its worktree.
reject_extra_args() {
    if [[ $# -gt 2 ]]; then
        echo "Unknown option: $3"
        exit 1
    fi
}

# The two compose volumes that give a monorepo worktree's branch its own root
# in the container. A unit's links to the workspace packages are relative
# (../../../packages/*), so building from the whole worktree resolves them to
# the branch's packages/ rather than the root checkout's. The root's install is
# laid over the worktree's own node_modules: it was built in the container,
# while a worktree installed on the host carries host binaries. It is read-only
# so that no build can rewrite what every other env and the host share.
branch_root_volumes() {
    local safe_branch="$1"
    echo "      - ./worktrees/$safe_branch:/newspack-worktrees/$safe_branch"
    echo "      - ./node_modules:/newspack-worktrees/$safe_branch/node_modules:ro"
}

# True when an env's compose file carries a branch's volumes. An env created
# before they existed has none, and its units build the way they always have.
branch_root_mounted() {
    local compose_file="$1" safe_branch="$2"
    grep -Fqx -- "      - ./worktrees/$safe_branch:/newspack-worktrees/$safe_branch" "$compose_file" 2>/dev/null
}

# The pnpm the root was installed with, from its packageManager field. Run from a
# worktree, corepack would follow the branch's field instead, and a branch that
# changes it would fetch another pnpm to run against the root's read-only
# install. A pnpm that corepack launched never switches itself to another
# packageManager version, so naming the root's here is enough. The branch builds
# also turn off manage-package-manager-versions, which only matters for a pnpm
# installed some other way.
root_pnpm_spec() {
    sed -n 's/.*"packageManager"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$NABSPATH/package.json" 2>/dev/null | head -n1
}

# Name the likely cause of a failed worktree build from its log. The trailing
# "(cause: …)" tag is what scripts match, so the wording around it can change;
# a failure no tag names gets none, and callers treat it as unknown.
#
# Pass "branch" as the second argument for a build run from the branch's own
# root: there a missing workspace export is the branch's, not a sign that the
# root checkout is behind.
build_failure_hint() {
    local log="$1" mode="${2:-}"
    if grep -q "Module not found: Error: Can't resolve" "$log"; then
        echo "the branch imports a module the root has not installed; run an install deliberately (cause: missing-module)"
    elif grep -Eq "export '[^']*' \(imported as '[^']*'\) was not found in" "$log" && [[ "$mode" == branch ]]; then
        echo "the branch's own workspace packages lack an export a unit imports (cause: branch-export)"
    elif grep -Eq "export '[^']*' \(imported as '[^']*'\) was not found in" "$log"; then
        echo "the root checkout is behind the branch (a workspace package lacks an export it imports); update the root or rebase (cause: root-behind)"
    else
        echo "see the build output above"
    fi
}

# Give each worktree in an env the branch's own built assets.
#
# The root's built dirs are copied in first, as upstream always has. A monorepo
# unit then builds in place in the container. It never installs: the root
# checkout's lockfile and node_modules are shared by every other env and the
# host, so the build resolves its dependencies from them and fails rather than
# serving a bundle that imports something the root lacks.
#
# Where the env carries its branch's volumes (branch_root_volumes), the unit
# builds from the whole worktree at /newspack-worktrees/<branch>, after that
# branch's packages/*, so it imports the branch's workspace packages. An env
# created without them builds from /newspack-monorepo, where the unit is mounted
# into the root checkout and imports the root's packages.
#
# NODE_PATH is set because a worktree that pnpm installed on the host has .bin
# shims with host paths baked into their NODE_PATH, and undeclared imports
# (newspack-theme's postcss) resolve only through it. The shims keep a NODE_PATH
# that is already set, so the root's hoist directory stays reachable.
build_env_worktrees() {
    local container="$1" compose_file="$2"
    local repo safe_branch kind host src dst dir
    local units=()
    while IFS='|' read -r repo safe_branch kind; do
        if [[ "$kind" == "monorepo" ]]; then
            host=$(get_repo_host_path "$repo")
            [[ -n "$host" ]] || continue
            src="$NABSPATH/$host"
            dst="$NABSPATH/worktrees/$safe_branch/$host"
        else
            host=$(get_standalone_repo_host_path "$repo")
            [[ -n "$host" ]] || continue
            src="$NABSPATH/$host"
            dst="$NABSPATH/worktrees-repos/$repo/$safe_branch"
        fi
        # A legacy mount can name a path that no longer exists; skip it.
        [[ -d "$dst" ]] || continue
        echo "Copying built assets for $repo..."
        for dir in node_modules vendor dist build; do
            # Never copy over a dir the worktree already has: cp would nest the
            # copy inside it, and the worktree's own install is the better one.
            if [[ -d "$src/$dir" && ! -e "$dst/$dir" ]]; then
                # A monorepo unit's build output is rewritten in place below,
                # and a build without a clean step would write through a hard
                # link into the root's copy, which every other env serves.
                if [[ "$kind" == "monorepo" && ( "$dir" == dist || "$dir" == build ) ]]; then
                    cp -a "$src/$dir" "$dst/$dir"
                else
                    cp -al "$src/$dir" "$dst/$dir" 2>/dev/null || cp -a "$src/$dir" "$dst/$dir"
                    # A build from the branch's root writes its caches here. One
                    # rewritten in place would write through a hard link into the
                    # root's copy, so the branch starts a cache of its own.
                    if [[ "$kind" == "monorepo" && "$dir" == node_modules ]] \
                        && branch_root_mounted "$compose_file" "$safe_branch"; then
                        rm -rf "$dst/node_modules/.cache"
                    fi
                fi
            fi
        done
        [[ "$kind" == "monorepo" ]] && units+=("$repo|$dst|$safe_branch")
    done < <(each_worktree_in_env "$compose_file")

    [[ ${#units[@]} -gt 0 ]] || return 0

    docker exec "$container" bash -c 'command -v pnpm >/dev/null 2>&1 || corepack enable pnpm' || {
        echo "Error: could not enable pnpm in $container"
        return 1
    }

    local unit pkg log rc root mode pnpm_cmd spec built=" "
    spec=$(root_pnpm_spec)
    pnpm_cmd="pnpm"
    [[ -n "$spec" ]] && pnpm_cmd="corepack $spec"
    for unit in "${units[@]}"; do
        IFS='|' read -r repo dst safe_branch <<< "$unit"
        # The pnpm filter needs the package's name, which often differs from
        # its directory (newspack-plugin is "newspack").
        pkg=$(sed -n 's/.*"name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$dst/package.json" 2>/dev/null | head -n1)
        [[ -n "$pkg" ]] || pkg="$repo"
        if branch_root_mounted "$compose_file" "$safe_branch"; then
            root="/newspack-worktrees/$safe_branch"
            mode=branch
            if [[ "$built" != *" $safe_branch "* ]]; then
                build_branch_packages "$container" "$safe_branch" "$pnpm_cmd" || return 1
                built+="$safe_branch "
            fi
            echo "Building $repo in place (--filter $pkg)..."
            log=$(mktemp)
            docker exec -e NODE_PATH="$root/node_modules/.pnpm/node_modules" \
                -e npm_config_manage_package_manager_versions=false "$container" \
                bash -c "cd $root && $pnpm_cmd --filter '$pkg' run --if-present build" 2>&1 | tee "$log"
        else
            mode=""
            echo "Building $repo in place (--filter $pkg)..."
            log=$(mktemp)
            # --if-present: a unit with no build script (super-cool-ad-inserter)
            # has nothing to compile, so it counts as built rather than failing.
            docker exec -e NODE_PATH=/newspack-monorepo/node_modules/.pnpm/node_modules "$container" \
                bash -c "cd /newspack-monorepo && pnpm --filter '$pkg' run --if-present build" 2>&1 | tee "$log"
        fi
        rc=${PIPESTATUS[0]}
        # webpack reports a missing workspace export as a warning and exits 0,
        # but the bundle then imports undefined at runtime.
        if [[ "$rc" -ne 0 ]] || grep -Eq "export '[^']*' \(imported as '[^']*'\) was not found in" "$log"; then
            echo "Error: build failed for $repo: $(build_failure_hint "$log" "$mode")"
            rm -f "$log"
            return 1
        fi
        rm -f "$log"
    done
}

# Build a branch's workspace packages from its own root, once, before its units.
# Plugins import newspack-components' build output, so the branch's source alone
# would leave them on whatever dist the worktree holds. A package missing its
# node_modules gets the root's, whose links are relative and so resolve through
# the read-only overlay.
build_branch_packages() {
    local container="$1" safe_branch="$2" pnpm_cmd="$3"
    local wt="$NABSPATH/worktrees/$safe_branch" root="/newspack-worktrees/$2" d p log rc
    for d in "$NABSPATH"/packages/*/node_modules; do
        [[ -d "$d" ]] || continue
        p=$(basename "$(dirname "$d")")
        if [[ -d "$wt/packages/$p" && ! -e "$wt/packages/$p/node_modules" ]]; then
            cp -a "$d" "$wt/packages/$p/node_modules"
        fi
    done
    echo "Building workspace packages for $safe_branch..."
    log=$(mktemp)
    docker exec -e NODE_PATH="$root/node_modules/.pnpm/node_modules" \
        -e npm_config_manage_package_manager_versions=false "$container" \
        bash -c "cd $root && $pnpm_cmd --filter './packages/*' run --if-present build" 2>&1 | tee "$log"
    rc=${PIPESTATUS[0]}
    if [[ "$rc" -ne 0 ]] || grep -Eq "export '[^']*' \(imported as '[^']*'\) was not found in" "$log"; then
        echo "Error: build failed for workspace packages on $safe_branch: $(build_failure_hint "$log" branch)"
        rm -f "$log"
        return 1
    fi
    rm -f "$log"
}

# Only dispatch subcommands when executed directly. When sourced (e.g. by the
# host-side unit tests) just define the helpers above and return.
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
# The arms below look for a help flag only in the name position. Without this, a
# help flag after the name does not print usage. A help flag anywhere is a help
# request, so move it into the name position before dispatch. cleanup and
# e2e-setup parse their own options.
case $1 in
    create|up|down|destroy|list)
        for arg in "${@:2}"; do
            if is_help_arg "$arg"; then
                set -- "$1" "$arg"
                break
            fi
        done
        ;;
esac

case $1 in
    create)
        env_name="$2"
        if [[ -z "$env_name" ]] || is_help_arg "$env_name"; then
            env_usage "$env_name" "Usage: n env create <name> --worktree <repo>:<branch> [--worktree ...] [--domain <domain>] [--isolated-db] [--ports] [--up]" "" "  --ports  Publish HTTPS on 127.0.0.1:<10000+slot> instead of the env's own loopback IP (for Colima/Lima; see bin/env-ports.sh)."
        fi
        validate_new_env_name "$env_name"
        # Reject names that would collide after dash/dot/underscore normalization.
        # validate_new_env_name permits interior dots; env_safe_name folds them to
        # underscores alongside dashes, so foo-bar, foo.bar, and foo_bar all resolve
        # to the same docker-safe identifier and must not coexist.
        normalized=$(env_safe_name "$env_name")
        for f in "$NABSPATH"/docker-compose.env-*.yml; do
            [[ -f "$f" ]] || continue
            existing=$(basename "$f" | sed 's/docker-compose\.env-//' | sed 's/\.yml//')
            [[ "$existing" == "$env_name" ]] && continue
            if [[ "$(env_safe_name "$existing")" == "$normalized" ]]; then
                echo "Error: '$env_name' conflicts with existing environment '$existing' (same container/database name after normalization)"
                exit 1
            fi
        done
        shift 2
        worktree_volumes=""
        # Worktrees to create are recorded here during arg parsing and only
        # created after the whole arg list validates (below), so a bad later
        # --worktree/--domain can't leave an orphaned worktree behind. Each entry
        # is "mono|<branch>|<abs_dir>" or "repos|<repo>|<branch>|<abs_dir>".
        wt_specs=()
        # Branches whose root volumes are already in worktree_volumes; space
        # delimited, since /bin/bash 3.2 has no associative arrays.
        branch_roots=" "
        domain=""
        auto_up=false
        isolated_db=false
        ports_mode=false
        while [[ $# -gt 0 ]]; do
            case $1 in
                --worktree)
                    if [[ -z "$2" || "$2" == --* ]]; then
                        echo "Error: --worktree requires a value (plugin:branch)"
                        exit 1
                    fi
                    IFS=':' read -r wt_repo wt_branch <<< "$2"
                    validate_name "$wt_repo" "repo"
                    validate_name "$wt_branch" "branch"
                    # Sanitize branch for directory name (feat/foo -> feat-foo).
                    safe_branch=$(echo "$wt_branch" | tr '/' '-')
                    wt_host_path=$(get_repo_host_path "$wt_repo")
                    if [[ -n "$wt_host_path" ]]; then
                        # ---- Monorepo plugin/theme: worktree of the workspace repo. ----
                        # Record the worktree for creation after arg parsing.
                        wt_specs+=("mono|$wt_branch|$NABSPATH/worktrees/$safe_branch")
                        # Mount the specific plugin/theme subdirectory from the worktree.
                        if [[ "$wt_host_path" == themes/* ]]; then
                            wt_container_path="/newspack-themes/$wt_repo"
                        else
                            wt_container_path="/newspack-plugins/$wt_repo"
                        fi
                        worktree_dir="./worktrees/$safe_branch/$wt_host_path"
                        # Mount the worktree subdir at BOTH container roots:
                        #   - the site-serving path (/newspack-plugins|themes/<repo>), and
                        #   - the pnpm-workspace path (/newspack-monorepo/<host_path>).
                        # The site reads the first; the JS toolchain (n build / n test-js /
                        # jest, all resolved under /newspack-monorepo) reads the second. Without
                        # the workspace mount the toolchain builds/tests the *main* checkout's
                        # source, never the worktree's, and the worktree's own node_modules has
                        # relative pnpm symlinks (../../../packages/*) that only resolve when the
                        # plugin sits at its real workspace location. Mounting here makes both
                        # work, so builds land in the worktree's dist and are served immediately.
                        worktree_volumes+="      - $worktree_dir:$wt_container_path"$'\n'
                        worktree_volumes+="      - $worktree_dir:/newspack-monorepo/$wt_host_path"$'\n'
                        if [[ "$branch_roots" != *" $safe_branch "* ]]; then
                            worktree_volumes+="$(branch_root_volumes "$safe_branch")"$'\n'
                            branch_roots+="$safe_branch "
                        fi
                    else
                        # ---- Standalone repos/ checkout: worktree of its own git repo. ----
                        repos_host_path=$(get_standalone_repo_host_path "$wt_repo")
                        if [[ -z "$repos_host_path" ]]; then
                            echo "Error: unknown project '$wt_repo' (not a monorepo plugin/theme, and no repos/plugins|themes/$wt_repo checkout)"
                            exit 1
                        fi
                        # Record the worktree for creation after arg parsing. add-repos
                        # (run then) owns the standalone-repo validation -- it errors if
                        # the checkout isn't its own git repo; here we only need
                        # repos_host_path to derive the container subdir (plugins vs themes).
                        wt_specs+=("repos|$wt_repo|$wt_branch|$NABSPATH/worktrees-repos/$wt_repo/$safe_branch")
                        # kind is "plugins" or "themes" (from repos/<kind>/<name>).
                        repos_kind="${repos_host_path#repos/}"
                        repos_kind="${repos_kind%%/*}"
                        worktree_dir="./worktrees-repos/$wt_repo/$safe_branch"
                        # Single override mount: shadow just this checkout's subpath under
                        # the whole-dir "./repos:/newspack-repos" mount, so this env serves
                        # the worktree at the canonical name while other envs keep the base
                        # checkout. No /newspack-monorepo mount -- repos/ plugins aren't pnpm
                        # workspace members; they build standalone via build-repos.sh.
                        worktree_volumes+="      - $worktree_dir:/newspack-repos/$repos_kind/$wt_repo"$'\n'
                    fi
                    shift 2
                    ;;
                --domain)
                    if [[ -z "$2" || "$2" == --* ]]; then
                        echo "Error: --domain requires a value"
                        exit 1
                    fi
                    domain="$2"
                    validate_domain "$domain"
                    shift 2
                    ;;
                --up)
                    auto_up=true
                    shift
                    ;;
                --isolated-db)
                    isolated_db=true
                    shift
                    ;;
                --ports)
                    ports_mode=true
                    shift
                    ;;
                *)
                    echo "Unknown option: $1"
                    exit 1
                    ;;
            esac
        done
        # All args validated -- now create the recorded worktrees. If a creation
        # fails mid-batch, roll back the ones made in this run (worktree dir +
        # registration only; branches are left alone) so we don't leave orphans.
        created_gitdirs=()
        created_wtdirs=()
        wt_rollback() {
            local i
            for i in "${!created_wtdirs[@]}"; do
                git -C "${created_gitdirs[$i]}" worktree remove --force "${created_wtdirs[$i]}" 2>/dev/null || rm -rf "${created_wtdirs[$i]}"
                git -C "${created_gitdirs[$i]}" worktree prune 2>/dev/null || true
            done
        }
        for spec in "${wt_specs[@]}"; do
            IFS='|' read -r wt_kind wt_a wt_b wt_c <<< "$spec"
            if [[ "$wt_kind" == "mono" ]]; then
                # spec: mono|<branch>|<abs_dir>
                [[ -d "$wt_b" ]] && continue  # pre-existing worktree; leave it.
                if ! "$NABSPATH/bin/worktree.sh" add "$wt_a"; then
                    wt_rollback
                    exit 1
                fi
                created_gitdirs+=("$NABSPATH")
                created_wtdirs+=("$wt_b")
            else
                # spec: repos|<repo>|<branch>|<abs_dir>
                [[ -d "$wt_c" ]] && continue  # pre-existing worktree; leave it.
                if ! "$NABSPATH/bin/worktree.sh" add-repos "$wt_a" "$wt_b"; then
                    wt_rollback
                    exit 1
                fi
                created_gitdirs+=("$NABSPATH/$(get_standalone_repo_host_path "$wt_a")")
                created_wtdirs+=("$wt_c")
            fi
        done
        # Picked after the worktrees (whose pnpm install can take minutes) and
        # just before the compose file that claims the slot is written, so two
        # concurrent creates are unlikely to pick the same one. If none is free,
        # remove the worktrees this run created.
        if ! slot=$(next_env_slot); then
            wt_rollback
            exit 1
        fi
        https_port=""
        if [[ "$ports_mode" == true ]]; then
            ip="127.0.0.1"
            https_port=$((ENV_PORT_BASE + slot))
            publish_lines="      - \"${ip}:${https_port}:${https_port}\""
            port_env_line="      - NEWSPACK_ENV_HTTPS_PORT=${https_port}
"
        else
            ip="127.0.0.${slot}"
            publish_lines="      - \"${ip}:80:80\"
      - \"${ip}:443:443\""
            port_env_line=""
        fi
        if [[ -z "$domain" ]]; then
            domain="${env_name}.test"
        fi
        compose_file="$NABSPATH/docker-compose.env-${env_name}.yml"
        container_name=$(echo "newspack_env_${env_name}" | tr '-' '_')
        db_name=$(db_name_for_env "$env_name")
        # Create isolated html directory.
        mkdir -p "$NABSPATH/envs/${env_name}/html"
        # Assemble the env-container YAML once. The isolated-db branch differs
        # only in (a) a prepended sidecar service block, (b) which DB service
        # the env depends on, and (c) a MYSQL_HOST override that points at the
        # sidecar. Building once means future edits to volumes / ports /
        # networks land in one place (R2 finding: heredoc duplication risks
        # silent drift -- the prior shape had MYSQL_HOST already asymmetric).
        db_service="db"
        mysql_host_line=""
        sidecar_block=""
        suffix_log=""
        if [[ "$isolated_db" == true ]]; then
            safe_name=$(env_safe_name "$env_name")
            sidecar_service="db_lowercase_${safe_name}"
            sidecar_container="newspack_db_lowercase_${safe_name}"
            db_service="${sidecar_service}"
            mysql_host_line="      - MYSQL_HOST=${sidecar_service}:3306
"
            # mariadb:11.8.6 is duplicated with docker-compose.yml's `db`
            # service tag intentionally (no shared variable in v1). If the
            # shared db's image tag is bumped, bump this one too so isolated
            # envs stay version-aligned with the rest of the workspace.
            #
            # The sidecar deliberately declares NO `networks:` key, so it joins
            # only Compose's implicit per-project `default` network. The env
            # service (below) is on both `default` and `newspack_envs`; the env
            # reaches the sidecar via `MYSQL_HOST=${sidecar_service}:3306` over
            # that shared `default` network. Keeping the sidecar off
            # `newspack_envs` is the isolation boundary -- but it means the env
            # service's `default` membership is load-bearing and must not be
            # removed.
            sidecar_block="  ${sidecar_service}:
    container_name: ${sidecar_container}
    image: mariadb:11.8.6
    volumes:
      - ./data/newspack-dev_mysql_lowercase_${safe_name}:/var/lib/mysql
      - ./config/mysql_lowercase.conf:/etc/mysql/conf.d/docker.cnf
    env_file:
      - default.env
      - .env
    # Use the stock mariadbd entrypoint instead of the shared db's
    # docker-db-start-and-autoupgrade.sh wrapper -- that script has -hdb
    # hardcoded and would never resolve against this service's name. Two
    # consequences accepted as known limitations: (1) no /var/log/mysql
    # ownership fix runs, but the sidecar doesn't bind-mount a host log dir
    # and the LCTN config disables slow-log, so nothing actually writes
    # there; (2) no mariadb-upgrade runs -- fresh data dirs don't need it;
    # if the image tag above is bumped, run mariadb-upgrade manually inside
    # the sidecar.
    command: [\"mariadbd\"]

"
            suffix_log=", isolated-db"
        fi
        cat > "$compose_file" <<YAML
services:
${sidecar_block}  env-${env_name}:
    container_name: ${container_name}
    platform: \${NEWSPACK_DOCKER_PLATFORM:-linux/arm64}
    depends_on:
      - ${db_service}
    image: newspack-dev:latest
    volumes:
      - ./logs/env-${env_name}/apache2:/var/log/apache2
      - ./logs/env-${env_name}/php:/var/log/php
      - ./bin:/var/scripts
      - .:/newspack-monorepo
      - ./plugins:/newspack-plugins
      - ./themes:/newspack-themes
      - ./repos:/newspack-repos
${worktree_volumes}      - ./envs/${env_name}/html:/var/www/html
      - ./manager-html:/var/www/manager-html
      - ./additional-sites-html:/var/www/additional-sites-html
      - ./snapshots:/snapshots
    ports:
${publish_lines}
    env_file:
      - default.env
      - .env
    environment:
      - HOST_PORT=80
${port_env_line}${mysql_host_line}      - MYSQL_DATABASE=${db_name}
      - WP_CACHE_KEY_SALT=env_${env_name}_
      - WP_DOMAIN=${domain}
      - APACHE_RUN_USER=\${USE_CUSTOM_APACHE_USER:-www-data}
      - WP_ENVIRONMENT_TYPE=local
    extra_hosts:
      - "host.docker.internal:host-gateway"
    ## Probes memcached -- see docker-compose.yml for the rationale. Kept in step
    ## with the healthcheck migration in env_up().
    healthcheck:
      test: ["CMD", "bash", "-c", "echo > /dev/tcp/127.0.0.1/11211"]
      interval: 30s
      timeout: 5s
      retries: 3
      start_period: 180s
    networks:
      default: {}
      newspack_envs:
        aliases:
          - ${domain}
networks:
  newspack_envs:
    external: true
YAML
        echo "Created $compose_file (db: $db_name, domain: $domain, ip: $ip${https_port:+, port: $https_port}${suffix_log})"
        # Check networking prerequisites (macOS only — Linux routes all 127.x.x.x by default).
        if [[ "$(uname)" == "Darwin" && "$ip" != "127.0.0.1" ]] && ! lo0_alias_exists "$ip"; then
            warn_if_manage_host_stale
            if command -v newspack-manage-host >/dev/null 2>&1; then
                sudo newspack-manage-host alias-add "$ip"
            else
                echo "Note: loopback alias for $ip is missing. Run 'n start' or: sudo ifconfig lo0 alias $ip"
            fi
        fi
        # Custom domains (not IP-based) need a /etc/hosts entry.
        if [[ "$domain" != "$ip" ]] && ! grep -q "[[:space:]]${domain}" /etc/hosts 2>/dev/null; then
            if command -v newspack-manage-host >/dev/null 2>&1 && [[ "$domain" == *.test || "$domain" == *.local ]]; then
                # Passwordless via the locked-down wrapper — works without a TTY.
                sudo newspack-manage-host host-add "$ip" "$domain" "$env_name"
            elif [ -t 0 ] && [ -t 1 ]; then
                read -p "Add $domain to /etc/hosts? (Y/n): " choice
                choice=$(echo "$choice" | tr '[:upper:]' '[:lower:]')
                if [[ "$choice" != "n" ]]; then
                    echo "$ip $domain # newspack-env:${env_name}" | sudo tee -a /etc/hosts > /dev/null
                fi
            else
                echo "Note: add hosts entry before browser access: sudo sh -c 'echo \"$ip $domain # newspack-env:${env_name}\" >> /etc/hosts'"
            fi
        fi
        # Start the environment immediately or prompt.
        if [[ "$auto_up" == true ]]; then
            exec "$NABSPATH/bin/env.sh" up "$env_name"
        elif [ -t 0 ] && [ -t 1 ]; then
            read -p "Start environment now? (Y/n): " choice
            choice=$(echo "$choice" | tr '[:upper:]' '[:lower:]')
            if [[ "$choice" != "n" ]]; then
                exec "$NABSPATH/bin/env.sh" up "$env_name"
            else
                echo "Run: n env up $env_name"
            fi
        else
            echo "Run: n env up $env_name"
        fi
        ;;
    up)
        env_name="$2"
        if [[ -z "$env_name" ]] || is_help_arg "$env_name"; then
            env_usage "$env_name" "Usage: n env up <name> [--build-worktrees] [--ports]" "       n env up --all [--build-worktrees] [--ports]" "" "  --ports  Convert the env to ports mode: HTTPS on 127.0.0.1:<10000+slot>, keeping its slot number. One-way; the URL gains the port." "  --build-worktrees  Build each worktree unit in the env (no install; ~40-70s per unit). --build is an alias."
        fi
        # --all: start all existing environments.
        if [[ "$env_name" == "--all" ]]; then
            shift 2
            pass_args=()
            while [[ $# -gt 0 ]]; do
                pass_args+=("$1"); shift
            done
            started=0
            failed=0
            for f in "$NABSPATH"/docker-compose.env-*.yml; do
                [[ -f "$f" ]] || continue
                name=$(basename "$f" | sed 's/docker-compose\.env-//' | sed 's/\.yml//')
                echo ""
                echo "=== Starting $name ==="
                if "$NABSPATH/bin/env.sh" up "$name" "${pass_args[@]}"; then
                    started=$((started + 1))
                else
                    failed=$((failed + 1))
                fi
            done
            echo ""
            echo "Done: $started started, $failed failed."
            exit 0
        fi
        validate_env_name "$env_name"
        shift 2
        auto_build=false
        convert_ports=false
        while [[ $# -gt 0 ]]; do
            case $1 in
                --build-worktrees|--build) auto_build=true; shift ;;
                --ports) convert_ports=true; shift ;;
                *) echo "Unknown option: $1"; exit 1 ;;
            esac
        done
        compose_file="$NABSPATH/docker-compose.env-${env_name}.yml"
        if [[ ! -f "$compose_file" ]]; then
            echo "Error: environment '$env_name' not found. Run: n env create $env_name ..."
            exit 1
        fi
        container_name=$(echo "newspack_env_${env_name}" | tr '-' '_')
        db_name=$(db_name_for_env "$env_name")
        domain=$(domain_for_env "$compose_file")
        ip=$(ip_for_env "$compose_file")
        # Detect isolated-db (sidecar) envs by the presence of a db_lowercase_* service.
        sidecar_service=$(sidecar_service_for_env "$compose_file")
        sidecar_container=""
        if [[ -n "$sidecar_service" ]]; then
            sidecar_container="newspack_${sidecar_service}"
        fi
        # --- Migration: add shared network + domain if missing ---
        if ! grep -q 'newspack_envs' "$compose_file"; then
            # Assign a .test domain if the env is IP-based.
            if [[ "$domain" == "$ip" || -z "$domain" ]]; then
                domain="${env_name}.test"
                # Update WP_DOMAIN in the compose file.
                sed -i '' "s|WP_DOMAIN=${ip}|WP_DOMAIN=${domain}|" "$compose_file" 2>/dev/null || \
                    sed -i "s|WP_DOMAIN=${ip}|WP_DOMAIN=${domain}|" "$compose_file"
            fi
            # Replace the old networks block. All existing env compose files end with:
            #     networks:
            #       - default
            # Remove those two trailing lines, then append the new config.
            # BSD head doesn't support -n -2, so use wc + awk.
            total=$(wc -l < "$compose_file")
            awk -v n="$((total - 2))" 'NR <= n' "$compose_file" > "${compose_file}.tmp" && mv "${compose_file}.tmp" "$compose_file"
            cat >> "$compose_file" <<MIGRATE
    networks:
      default: {}
      newspack_envs:
        aliases:
          - ${domain}
networks:
  newspack_envs:
    external: true
MIGRATE
            echo "Migrated $env_name: added shared network (domain: $domain)"
        fi
        # --- Migration: add the memcached healthcheck if missing ---
        # Compose files are generated once at create time, so envs predating the
        # healthcheck would never get it. Keep this block in step with the
        # healthcheck in the generated YAML above.
        if ! grep -q 'healthcheck:' "$compose_file"; then
            awk '
                { print }
                /^      - "host\.docker\.internal:host-gateway"$/ && !inserted {
                    print "    ## Probes memcached -- see docker-compose.yml for the rationale."
                    print "    healthcheck:"
                    print "      test: [\"CMD\", \"bash\", \"-c\", \"echo > /dev/tcp/127.0.0.1/11211\"]"
                    print "      interval: 30s"
                    print "      timeout: 5s"
                    print "      retries: 3"
                    print "      start_period: 180s"
                    inserted = 1
                }
            ' "$compose_file" > "${compose_file}.tmp" && mv "${compose_file}.tmp" "$compose_file"
            # awk's insertion flag is invisible to the shell, so re-read the file:
            # a compose file without the anchor line passes through unchanged, and
            # reporting a migration that did not happen would send whoever debugs
            # a stale env looking in the wrong place.
            if grep -q 'healthcheck:' "$compose_file"; then
                echo "Migrated $env_name: added memcached healthcheck"
            else
                echo "Warning: could not add the memcached healthcheck to $compose_file (no extra_hosts anchor). Recreate the env to pick it up." >&2
            fi
        fi
        # --- Migration: add WP_ENVIRONMENT_TYPE if missing (same reason as above) ---
        if ! grep -q 'WP_ENVIRONMENT_TYPE=' "$compose_file"; then
            awk '{ print } /^      - APACHE_RUN_USER=/ { print "      - WP_ENVIRONMENT_TYPE=local" }' "$compose_file" > "${compose_file}.tmp" && mv "${compose_file}.tmp" "$compose_file"
            grep -q 'WP_ENVIRONMENT_TYPE=' "$compose_file" && echo "Migrated $env_name: added WP_ENVIRONMENT_TYPE=local" || echo "Warning: could not add WP_ENVIRONMENT_TYPE to $compose_file. Recreate the env to pick it up." >&2
        fi
        # --- Migration: read the platform from NEWSPACK_DOCKER_PLATFORM (same reason as above) ---
        # Older envs pin linux/arm64, which no longer matches an image rebuilt for
        # another platform. Only the exact generated line is rewritten, so a
        # hand-edited platform is left alone.
        if grep -qx '    platform: linux/arm64' "$compose_file"; then
            awk '{ if ($0 == "    platform: linux/arm64") print "    platform: ${NEWSPACK_DOCKER_PLATFORM:-linux/arm64}"; else print }' "$compose_file" > "${compose_file}.tmp" && mv "${compose_file}.tmp" "$compose_file"
            echo "Migrated $env_name: platform now follows NEWSPACK_DOCKER_PLATFORM"
        fi
        # --- Conversion to ports mode (--ports), one-way ---
        # Keeps the env's slot: 127.0.0.58 becomes 127.0.0.1:10058.
        if [[ "$convert_ports" == true && -z "$(env_https_port_for "$compose_file")" ]]; then
            # WordPress multisite does not support a site URL with a port, so
            # a converted multisite env could not be reached.
            if grep -Eq "define\( *'MULTISITE', *true *\)" "$NABSPATH/envs/${env_name}/html/wp-config.php" 2>/dev/null; then
                echo "Error: $env_name is a multisite install, and WordPress multisite does not support a port in the site URL. --ports cannot convert it." >&2
                exit 1
            fi
            # A per-IP env on a browser-blocked slot gets a new slot instead of
            # keeping its own, which would land it on a port browsers refuse.
            if [[ "$ip" =~ ^127\.0\.0\.([0-9]+)$ && "${BASH_REMATCH[1]}" -ge 2 ]] && ! env_slot_browser_blocked "${BASH_REMATCH[1]}"; then
                slot="${BASH_REMATCH[1]}"
            else
                slot=$(next_env_slot) || exit 1
            fi
            if ! env_compose_to_ports "$compose_file" "$((ENV_PORT_BASE + slot))"; then
                echo "Error: could not convert $compose_file to ports mode: its ports: block is not the generated shape, so it was left unchanged. Recreate the env with --ports." >&2
                exit 1
            fi
            echo "Converted $env_name to ports mode: https port $((ENV_PORT_BASE + slot)) on 127.0.0.1"
            ip=$(ip_for_env "$compose_file")
        fi
        https_port=$(env_https_port_for "$compose_file")
        # Re-read domain after potential migration.
        domain=$(domain_for_env "$compose_file")
        site_url=$(env_site_url "$domain" "$https_port")
        # A converted env's hosts line still points at its old loopback IP, and
        # the add below skips a domain that is already listed, so remove it here.
        # Failing loudly beats reporting "ready" for a URL that cannot connect.
        if [[ -n "$https_port" && -n "$domain" ]]; then
            hosts_ip=$(awk -v d="$domain" '$1 !~ /^#/ && $2 == d { print $1; exit }' /etc/hosts 2>/dev/null)
            if [[ -n "$hosts_ip" && "$hosts_ip" != "$ip" ]]; then
                if env_hosts_remove "$domain"; then
                    echo "Removed stale /etc/hosts entry: $hosts_ip $domain"
                else
                    echo "Error: /etc/hosts maps $domain to $hosts_ip, but ports mode publishes on $ip." >&2
                    echo "Change that line to '$ip $domain', then re-run 'n env up $env_name'." >&2
                    exit 1
                fi
            fi
        fi
        # Ensure loopback alias exists (macOS only — Linux routes all 127.x.x.x by default).
        if [[ "$(uname)" == "Darwin" && -n "$ip" && "$ip" != "127.0.0.1" ]] && ! lo0_alias_exists "$ip"; then
            if command -v newspack-manage-host >/dev/null 2>&1; then
                sudo newspack-manage-host alias-add "$ip"
            else
                echo "Error: loopback alias for $ip is not set up."
                echo "Run 'n start' to set up networking, or manually: sudo ifconfig lo0 alias $ip"
                exit 1
            fi
        fi
        # Custom domains (not IP-based) need a /etc/hosts entry.
        if [[ -n "$domain" && "$domain" != "$ip" ]] && ! grep -q "[[:space:]]${domain}" /etc/hosts 2>/dev/null; then
            if command -v newspack-manage-host >/dev/null 2>&1 && [[ "$domain" == *.test || "$domain" == *.local ]]; then
                # Passwordless via the locked-down wrapper — works without a TTY.
                sudo newspack-manage-host host-add "$ip" "$domain" "$env_name"
                echo "Added $domain to /etc/hosts"
            elif [ -t 0 ] && [ -t 1 ]; then
                echo "Adding $domain to /etc/hosts (requires sudo)..."
                echo "$ip $domain # newspack-env:${env_name}" | sudo tee -a /etc/hosts > /dev/null
                echo "Added $domain to /etc/hosts"
            else
                echo "Warning: $domain not in /etc/hosts. Browser access won't work until added."
                echo "Run: sudo sh -c 'echo \"$ip $domain # newspack-env:${env_name}\" >> /etc/hosts'"
            fi
        fi
        # Source env files for DB credentials.
        set -a
        source "$NABSPATH/default.env"
        [[ -f "$NABSPATH/.env" ]] && source "$NABSPATH/.env"
        set +a
        # Ensure DB is running and create the environment database.
        if [[ -n "$sidecar_service" ]]; then
            echo "Starting isolated-db sidecar ($sidecar_service)..."
            docker compose -f "$NABSPATH/docker-compose.yml" -f "$compose_file" up -d "$sidecar_service"
            # Wait for sidecar to accept connections.
            ready=false
            for i in $(seq 1 60); do
                if docker compose -f "$NABSPATH/docker-compose.yml" -f "$compose_file" \
                    exec -T "$sidecar_service" \
                    mariadb -h localhost -u root -p"${MYSQL_ROOT_PASSWORD}" -e "SELECT 1" \
                    >/dev/null 2>&1; then
                    ready=true; break
                fi
                sleep 1
            done
            if [[ "$ready" != "true" ]]; then
                echo "Error: $sidecar_service did not become ready within 60s" >&2
                exit 1
            fi
            # Verify LCTN=1 (guards against silent config-mount drift).
            lctn=$(docker compose -f "$NABSPATH/docker-compose.yml" -f "$compose_file" \
                exec -T "$sidecar_service" \
                mariadb -h localhost -u root -p"${MYSQL_ROOT_PASSWORD}" -N -B \
                -e "SELECT @@lower_case_table_names" 2>/dev/null | tr -d '\r')
            if [[ "$lctn" != "1" ]]; then
                echo "Error: $sidecar_service reports lower_case_table_names=$lctn (expected 1)" >&2
                echo "Check that config/mysql_lowercase.conf is mounted correctly." >&2
                echo "If the data dir was previously initialized with LCTN=2, the only fix is 'n env destroy $env_name' then re-create (LCTN is locked at data-dir init)." >&2
                exit 1
            fi
            echo "Creating database $db_name on $sidecar_service..."
            docker compose -f "$NABSPATH/docker-compose.yml" -f "$compose_file" \
                exec -T "$sidecar_service" \
                mariadb -h localhost -u root -p"${MYSQL_ROOT_PASSWORD}" \
                -e "CREATE DATABASE IF NOT EXISTS \`${db_name}\`; GRANT ALL PRIVILEGES ON \`${db_name}\`.* TO '${MYSQL_USER}'@'%'; FLUSH PRIVILEGES;"
        else
            docker compose -f "$NABSPATH/docker-compose.yml" up -d db
            echo "Creating database $db_name..."
            docker compose -f "$NABSPATH/docker-compose.yml" exec -T db \
                mariadb -h localhost -u root -p"${MYSQL_ROOT_PASSWORD}" \
                -e "CREATE DATABASE IF NOT EXISTS \`${db_name}\`; GRANT ALL PRIVILEGES ON \`${db_name}\`.* TO '${MYSQL_USER}'@'%'; FLUSH PRIVILEGES;"
        fi
        # Start the env container.
        if ! docker compose -f "$NABSPATH/docker-compose.yml" -f "$compose_file" up -d "env-${env_name}"; then
            echo "Error: failed to start container"
            exit 1
        fi
        # Generate SSL certificate. Prefer host mkcert (host-trusted CA); fall back to
        # the container's self-signed cert. Three trust states (see SSL-trust spec):
        echo "Setting up SSL for $domain..."
        certs_dir="$NABSPATH/envs/${env_name}/certs"
        mkdir -p "$certs_dir"
        if ssl_host_mkcert_present; then
            if ! ssl_host_ca_trusted; then
                echo "[env] warning: host mkcert is installed but its CA is not trusted —" >&2
                echo "[env]          https://${domain} will be rejected by browsers until you" >&2
                echo "[env]          run ./bin/setup-networking.sh (installs + trusts the CA)," >&2
                echo "[env]          then re-run 'n env up ${env_name}'." >&2
            fi
            # Regenerate if absent OR not chained to the current host CA (stale/container cert).
            if [[ ! -f "$certs_dir/${domain}.pem" ]] || ! ssl_cert_is_host_trusted "$certs_dir/${domain}.pem"; then
                rm -f "$certs_dir/${domain}.pem" "$certs_dir/${domain}-key.pem"
                (cd "$certs_dir" && mkcert "$domain" 2>/dev/null)
            fi
        else
            echo "[env] warning: host mkcert not found — https://${domain} will be untrusted." >&2
            echo "[env]          Run ./bin/setup-networking.sh (or: brew install mkcert && mkcert -install)," >&2
            echo "[env]          then re-run 'n env up ${env_name}' to regenerate a trusted cert." >&2
        fi
        if [[ -f "$certs_dir/${domain}.pem" ]]; then
            docker cp "$certs_dir/${domain}.pem" "$container_name":/etc/ssl/certs/${domain}.pem
            docker cp "$certs_dir/${domain}-key.pem" "$container_name":/etc/ssl/certs/${domain}-key.pem
        else
            # Fallback to container-side mkcert (untrusted CA, but functional).
            docker exec "$container_name" /usr/local/bin/ssl "$domain" 2>/dev/null
        fi
        # Update Apache config: replace any ServerName, ServerAdmin, and cert paths with the env domain.
        docker exec "$container_name" bash -c "sed -i \
            -e 's|ServerName .*|ServerName $domain|' \
            -e 's|ServerAdmin .*|ServerAdmin webmaster@$domain|' \
            -e 's|SSLCertificateFile .*|SSLCertificateFile /etc/ssl/certs/${domain}.pem|' \
            -e 's|SSLCertificateKeyFile .*|SSLCertificateKeyFile /etc/ssl/certs/${domain}-key.pem|' \
            /etc/apache2/sites-available/000-default.conf"
        # Ports mode: the site URL carries the published port, and other envs
        # reach this one at that URL over newspack_envs, so Apache must answer
        # TLS on it inside the container too, not only on 443.
        if [[ -n "$https_port" ]]; then
            docker exec "$container_name" bash -c "grep -qx 'Listen ${https_port}' /etc/apache2/ports.conf || echo 'Listen ${https_port}' >> /etc/apache2/ports.conf; \
                sed -i 's|^<VirtualHost \*:443>|<VirtualHost *:443 *:${https_port}>|' /etc/apache2/sites-available/000-default.conf"
        fi
        # Provision Composer vendor/ for the migrated monorepo plugins and themes,
        # so plugin activation doesn't fatal on a missing vendor/autoload.php (the
        # foundation-smoke failure mode). Idempotent; skips projects whose vendor/
        # is already present. On failure it warns (actionably) rather than tearing
        # down an otherwise-usable env.
        #
        # Ahead of the WP-CLI calls below deliberately: every one of them boots
        # WordPress and loads the active plugins, so on an env whose database
        # already has a Newspack plugin active while its mounted vendor/ is missing,
        # they fatal before provisioning would have run. That repairs itself on a
        # second `n env up`, but only because the failures here are non-fatal --
        # running first repairs such an env in one pass. This step needs no
        # database, so nothing is lost by doing it earlier.
        docker exec "$container_name" bash /var/scripts/ensure-vendor.sh || \
            echo "Warning: vendor provisioning reported errors (see above); affected plugins may fatal on activation. Try 'n ci-build all'."

        # Auto-install WordPress if not already installed.
        echo "Waiting for WordPress setup..."
        for i in $(seq 1 20); do
            if docker exec "$container_name" test -f /var/www/html/wp-config.php 2>/dev/null; then
                if [[ -n "$https_port" ]]; then
                    # init-wp.sh is still editing wp-config.php until its last
                    # write, JETPACK_DOCKER_ENV, lands. Setting NEWSPACK_URL
                    # earlier races those edits, and installing earlier can store
                    # the portless URL init-wp.sh writes.
                    if ! docker exec "$container_name" grep -q JETPACK_DOCKER_ENV /var/www/html/wp-config.php 2>/dev/null; then
                        sleep 3
                        continue
                    fi
                    set_ports_newspack_url "$container_name" "$site_url"
                fi
                # Check if core tables exist (wp core is-installed returns true even without them).
                if docker exec "$container_name" wp --allow-root db query "SELECT 1 FROM wp_options LIMIT 1" 2>/dev/null | grep -q 1; then
                    echo "WordPress already installed."
                    # Update site URL if domain changed (e.g., migration from IP to .test).
                    # Read the stored row, not `wp option get`: wp-config.php defines
                    # WP_SITEURL from NEWSPACK_URL, which overrides the option, so the
                    # option reads back the constant and can disagree with what is
                    # stored. Comparing the row means a row that already holds the
                    # port is left alone. It does not stop a portless row from being
                    # stored in the first place; the NEWSPACK_URL update before the
                    # install is what does that.
                    db_prefix=$(docker exec "$container_name" wp --allow-root db prefix 2>/dev/null)
                    current_url=$(docker exec "$container_name" wp --allow-root db query \
                        "SELECT option_value FROM ${db_prefix}options WHERE option_name = 'siteurl'" --skip-column-names 2>/dev/null)
                    if [[ -z "$db_prefix" || -z "$current_url" ]]; then
                        echo "Warning: could not read the stored siteurl, so stored URLs were not checked against $site_url. Re-run 'n env up $env_name' once the database is readable; it rewrites them then. (A plain wp search-replace can double a port already in the content.)" >&2
                    elif [[ "$current_url" != "$site_url" ]]; then
                        # Anchored (env_url_regex): the new URL can extend the old
                        # one, and a plain replace would double a port already
                        # present anywhere in the content.
                        docker exec "$container_name" wp --allow-root search-replace "$(env_url_regex "$current_url")" "$site_url" \
                            --regex --regex-delimiter='#' --skip-columns=guid --quiet 2>/dev/null
                        docker exec "$container_name" wp --allow-root cache flush 2>/dev/null
                        echo "Updated site URL: $current_url -> $site_url"
                    fi
                    break
                fi
                echo "Installing WordPress..."
                docker exec "$container_name" wp --allow-root cache flush 2>/dev/null
                docker exec "$container_name" wp --allow-root core install \
                    --url="$site_url" \
                    --title="${WP_TITLE:-Newspack}" \
                    --admin_user="${WP_ADMIN_USER:-admin}" \
                    --admin_password="${WP_ADMIN_PASSWORD:-password}" \
                    --admin_email="${WP_ADMIN_EMAIL:-wordpress@example.com}" \
                    --skip-email
                # Activate newspack-theme so a fresh env starts on the Newspack
                # theme rather than WordPress's default. link-repos.sh symlinks
                # the theme into wp-content/themes at container startup, so it's
                # available by now. `n setup` does this too, but envs brought up
                # with just `n env up` skip that, so it has to happen here.
                docker exec "$container_name" wp --allow-root theme activate newspack-theme 2>/dev/null \
                    || echo "Warning: could not activate newspack-theme (is it built/symlinked?)."
                break
            fi
            sleep 3
        done
        if ! docker exec "$container_name" wp --allow-root core is-installed 2>/dev/null; then
            echo "Warning: WordPress may not be fully installed. Run 'n env up $env_name' to retry."
        elif docker exec "$container_name" test -f /var/www/html/wp-config.php 2>/dev/null; then
            # Ensure pretty permalinks work. A fresh isolated env installs with WP's
            # default (plain) permalink structure, so the .htaccess rewrite block stays
            # empty — and a later `wp rewrite flush --hard` with an empty structure
            # rewrites .htaccess down to a bare "# BEGIN/END WordPress" marker, 404-ing
            # every pretty permalink. Set a structure and flush --hard so the rewrite
            # rules are written out, then hand the file back to the Apache user so WP can
            # keep it updated. The main-site path does this via site-setup.sh; envs skip
            # that and install WordPress directly, so it has to happen here too.
            run_user="${USE_CUSTOM_APACHE_USER:-www-data}"
            docker exec "$container_name" wp --allow-root rewrite structure '/%year%/%monthnum%/%day%/%postname%/' --hard >/dev/null 2>&1
            docker exec "$container_name" wp --allow-root rewrite flush --hard >/dev/null 2>&1
            docker exec "$container_name" chown "$run_user":"$run_user" /var/www/html/.htaccess 2>/dev/null || true
        fi
        # Provision Composer vendor/ for the migrated monorepo plugins, so a
        # later `n setup` / plugin activation doesn't fatal on a missing
        # vendor/autoload.php (the foundation-smoke failure mode). Idempotent;
        # skips plugins whose vendor/ is already present. On failure it warns
        # (actionably) rather than tearing down an otherwise-usable env.
        docker exec "$container_name" bash /var/scripts/ensure-vendor.sh || \
            echo "Warning: vendor provisioning reported errors (see above); affected plugins may fatal on activation. Try 'n ci-build all'."
        # Warn (don't fail) if the newspack theme isn't built. Its style.css is a
        # gitignored build artifact; activating an unbuilt theme (e.g. via
        # `n setup`) fatals the whole site with "stylesheet is missing". The JS/SCSS
        # build is slow and is `n ci-build all`'s job, not env-up's — so surface
        # this early and actionably. --build-worktrees builds it below, so the
        # warning would only mislead there.
        if [[ "$auto_build" != true ]] \
           && docker exec "$container_name" test -d /newspack-themes/newspack-theme \
           && ! docker exec "$container_name" test -f /newspack-themes/newspack-theme/newspack-theme/style.css; then
            echo "Warning: newspack-theme is not built (style.css missing). Activating it (e.g. 'n setup') will fatal the site — run 'n env up $env_name --build-worktrees' or 'n ci-build all' first."
        fi
        # Reload Apache to pick up SSL config (it's running by now).
        docker exec "$container_name" apachectl graceful 2>/dev/null
        if [[ "$auto_build" == true ]]; then
            build_env_worktrees "$container_name" "$compose_file" || exit 1
        fi
        echo "Environment '$env_name' is ready at ${site_url}/"
        ;;
    down)
        env_name="$2"
        if [[ -z "$env_name" ]] || is_help_arg "$env_name"; then
            env_usage "$env_name" "Usage: n env down <name>"
        fi
        reject_extra_args "$@"
        validate_env_name "$env_name"
        container_name=$(echo "newspack_env_${env_name}" | tr '-' '_')
        compose_file="$NABSPATH/docker-compose.env-${env_name}.yml"
        docker stop "$container_name" 2>/dev/null
        docker rm "$container_name" 2>/dev/null
        if [[ -f "$compose_file" ]]; then
            sidecar_service=$(sidecar_service_for_env "$compose_file")
            if [[ -n "$sidecar_service" ]]; then
                docker stop "newspack_${sidecar_service}" 2>/dev/null
                docker rm "newspack_${sidecar_service}" 2>/dev/null
            fi
        fi
        ;;
    destroy)
        env_name="$2"
        if [[ -z "$env_name" ]] || is_help_arg "$env_name"; then
            env_usage "$env_name" "Usage: n env destroy <name>"
        fi
        reject_extra_args "$@"
        validate_env_name "$env_name"
        compose_file="$NABSPATH/docker-compose.env-${env_name}.yml"
        container_name=$(echo "newspack_env_${env_name}" | tr '-' '_')
        db_name=$(db_name_for_env "$env_name")
        test_db_name=$(test_db_name_for_env "$env_name")
        # Read domain, IP, worktrees, and sidecar before removing compose file.
        domain=""
        ip=""
        # Read worktree entries ("<repo>|<branch>|<kind>") before removing the
        # compose file. Each entry drives one worktree.sh remove/remove-repos.
        worktree_entries=()
        sidecar_service=""
        sidecar_container=""
        if [[ -f "$compose_file" ]]; then
            domain=$(domain_for_env "$compose_file")
            ip=$(ip_for_env "$compose_file")
            while IFS= read -r entry; do
                worktree_entries+=("$entry")
            done < <(each_worktree_in_env "$compose_file")
            sidecar_service=$(sidecar_service_for_env "$compose_file")
            if [[ -n "$sidecar_service" ]]; then
                sidecar_container="newspack_${sidecar_service}"
            fi
        fi
        docker stop "$container_name" 2>/dev/null
        docker rm "$container_name" 2>/dev/null
        # Drop the environment databases via docker compose (avoids hardcoding container name).
        # The test database only exists if `n test-php` ever ran in this env, hence IF EXISTS.
        set -a
        source "$NABSPATH/default.env"
        [[ -f "$NABSPATH/.env" ]] && source "$NABSPATH/.env"
        set +a
        if [[ -n "$sidecar_service" && -n "$sidecar_container" ]]; then
            docker stop "$sidecar_container" 2>/dev/null
            docker rm "$sidecar_container" 2>/dev/null
            # Both databases live inside the sidecar, so removing the container
            # takes them with it. Its data dir is removed below.
            echo "Stopped isolated-db sidecar $sidecar_container"
        else
            docker compose -f "$NABSPATH/docker-compose.yml" up -d db 2>/dev/null
            docker compose -f "$NABSPATH/docker-compose.yml" exec -T db \
                mariadb -h localhost -u root -p"${MYSQL_ROOT_PASSWORD}" \
                -e "DROP DATABASE IF EXISTS \`${db_name}\`; DROP DATABASE IF EXISTS \`${test_db_name}\`" 2>/dev/null
            echo "Dropped databases $db_name, $test_db_name"
        fi
        # Remove env html and certs directories.
        if [[ -d "$NABSPATH/envs/${env_name}" ]]; then
            rm -rf "$NABSPATH/envs/${env_name}"
            echo "Removed envs/${env_name}/"
        fi
        # Remove log directories.
        if [[ -d "$NABSPATH/logs/env-${env_name}" ]]; then
            rm -rf "$NABSPATH/logs/env-${env_name}"
            echo "Removed logs/env-${env_name}/"
        fi
        # Remove isolated-db sidecar's data dir if this was an --isolated-db env.
        # The sidecar bind-mounts no host log dir (the LCTN config disables the
        # slow-log and nothing writes to /var/log/mysql), so there is no
        # logs/db-lowercase-<env> to clean up.
        if [[ -n "$sidecar_service" ]]; then
            safe="${sidecar_service#db_lowercase_}"
            if [[ -d "$NABSPATH/data/newspack-dev_mysql_lowercase_${safe}" ]]; then
                rm -rf "$NABSPATH/data/newspack-dev_mysql_lowercase_${safe}"
                echo "Removed data/newspack-dev_mysql_lowercase_${safe}/"
            fi
        fi
        # Remove /etc/hosts entries for this env. Prefer marker-based removal
        # (robust if the domain changed mid-life); fall back to the current domain.
        removed_any=false
        # env_name may contain dots (e.g. foo.bar); escape them so the marker
        # grep treats them literally rather than as BRE any-char wildcards.
        escaped_env_name="${env_name//./\\.}"
        if grep -q "${NEWSPACK_HOSTS_MARKER}${escaped_env_name}$" /etc/hosts 2>/dev/null; then
            while IFS= read -r marked_domain; do
                [ -n "$marked_domain" ] || continue
                if env_hosts_remove "$marked_domain"; then removed_any=true; fi
            done < <(grep "${NEWSPACK_HOSTS_MARKER}${escaped_env_name}$" /etc/hosts 2>/dev/null | awk '{print $2}')
        fi
        if [[ "$removed_any" == false && -n "$domain" && "$domain" != "$ip" ]] \
            && grep -q "[[:space:]]${domain}" /etc/hosts 2>/dev/null; then
            if env_hosts_remove "$domain"; then removed_any=true; fi
        fi
        if [[ "$removed_any" == true ]]; then
            echo "Removed /etc/hosts entries for env '$env_name'"
        elif [[ -n "$domain" && "$domain" != "$ip" ]] && grep -q "[[:space:]]${domain}" /etc/hosts 2>/dev/null; then
            echo "Warning: /etc/hosts entry for $domain may remain (no privileged removal ran)."
            echo "Remove it with: sudo newspack-manage-host host-remove $domain"
        fi
        # Remove compose file before worktrees so worktree.sh doesn't see them as env-bound.
        rm -f "$compose_file"
        # Remove worktrees that were mounted by this environment. The branch
        # here is the mount-derived (safe) form from parse_worktree_mount —
        # the stable filesystem identifier, not the live git branch. This is
        # deliberate: if the worktree was retargeted to a different branch
        # via `git checkout` after env creation, we still want destroy to
        # remove the worktree directory the env was bound to, not whatever
        # branch is currently checked out there.
        #
        # For monorepo worktrees we DECOUPLE dir-lookup from branch-delete:
        # pass the safe form to worktree.sh remove so the dir it locates
        # (worktrees/<safe>) is always the one the env was bound to — even if
        # the worktree was retargeted to another branch, it is never orphaned.
        # Then separately delete the real branch (resolved before removal, while
        # the dir still exists to read it), since the mount-derived safe form
        # (e.g. feat-foo) won't match the real branch (feat/foo) in worktree.sh's
        # own `git branch -D`, which would otherwise leave feat/foo dangling.
        # Standalone (repos) worktrees keep the branch by design, so they pass
        # the safe form unchanged.
        for entry in "${worktree_entries[@]}"; do
            IFS='|' read -r wt_repo wt_branch wt_kind <<< "$entry"
            if [[ "$wt_kind" == "repos" ]]; then
                # Standalone repos/ worktrees keep their (long-lived) branch.
                "$NABSPATH/bin/worktree.sh" remove-repos --yes "$wt_repo" "$wt_branch"
            else
                # Remove the worktree DIR by its safe form (the identifier the env
                # was bound to -- stable even if someone `git checkout`ed a
                # different branch inside it), then delete the REAL branch
                # separately: worktree.sh's own `git branch -D <safe>` no-ops
                # against a slash-named branch (feat/foo vs feat-foo), which
                # previously left the local ref dangling across create/destroy.
                real_branch=$(resolve_unsanitized_branch "$wt_branch" "")
                "$NABSPATH/bin/worktree.sh" remove --yes "$wt_repo" "$wt_branch"
                if [[ -n "$real_branch" && "$real_branch" != "$wt_branch" ]]; then
                    git -C "$NABSPATH" branch -D "$real_branch" 2>/dev/null && echo "Deleted branch $real_branch"
                fi
            fi
        done
        echo "Destroyed environment '$env_name'"
        ;;
    list)
        if is_help_arg "$2"; then
            echo "Usage: n env list [--porcelain]"
            exit 0
        fi
        porcelain=false
        if [[ "$2" == "--porcelain" ]]; then
            porcelain=true
        fi
        [[ "$porcelain" == false ]] && echo "Environments:"
        for f in "$NABSPATH"/docker-compose.env-*.yml; do
            [[ -f "$f" ]] || continue
            name=$(basename "$f" | sed 's/docker-compose\.env-//' | sed 's/\.yml//')
            container_name=$(echo "newspack_env_${name}" | tr '-' '_')
            domain=$(domain_for_env "$f")
            site_url=$(env_site_url "$domain" "$(env_https_port_for "$f")")
            isolated_marker=""
            db_kind="shared"
            if [[ -n "$(sidecar_service_for_env "$f")" ]]; then
                isolated_marker=" [isolated-db]"
                db_kind="isolated"
            fi
            if status=$(docker inspect -f '{{.State.Status}}' "$container_name" 2>/dev/null); then
                :
            else
                status="stopped"
            fi
            # Collect worktrees as repo:branch pairs. each_worktree_in_env
            # yields the mount-derived safe branch; resolve_unsanitized_branch
            # recovers the friendly display form (e.g., feat/foo) for monorepo
            # worktrees while leaving filesystem-operation paths to the safe form.
            worktrees=""
            worktree_lines=()
            while IFS='|' read -r repo safe_branch kind; do
                [[ "$kind" == "repos" ]] && repos_repo="$repo" || repos_repo=""
                branch=$(resolve_unsanitized_branch "$safe_branch" "$repos_repo")
                label=$([[ "$kind" == "repos" ]] && echo " [repos]" || echo "")
                worktree_lines+=("${repo}|${branch}|${label}")
                [[ -n "$worktrees" ]] && worktrees="${worktrees},"
                worktrees="${worktrees}${repo}:${branch}"
            done < <(each_worktree_in_env "$f")
            if [[ "$porcelain" == true ]]; then
                printf '%s\t%s\t%s/\t%s\t%s\n' "$name" "$status" "$site_url" "$worktrees" "$db_kind"
            else
                echo "  $name ($status) ${site_url}/${isolated_marker}"
                for wl in "${worktree_lines[@]}"; do
                    IFS='|' read -r nm br lbl <<< "$wl"
                    echo "    └ $nm ($br)$lbl"
                done
            fi
        done
        ;;
    cleanup)
        shift
        cleanup_all=false
        cleanup_yes=false
        while [[ $# -gt 0 ]]; do
            case $1 in
                --all) cleanup_all=true; shift ;;
                --yes) cleanup_yes=true; shift ;;
                -h|--help) echo "Usage: n env cleanup [--all] [--yes]"; exit 0 ;;
                *) echo "Usage: n env cleanup [--all] [--yes]"; exit 1 ;;
            esac
        done
        envs=()
        for f in "$NABSPATH"/docker-compose.env-*.yml; do
            [[ -f "$f" ]] || continue
            name=$(basename "$f" | sed 's/docker-compose\.env-//' | sed 's/\.yml//')
            envs+=("$name")
        done
        if [[ ${#envs[@]} -eq 0 ]]; then
            echo "No environments to clean up."
            exit 0
        fi
        # --all: skip interactive selection (select all for removal).
        # --yes: skip final confirmation prompt.
        if [[ "$cleanup_all" != true ]]; then
            if ! [ -t 0 ] || ! [ -t 1 ]; then
                echo "Interactive mode requires a terminal. Use --all --yes for non-interactive cleanup."
                exit 1
            fi
            # Interactive toggle loop.
            keep_flags=()
            for i in "${!envs[@]}"; do keep_flags[$i]=false; done
            while true; do
                echo ""
                echo "Environments (marked for REMOVAL unless toggled):"
                for i in "${!envs[@]}"; do
                    name="${envs[$i]}"
                    container_name=$(echo "newspack_env_${name}" | tr '-' '_')
                    domain=$(domain_for_env "$NABSPATH/docker-compose.env-${name}.yml")
                    site_url=$(env_site_url "$domain" "$(env_https_port_for "$NABSPATH/docker-compose.env-${name}.yml")")
                    status="stopped"
                    docker inspect -f '{{.State.Status}}' "$container_name" >/dev/null 2>&1 && \
                        status=$(docker inspect -f '{{.State.Status}}' "$container_name" 2>/dev/null)
                    if [[ "${keep_flags[$i]}" == true ]]; then
                        echo "  $((i+1)). [KEEP]    $name ($status) ${site_url}/"
                    else
                        echo "  $((i+1)). [REMOVE]  $name ($status) ${site_url}/"
                    fi
                done
                echo ""
                echo "Enter a number to toggle, 'a' to select all for removal, or 'delete' to proceed:"
                read -p "> " choice
                if [[ "$choice" == "delete" ]]; then
                    break
                elif [[ "$choice" == "a" ]]; then
                    for i in "${!envs[@]}"; do keep_flags[$i]=false; done
                elif [[ "$choice" =~ ^[0-9]+$ ]] && [[ "$choice" -ge 1 && "$choice" -le ${#envs[@]} ]]; then
                    idx=$((choice-1))
                    if [[ "${keep_flags[$idx]}" == true ]]; then
                        keep_flags[$idx]=false
                    else
                        keep_flags[$idx]=true
                    fi
                fi
            done
            to_remove=()
            for i in "${!envs[@]}"; do
                [[ "${keep_flags[$i]}" != true ]] && to_remove+=("${envs[$i]}")
            done
        else
            to_remove=("${envs[@]}")
        fi
        if [[ ${#to_remove[@]} -eq 0 ]]; then
            echo "Nothing to remove."
            exit 0
        fi
        echo "Will destroy: ${to_remove[*]}"
        if [[ "$cleanup_yes" != true ]]; then
            read -p "Confirm? (y/N): " confirm
            if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
                echo "Aborted."
                exit 0
            fi
        fi
        for name in "${to_remove[@]}"; do
            echo ""
            echo "--- Destroying $name ---"
            "$NABSPATH/bin/env.sh" destroy "$name"
        done
        # Sweep stale /etc/hosts entries left by past envs.
        live_names=""; live_domains=""
        for f in "$NABSPATH"/docker-compose.env-*.yml; do
            [[ -f "$f" ]] || continue
            name=$(basename "$f" | sed 's/docker-compose\.env-//' | sed 's/\.yml//')
            live_names="$live_names $name"
            ld=$(domain_for_env "$f")
            [[ -n "$ld" ]] && live_domains="$live_domains $ld"
        done
        marked_orphans=(); legacy_candidates=()
        while read -r kind dom; do
            if [[ "$kind" == "marked-orphan" ]]; then marked_orphans+=("$dom"); fi
            if [[ "$kind" == "legacy-candidate" ]]; then legacy_candidates+=("$dom"); fi
        done < <(env_hosts_classify /etc/hosts "$live_names" "$live_domains")
        # Marked orphans are unambiguously dead Newspack envs — remove automatically.
        if [[ ${#marked_orphans[@]} -gt 0 ]]; then
            for dom in "${marked_orphans[@]}"; do
                if env_hosts_remove "$dom"; then
                    echo "Removed stale /etc/hosts entry $dom (orphaned env)"
                else
                    echo "Warning: could not remove stale entry $dom (no privileged removal ran)."
                fi
            done
        fi
        # Unmarked candidates predate the marker — never auto-remove; confirm first.
        if [[ ${#legacy_candidates[@]} -gt 0 ]]; then
            echo ""
            echo "Unmarked *.test/*.local /etc/hosts entries not matching any live env:"
            printf '  %s\n' "${legacy_candidates[@]}"
            # Never auto-remove unmarked entries: --yes is treated like the
            # non-interactive path (leave them; they may be the user's own).
            if [[ "$cleanup_yes" != true ]] && [ -t 0 ] && [ -t 1 ]; then
                read -p "Remove these? (y/N): " prune_confirm
                if [[ "$prune_confirm" =~ ^[Yy]$ ]]; then
                    for dom in "${legacy_candidates[@]}"; do
                        if env_hosts_remove "$dom"; then echo "Removed $dom"; else echo "Warning: could not remove $dom"; fi
                    done
                fi
            else
                echo "(left in place — re-run 'n env cleanup' interactively to remove, or remove manually)"
            fi
        fi
        ;;
    e2e-setup)
        shift
        exec "$NABSPATH/bin/setup-local-e2e.sh" "$@"
        ;;
    *)
        echo "Usage: n env <create|up|down|destroy|list|cleanup|e2e-setup>"
        echo "  up <name> [--build-worktrees]  Start an environment; build its worktree units (no install). --build is an alias."
        echo "  up --all [--build-worktrees]   Start all environments"
        echo "  cleanup [--all] [--yes]  Remove environments (--all selects everything, --yes skips confirmation)"
        echo "  e2e-setup <name> [opts]  Build a ready-to-run local e2e-tests environment (see --help)"
        ;;
esac
fi
