#!/bin/bash
# Offline schema upgrade, run by the misp-upgrade init container of misp-core
# before php-fpm and the background workers start (so nothing else writes to
# the database while it runs).
#
# MISP 3.0 converts the attribute values to a value table: a one-way change
# that `cake Admin runUpdates` (run by the image on boot) refuses to start
# while the instance is live. Only `cake Admin runUpgrade` runs it, offline.
#
#   nothing pending                       -> exit 0 (normal boot, a few seconds)
#   2.5 -> 3.0 conversion pending          -> needs ALLOW_MAJOR=true, else the pod
#                                            stays in Init and nothing is changed
#   other pending migrations (3.x -> 3.y)  -> runUpgrade
#
# A failed or interrupted runUpgrade leaves the instance offline; the next pod
# start runs it again and it carries on where it stopped.
#
# Env: ALLOW_MAJOR, BACKUP_ENABLED, BACKUP_DIR, BACKUP_KEEP and the MYSQL_*
# variables of misp-core.
set -euo pipefail

APP=/var/www/MISP/app
CAKE="$APP/Console/cake"
MAJOR_MIGRATION=20261010_103316_drop_attribute_value_text

log() { echo "misp-upgrade: $*"; }

# The image's init_misp.sh makes every file in Config read-only (0550) on boot.
# From MISP 3.0 php-fpm runs as www-data instead of root, so the copy of
# config.php to config.backup.php that precedes every settings save then fails
# with "Could not create config backup", and every request answers 500.
# The backup is only a pre-save copy: remove it so that MISP writes a fresh one.
rm -f "$APP/Config/config.backup.php"

if [ ! -s "$APP/Config/database.php" ] || [ ! -s "$APP/Config/config.php" ]; then
    log "no configuration on the data volume yet (first install): nothing to upgrade"
    exit 0
fi

if ! grep -q "function migrationStatus" "$APP/Console/Command/AdminShell.php" 2>/dev/null; then
    log "this MISP image has no migration ledger (2.5): upgrades run on boot as before"
    exit 0
fi

migration_status() {
    local out
    if ! out=$("$CAKE" Admin migrationStatus --json 2>/tmp/migration-status.err); then
        # stderr: the caller captures stdout.
        log "cake Admin migrationStatus failed (database reachable?):" >&2
        { printf '%s\n' "$out"; cat /tmp/migration-status.err; } | tail -20 >&2
        return 1
    fi
    printf '%s' "$out" | sed -n '/^{/,$p'
}

status=$(migration_status)

read -r pending major < <(printf '%s' "$status" | php -r '
    $s = json_decode(stream_get_contents(STDIN), true);
    if (!is_array($s)) { fwrite(STDERR, "unreadable migration status\n"); exit(1); }
    $ids = array();
    foreach (array("pending", "failed", "deferred") as $k) {
        foreach ((array)($s[$k] ?? array()) as $m) { $ids[] = $m["id"]; }
    }
    echo count($ids), " ", in_array($argv[1], $ids, true) ? "yes" : "no", "\n";
' "$MAJOR_MIGRATION")

if [ "$pending" = "0" ]; then
    log "database up to date"
    exit 0
fi

log "$pending migration(s) pending"
if [ "$major" = "yes" ] && [ "${ALLOW_MAJOR:-false}" != "true" ]; then
    log "the MISP 2.5 -> 3.0 conversion is pending. It is ONE-WAY: once converted,"
    log "the database can no longer be used by MISP 2.5; the only way back is a backup."
    log "Nothing was changed. To run it, set core.upgrade.allowMajor=true"
    log "(or go back to a 2.5 image: core.image.tag and nginx.image.tag)."
    exit 1
fi

if [ "${BACKUP_ENABLED:-false}" = "true" ]; then
    mkdir -p "$BACKUP_DIR"
    file="$BACKUP_DIR/misp-$(date -u +%Y%m%dT%H%M%SZ).sql.gz"
    log "backing up database ${MYSQL_DATABASE} to $file"
    dump() {
        MYSQL_PWD="$MYSQL_PASSWORD" mariadb-dump "$@" --single-transaction --routines --triggers \
            -h "$MYSQL_HOST" -P "${MYSQL_PORT:-3306}" -u "$MYSQL_USER" "$MYSQL_DATABASE" \
            | gzip -1 > "$file.part"
    }
    # The 11.x client asks for a verified TLS link by default: try TLS without
    # verification (in-cluster server), then plain if the server has no TLS.
    if ! dump --ssl --skip-ssl-verify-server-cert; then
        log "TLS dump failed, retrying without TLS"
        dump --skip-ssl
    fi
    mv "$file.part" "$file"
    log "backup done ($(du -h "$file" | cut -f1))"
    # Keep the newest BACKUP_KEEP dumps.
    ls -1t "$BACKUP_DIR"/misp-*.sql.gz 2>/dev/null | tail -n +"$(( ${BACKUP_KEEP:-2} + 1 ))" | xargs -r rm -f
fi

log "running cake Admin runUpgrade (the instance stays offline until it ends)"
"$CAKE" Admin runUpgrade

status=$(migration_status)
left=$(printf '%s' "$status" | php -r '
    $s = json_decode(stream_get_contents(STDIN), true);
    echo count((array)($s["pending"] ?? array())) + count((array)($s["failed"] ?? array())) + count((array)($s["deferred"] ?? array()));
')
if [ "$left" != "0" ]; then
    log "$left migration(s) still pending or failed after runUpgrade: see above"
    exit 1
fi
log "upgrade complete; correlations are rebuilt by the background workers once MISP is up"
