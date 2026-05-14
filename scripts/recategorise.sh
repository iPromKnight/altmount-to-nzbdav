#!/bin/bash
# Re-categorise all the rows that the bulk-import created under "uncategorized"
# back into "tv" and "movies", in place. No re-import, no usenet traffic.
#
# IMPORTANT — scale nzbdav to 0 before running this; sqlite WAL doesn't like
# having two writers, and nzbdav holds the db open. Scale it back up after.
#   kubectl -n vpn-apps scale deployment nzbdav --replicas=0
#   bash recategorise.sh
#   kubectl -n vpn-apps scale deployment nzbdav --replicas=1
#
# How it works:
#   1. For each .nzb in altmount's tv/ and movies/ directories, derive the
#      JobName the same way nzbdav did at import time and remember the mapping
#      jobname → desired_category.
#   2. In a single sqlite transaction:
#       a. Make sure the category directory rows (/content/tv, /content/movies)
#          exist with the right ids and parent_id = ContentFolder.
#       b. For every mount-folder row currently parented at /content/uncategorized,
#          re-parent it under whichever category its JobName came from.
#       c. Cascade-rewrite the Path string on every DavItems row whose path
#          starts with /content/uncategorized/<jobname>/ → /content/<cat>/<jobname>/.
#       d. Update HistoryItems.Category for the matching ids.
#       e. Drop the now-empty /content/uncategorized directory row.

set -euo pipefail

NZBS_DIR="${NZBS_DIR:-/var/cluster/local-storage/config/altmount/config/.nzbs}"
NZBDAV_DB="${NZBDAV_DB:-/var/cluster/local-storage/config/nzbdav/config/db.sqlite}"

DRY_RUN=false
while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run) DRY_RUN=true; shift ;;
        *) echo "unknown arg: $1" >&2; exit 2 ;;
    esac
done

for bin in sqlite3 awk find; do
    command -v "$bin" >/dev/null 2>&1 || { echo "need $bin" >&2; exit 1; }
done
[ -d "$NZBS_DIR" ] || { echo "missing $NZBS_DIR" >&2; exit 1; }
[ -f "$NZBDAV_DB" ] || { echo "missing $NZBDAV_DB" >&2; exit 1; }

# nzbdav's static GUIDs from DavItem.cs — these can't change without an upstream
# DB migration and are baked into the WebDAV layer.
CONTENT_ROOT_ID="00000000-0000-0000-0000-000000000002"

# Derive the JobName the same way nzbdav's FilenameUtil.GetJobName does:
#   "Foo.S01E03.1080p.NF.WEB-DL.nzb"     → "Foo.S01E03.1080p.NF.WEB-DL"
#   "Foo.mkv.nzb"                        → "Foo.mkv"  (only .nzb stripped)
# We DON'T strip the inner media extension here because that's the migrator's
# concern (mapping altmount→nzbdav). nzbdav itself just strips .nzb on import,
# so the rows in HistoryItems already have the inner-ext-included form.
job_name_from_nzb() {
    local f
    f=$(basename "$1" .nzb)
    printf '%s\n' "$f"
}

# Build the jobname → category map from disk.
TMP_MAP=$(mktemp)
trap 'rm -f "$TMP_MAP" "${INSERTS_FILE:-}"' EXIT

for cat in tv movies; do
    cat_dir="$NZBS_DIR/$cat"
    [ -d "$cat_dir" ] || continue
    while IFS= read -r -d '' nzb; do
        jn=$(job_name_from_nzb "$nzb")
        printf '%s\t%s\n' "$jn" "$cat" >> "$TMP_MAP"
    done < <(find "$cat_dir" -maxdepth 1 -type f -name '*.nzb' -print0)
done

map_count=$(wc -l < "$TMP_MAP")
echo "built jobname→category map: $map_count entries"

# Sanity: how many rows currently mis-categorised?
mis_history=$(sqlite3 "$NZBDAV_DB" \
    "SELECT COUNT(*) FROM HistoryItems WHERE Category='uncategorized';")
mis_dav=$(sqlite3 "$NZBDAV_DB" \
    "SELECT COUNT(*) FROM DavItems WHERE Path LIKE '/content/uncategorized/%';")
echo "rows under uncategorized: HistoryItems=$mis_history DavItems=$mis_dav"

if [ "$mis_history" -eq 0 ] && [ "$mis_dav" -eq 0 ]; then
    echo "nothing to do."
    exit 0
fi

if [ "$DRY_RUN" = true ]; then
    echo "[dry-run] would re-categorise these mount folders:"
    sqlite3 "$NZBDAV_DB" \
        "SELECT Name FROM DavItems WHERE Path LIKE '/content/uncategorized/%' AND Type=1 ORDER BY Name LIMIT 20;"
    echo "(showing first 20 only)"
    exit 0
fi

# Stage the jobname→category mapping in a temp sqlite table and run all the
# rewrites in ONE sqlite3 invocation. Temp tables are connection-scoped, so
# splitting these across multiple `sqlite3 …` calls would lose the table.
#
# We generate INSERT statements in bash rather than using sqlite's .import
# dot-command, because .import silently no-ops when invoked inside a heredoc
# in some sqlite builds (alpine 3.46+ at least).

INSERTS_FILE=$(mktemp)
# Generate INSERT statements row-by-row in pure bash. Slower than awk but
# avoids the quoting hell of an inline awk program inside bash inside a
# heredoc — apostrophes in titles ("Foo's Show") are doubled for SQL safety.
{
    echo "BEGIN;"
    while IFS=$'\t' read -r jn cat; do
        # Double any single-quotes for SQL.
        jn_esc=${jn//\'/\'\'}
        echo "INSERT INTO jobcat VALUES ('${jn_esc}', '${cat}');"
    done < "$TMP_MAP"
    echo "COMMIT;"
} > "$INSERTS_FILE"

sqlite3 "$NZBDAV_DB" <<SQL
CREATE TEMP TABLE jobcat (
    JobName TEXT PRIMARY KEY,
    Category TEXT NOT NULL
);

.read $INSERTS_FILE

-- Sanity check: if anything went wrong loading rows we want to know now.
SELECT 'jobcat loaded:' AS k, COUNT(*) AS n FROM temp.jobcat;

PRAGMA journal_mode=WAL;
PRAGMA foreign_keys=OFF;        -- we're moving children under new parents

BEGIN IMMEDIATE;

-- ---------------------------------------------------------------------------
-- (1) make sure the destination category directories exist with the right
--     parent (ContentFolder) and SubType (Directory). If a row with that
--     name+parent already exists, reuse its Id; otherwise create one.
-- ---------------------------------------------------------------------------
WITH wanted(name) AS (VALUES ('tv'), ('movies'))
INSERT INTO DavItems (Id, IdPrefix, CreatedAt, Name, ParentId, Path, Type, SubType)
SELECT
    upper(hex(randomblob(4))) || '-' ||
    upper(hex(randomblob(2))) || '-' ||
    upper(hex(randomblob(2))) || '-' ||
    upper(hex(randomblob(2))) || '-' ||
    upper(hex(randomblob(6)))                 AS Id,
    '00000'                                    AS IdPrefix,  -- patched below
    strftime('%Y-%m-%d %H:%M:%S','now')        AS CreatedAt,
    w.name                                     AS Name,
    '00000000-0000-0000-0000-000000000002'     AS ParentId,
    '/content/' || w.name                      AS Path,
    1                                          AS Type,
    101                                        AS SubType    -- ItemSubType.Directory
FROM wanted w
WHERE NOT EXISTS (
    SELECT 1 FROM DavItems x
    WHERE x.ParentId='00000000-0000-0000-0000-000000000002'
      AND x.Name=w.name
);

-- Patch any IdPrefix we just inserted to match the real first-5 of the Id.
UPDATE DavItems
SET IdPrefix = lower(substr(Id, 1, 5))
WHERE Path IN ('/content/tv', '/content/movies')
  AND IdPrefix = '00000';

-- ---------------------------------------------------------------------------
-- (2) for every mount folder currently parented at /content/uncategorized,
--     re-parent it under the category whose name is in jobcat.
-- ---------------------------------------------------------------------------
WITH unc AS (
    SELECT Id FROM DavItems
    WHERE ParentId='00000000-0000-0000-0000-000000000002' AND Name='uncategorized'
),
new_parent AS (
    SELECT Name AS cat, Id AS parent_id
    FROM DavItems
    WHERE ParentId='00000000-0000-0000-0000-000000000002'
      AND Name IN ('tv','movies')
)
UPDATE DavItems
SET ParentId = (SELECT parent_id FROM new_parent np
                JOIN temp.jobcat jc ON jc.Category = np.cat
                WHERE jc.JobName = DavItems.Name)
WHERE ParentId IN (SELECT Id FROM unc)
  AND Name IN (SELECT JobName FROM temp.jobcat);

-- ---------------------------------------------------------------------------
-- (3) cascade Path rewrite — every row whose Path starts with
--     /content/uncategorized/<jobname>/ becomes /content/<cat>/<jobname>/...
--     We do this with one UPDATE per category to keep the substitution
--     deterministic and easy to read.
-- ---------------------------------------------------------------------------
UPDATE DavItems
SET Path = '/content/tv/' || substr(Path, length('/content/uncategorized/') + 1)
WHERE Path LIKE '/content/uncategorized/%'
  AND substr(Path, length('/content/uncategorized/') + 1, instr(substr(Path, length('/content/uncategorized/') + 1) || '/', '/') - 1)
      IN (SELECT JobName FROM temp.jobcat WHERE Category='tv');

UPDATE DavItems
SET Path = '/content/movies/' || substr(Path, length('/content/uncategorized/') + 1)
WHERE Path LIKE '/content/uncategorized/%'
  AND substr(Path, length('/content/uncategorized/') + 1, instr(substr(Path, length('/content/uncategorized/') + 1) || '/', '/') - 1)
      IN (SELECT JobName FROM temp.jobcat WHERE Category='movies');

-- ---------------------------------------------------------------------------
-- (4) HistoryItems.Category
-- ---------------------------------------------------------------------------
UPDATE HistoryItems
SET Category = (SELECT Category FROM temp.jobcat WHERE JobName = HistoryItems.JobName)
WHERE JobName IN (SELECT JobName FROM temp.jobcat)
  AND Category = 'uncategorized';

-- ---------------------------------------------------------------------------
-- (5) drop the now-empty uncategorized directory row, IFF nothing still
--     parents to it. Leave it alone otherwise so we don't lose data.
-- ---------------------------------------------------------------------------
DELETE FROM DavItems
WHERE ParentId='00000000-0000-0000-0000-000000000002'
  AND Name='uncategorized'
  AND NOT EXISTS (
      SELECT 1 FROM DavItems c WHERE c.ParentId = DavItems.Id
  );

COMMIT;
SQL

# Verify
echo
echo "post-state:"
sqlite3 "$NZBDAV_DB" \
    "SELECT Category, COUNT(*) FROM HistoryItems GROUP BY Category ORDER BY 2 DESC;"
sqlite3 "$NZBDAV_DB" \
    "SELECT substr(Path, 1, instr(substr(Path,2)||'/','/')) AS top, COUNT(*)
     FROM DavItems WHERE Path LIKE '/content/%' GROUP BY top ORDER BY 2 DESC;"

echo "done."
echo "(remember to scale nzbdav back up: kubectl -n vpn-apps scale deployment nzbdav --replicas=1)"
