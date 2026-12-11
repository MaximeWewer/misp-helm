#!/bin/bash
# Declarative API users, run by the misp-api-users init container of misp-core
# (after misp-upgrade, before php-fpm and the workers start).
#
# One MISP account per API consumer (core.apiUsers), each with its own role and
# an auth key taken from a Kubernetes Secret, instead of every tool sharing the
# admin key. The REST API never accepts a chosen key (it always generates one),
# so the key is set with `cake User change_authkey`, which also disables the
# user's previous keys: rotating a key is changing the Secret and restarting
# misp-core.
#
#   user missing            -> cake User create, then role
#   role differs            -> cake User change_role
#   key not this user's     -> cake User change_authkey (old keys disabled)
#
# Keys are read from the environment (MISP_API_USER_KEY_<n>) and never printed:
# they reach cake through stdin (check) or argv inside this container only, and
# the output of change_authkey, which echoes the key, is discarded.
#
# Env: API_USERS_FILE (JSON list of {email, role, orgId, env}) and the MYSQL_*
# variables of misp-core.
set -euo pipefail

APP=/var/www/MISP/app
CAKE="$APP/Console/cake"
FILE="${API_USERS_FILE:-/api-users/users.json}"

log() { echo "misp-api-users: $*"; }

# Whatever happens below, MISP must start: a wrong declaration is logged, not fatal.
trap 'rc=$?; if [ "$rc" != 0 ]; then log "stopped on an error (exit $rc); MISP starts anyway"; fi; exit 0' EXIT

if [ ! -s "$APP/Config/database.php" ] || [ ! -s "$APP/Config/config.php" ]; then
    log "MISP is not initialised yet (first install): the API users are created at the next misp-core start"
    exit 0
fi

host_org=$("$CAKE" Admin getSetting MISP.host_org_id 2>/dev/null | php -r '
    $s = json_decode(stream_get_contents(STDIN), true);
    echo is_array($s) && isset($s["value"]) ? (int)$s["value"] : 0;
')
if [ "$host_org" = "0" ]; then
    # MISP.host_org_id is unset on a fresh instance: fall back to the
    # organisation of the first admin (user 1), the local one by default.
    host_org=$("$CAKE" User list 1 --json 2>/dev/null | php -r '
        foreach ((array)json_decode(stream_get_contents(STDIN), true) as $row) {
            $u = $row["User"] ?? $row;
            if ((string)($u["id"] ?? "") === "1") { echo (int)$u["org_id"]; exit; }
        }
        echo 0;
    ' || echo 0)
fi
users=$(php -r '
    foreach (json_decode(file_get_contents($argv[1]), true) ?: array() as $u) {
        echo $u["email"], "|", $u["role"], "|", ($u["orgId"] ?? ""), "|", $u["env"], "\n";
    }
' "$FILE")

errors=0
# "|" and not a tab: read merges consecutive whitespace separators, so an
# empty orgId would shift the fields.
while IFS='|' read -r email role org env; do
    [ -n "$email" ] || continue
    if ! [[ "$env" =~ ^MISP_API_USER_KEY_[0-9]+$ ]]; then
        log "$email: unexpected entry in $FILE; skipped"
        errors=$((errors + 1))
        continue
    fi
    key="${!env:-}"
    if ! [[ "$key" =~ ^[A-Za-z0-9]{40}$ ]]; then
        log "$email: the auth key must be 40 alphanumeric characters (Secret behind $env); skipped"
        errors=$((errors + 1))
        continue
    fi
    org="${org:-$host_org}"

    # `User list <filter>` matches with LIKE: keep the exact e-mail only.
    current=$("$CAKE" User list "$email" --json 2>/dev/null | php -r '
        foreach ((array)json_decode(stream_get_contents(STDIN), true) as $row) {
            $u = $row["User"] ?? $row;
            if (isset($u["email"]) && strcasecmp($u["email"], $argv[1]) === 0) { echo $u["id"]; break; }
        }
    ' "$email" || true)
    if [ -z "$current" ]; then
        if [ "$org" = "0" ]; then
            log "$email: no orgId, MISP.host_org_id unset and no user 1; skipped"
            errors=$((errors + 1))
            continue
        fi
        # Created with the read-only role (6 in a default MISP), the declared role follows.
        if ! "$CAKE" User create "$email" 6 "$org" --json >/dev/null 2>&1; then
            log "$email: cake User create failed (org $org)"
            errors=$((errors + 1))
            continue
        fi
        log "$email: created in organisation $org"
    fi

    out=$("$CAKE" User change_role "$email" "$role" 2>&1 || true)
    case "$out" in
        *"Role changed"*) log "$email: role set to $role" ;;
        *"already"*|*"same"*|"") ;;
        *) log "$email: role $role: $(printf '%s' "$out" | tail -1)"; errors=$((errors + 1)) ;;
    esac

    owner=$(printf '%s\n' "$key" | "$CAKE" User authkey 2>/dev/null | php -r '
        $s = json_decode(stream_get_contents(STDIN), true);
        echo is_array($s) ? ($s["email"] ?? "") : "";
    ' || true)
    if [ "$owner" = "$email" ]; then
        continue
    fi
    if [ -n "$owner" ]; then
        log "$email: the declared key already belongs to another user; skipped"
        errors=$((errors + 1))
        continue
    fi
    if "$CAKE" User change_authkey "$email" "$key" >/dev/null 2>&1; then
        log "$email: auth key set (previous keys of this user disabled)"
    else
        log "$email: cake User change_authkey failed"
        errors=$((errors + 1))
    fi
done <<< "$users"

if [ "$errors" -gt 0 ]; then
    # Not fatal: a wrong declaration must not keep MISP down.
    log "$errors problem(s), see above; MISP starts anyway"
fi
log "done"
