#!/bin/bash
# Clear nzbdav's HistoryItems + NzbNames tables after a bulk-import migration.
#
# WHY: nzbdav's SAB API exposes HistoryItems via `mode=history`. When you wire
# Sonarr/Radarr to nzbdav as a download client, they poll history at startup
# and try to "import" everything they find there. After a bulk-import that's
# ~1872 entries (the entire migrated library), which floods their queues with
# things they didn't actually grab.
#
# These tables are purely an audit log — wiping them does NOT affect:
#   - DavItems (your library content)
#   - The FUSE mount / streaming
#   - Symlink resolution
#   - The blob store
# It only empties the History UI page and stops `mode=history` from returning
# pre-migration data.
#
# WHEN: run this AFTER `rewrite-symlinks --apply` and BEFORE wiring Sonarr/
# Radarr as download clients. Re-running is safe (idempotent).
#
# IMPORTANT — scale nzbdav to 0 first; sqlite WAL doesn't like two writers.
#   kubectl -n vpn-apps scale deployment nzbdav --replicas=0
#   bash clear-history.sh
#   kubectl -n vpn-apps scale deployment nzbdav --replicas=1

set -euo pipefail

NZBDAV_DB="${NZBDAV_DB:-/var/cluster/local-storage/config/nzbdav/config/db.sqlite}"

DRY_RUN=false
while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run) DRY_RUN=true; shift ;;
        *) echo "unknown arg: $1" >&2; exit 2 ;;
    esac
done

command -v sqlite3 >/dev/null 2>&1 || { echo "need sqlite3" >&2; exit 1; }
[ -f "$NZBDAV_DB" ] || { echo "missing $NZBDAV_DB" >&2; exit 1; }

hist=$(sqlite3 "$NZBDAV_DB" "SELECT COUNT(*) FROM HistoryItems;")
names=$(sqlite3 "$NZBDAV_DB" "SELECT COUNT(*) FROM NzbNames;")
items=$(sqlite3 "$NZBDAV_DB" "SELECT COUNT(*) FROM DavItems;")
blob_items=$(sqlite3 "$NZBDAV_DB" "SELECT COUNT(*) FROM DavItems WHERE FileBlobId IS NOT NULL;")

echo "pre-state:"
echo "  HistoryItems            : $hist"
echo "  NzbNames                : $names"
echo "  DavItems (total)        : $items"
echo "  DavItems (with FileBlob): $blob_items   ← must stay unchanged"

if [ "$hist" -eq 0 ] && [ "$names" -eq 0 ]; then
    echo "nothing to do."
    exit 0
fi

if [ "$DRY_RUN" = true ]; then
    echo "[dry-run] would DELETE all rows from HistoryItems and NzbNames."
    exit 0
fi

# Cheap backup — db is tiny without blobs.
backup="${NZBDAV_DB}.pre-history-wipe-$(date -u +%Y%m%dT%H%M%SZ)"
cp "$NZBDAV_DB" "$backup"
echo "backup: $backup"

sqlite3 "$NZBDAV_DB" <<'SQL'
BEGIN;
-- DavItems.HistoryItemId is nullable and not joined at read time, so
-- emptying HistoryItems does not break any data path. DavItems rows
-- keep pointing at HistoryItem ids that no longer exist; the column
-- is purely informational from this point on.
DELETE FROM HistoryItems;
DELETE FROM NzbNames;
COMMIT;
VACUUM;
SQL

echo
echo "post-state:"
sqlite3 "$NZBDAV_DB" \
    "SELECT 'HistoryItems', COUNT(*) FROM HistoryItems
     UNION ALL SELECT 'NzbNames', COUNT(*) FROM NzbNames
     UNION ALL SELECT 'DavItems (total)', COUNT(*) FROM DavItems
     UNION ALL SELECT 'DavItems (with FileBlob)', COUNT(*) FROM DavItems WHERE FileBlobId IS NOT NULL;"

echo "done."
echo "(remember to scale nzbdav back up: kubectl -n vpn-apps scale deployment nzbdav --replicas=1)"
