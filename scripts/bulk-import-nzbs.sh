#!/bin/bash
# Bulk-import every .nzb under altmount's /config/.nzbs/ into nzbdav via the
# SABnzbd-compatible API. Throttles by queue depth (default 20 in flight),
# skips NZBs already present in HistoryItems or QueueItems, logs failures,
# and is safe to re-run — re-runs only retry the leftovers.
#
# Run from the host. Needs:
#   - bash + curl + jq + sqlite3
#   - read access to altmount .nzbs directory
#   - read access to nzbdav db.sqlite (for the api key + dedupe lookup)
#   - http access to nzbdav's WebDAV/SAB endpoint (port-forward or in-cluster)
#
# Configuration via env (sensible defaults for the orion layout):
#   NZBS_DIR        — root containing tv/ and movies/ subdirs of .nzb files
#                     default: /var/cluster/local-storage/config/altmount/config/.nzbs
#   NZBDAV_DB       — path to nzbdav db.sqlite (for api key + dedupe)
#                     default: /var/cluster/local-storage/config/nzbdav/config/db.sqlite
#   NZBDAV_URL      — base URL nzbdav listens on (the WebDAV/backend, NOT the SSR ui)
#                     default: http://localhost:8080
#   NZBDAV_API_KEY  — overrides the api key read from the db
#   MAX_QUEUE_DEPTH — target concurrent items in nzbdav's queue. Script waits
#                     when above this. Default: 20.
#   POLL_SECONDS    — how often to recheck the queue depth. Default: 2.
#   FAILURE_LOG     — append errors to this file. Default: /tmp/nzbdav-import-failures.log
#
# Usage:
#   ./bulk-import-nzbs.sh                      # all categories under NZBS_DIR
#   ./bulk-import-nzbs.sh --dry-run            # list what would be imported, no posts
#   ./bulk-import-nzbs.sh --only-category tv   # restrict to one subdir
#   ./bulk-import-nzbs.sh --resume             # re-run after interruption (default behaviour anyway)

set -euo pipefail

NZBS_DIR="${NZBS_DIR:-/var/cluster/local-storage/config/altmount/config/.nzbs}"
NZBDAV_DB="${NZBDAV_DB:-/var/cluster/local-storage/config/nzbdav/config/db.sqlite}"
NZBDAV_URL="${NZBDAV_URL:-http://localhost:8080}"
MAX_QUEUE_DEPTH="${MAX_QUEUE_DEPTH:-20}"
POLL_SECONDS="${POLL_SECONDS:-2}"
FAILURE_LOG="${FAILURE_LOG:-/tmp/nzbdav-import-failures.log}"

DRY_RUN=false
ONLY_CATEGORY=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run)        DRY_RUN=true; shift ;;
        --only-category)  ONLY_CATEGORY="$2"; shift 2 ;;
        --resume)         shift ;; # default behaviour; flag is documentation
        *) echo "unknown arg: $1" >&2; exit 2 ;;
    esac
done

# --- preflight ----------------------------------------------------------------

for bin in bash curl jq sqlite3; do
    command -v "$bin" >/dev/null 2>&1 || { echo "need $bin" >&2; exit 1; }
done
[ -d "$NZBS_DIR" ] || { echo "missing $NZBS_DIR" >&2; exit 1; }
[ -f "$NZBDAV_DB" ] || { echo "missing $NZBDAV_DB" >&2; exit 1; }

# Resolve API key — env wins, db fallback. nzbdav stores it at api.api-key.
API_KEY="${NZBDAV_API_KEY:-}"
if [ -z "$API_KEY" ]; then
    API_KEY=$(sqlite3 "$NZBDAV_DB" \
        "SELECT ConfigValue FROM ConfigItems WHERE ConfigName='api.api-key';" \
        2>/dev/null || true)
fi
[ -n "$API_KEY" ] || { echo "no API key — set NZBDAV_API_KEY or seed api.api-key in db" >&2; exit 1; }

# Sanity-check nzbdav reachable.
if ! curl -sf -m 5 "${NZBDAV_URL}/health" >/dev/null; then
    echo "can't reach ${NZBDAV_URL}/health — is nzbdav up and is the URL right?" >&2
    exit 1
fi

# Confirm both expected categories exist. nzbdav's GetCategories combines
# distinct queue-item categories with config categories — we just check that
# the SAB get_cats endpoint returns what we plan to use.
existing_cats=$(curl -sf "${NZBDAV_URL}/api?mode=get_cats&apikey=${API_KEY}&output=json" \
                | jq -r '.categories[]?' 2>/dev/null || true)
echo "nzbdav categories present: ${existing_cats//$'\n'/ }"

# --- collect NZBs to import ---------------------------------------------------

declare -a CANDIDATES=()
if [ -n "$ONLY_CATEGORY" ]; then
    cat_dirs=("$NZBS_DIR/$ONLY_CATEGORY")
else
    # Skip altmount's failed/ sibling — it shadows the real categories with
    # NZBs that altmount itself rejected. We don't want to re-feed those.
    mapfile -t cat_dirs < <(find "$NZBS_DIR" -mindepth 1 -maxdepth 1 -type d \
        ! -name failed | sort)
fi

for cat_dir in "${cat_dirs[@]}"; do
    [ -d "$cat_dir" ] || continue
    category=$(basename "$cat_dir")
    while IFS= read -r -d '' nzb; do
        CANDIDATES+=("$category|$nzb")
    done < <(find "$cat_dir" -maxdepth 1 -type f -name '*.nzb' -print0 | sort -z)
done

total=${#CANDIDATES[@]}
echo "found $total .nzb file(s) under $NZBS_DIR"

if [ "$total" -eq 0 ]; then
    echo "nothing to do."
    exit 0
fi

# --- dedupe against nzbdav state ---------------------------------------------

# nzbdav uses JobName as the unique key (extension stripped). We need to match
# that to decide what's already imported. JobName comes from the NZB's filename
# minus .nzb.
already_present() {
    local job="$1"
    local hits
    hits=$(sqlite3 "$NZBDAV_DB" \
        "SELECT 1 FROM HistoryItems WHERE JobName=$(printf %q "$job") LIMIT 1
         UNION ALL
         SELECT 1 FROM QueueItems   WHERE JobName=$(printf %q "$job") LIMIT 1
         LIMIT 1;" 2>/dev/null || true)
    [ -n "$hits" ]
}

# Pre-pass: figure out how many actually need posting after dedupe.
declare -a PENDING=()
for entry in "${CANDIDATES[@]}"; do
    nzb="${entry#*|}"
    job=$(basename "$nzb" .nzb)
    # Match the JobName-stripping rule the migrator uses for double-extension
    # NZBs ("Foo.mkv.nzb" → JobName "Foo"). Keeps the dedupe in sync with
    # what nzbdav produces.
    case "$job" in
        *.mkv|*.mp4|*.avi|*.ts|*.m4v|*.mov) job="${job%.*}" ;;
    esac
    if already_present "$job"; then
        continue
    fi
    PENDING+=("$entry")
done

pending=${#PENDING[@]}
skipped=$((total - pending))
echo "skipping $skipped already-imported, queueing $pending"

if [ "$DRY_RUN" = true ]; then
    echo "[dry-run] would post:"
    for entry in "${PENDING[@]}"; do
        echo "  ${entry%%|*}  ${entry#*|}"
    done
    exit 0
fi

# --- queue depth helper -------------------------------------------------------

current_queue_depth() {
    curl -sf -m 5 "${NZBDAV_URL}/api?mode=queue&apikey=${API_KEY}&output=json" \
        | jq -r '.queue.noofslots // (.queue.slots | length) // 0' \
        2>/dev/null || echo 0
}

# --- main loop ----------------------------------------------------------------

: > "$FAILURE_LOG"
posted=0
failed=0
i=0
start=$SECONDS

cleanup() {
    echo
    echo "interrupted — re-run the script to resume."
}
trap cleanup INT TERM

for entry in "${PENDING[@]}"; do
    i=$((i+1))
    category="${entry%%|*}"
    nzb="${entry#*|}"
    name=$(basename "$nzb")

    # Backpressure: wait for the queue to drain below threshold before posting.
    while :; do
        depth=$(current_queue_depth)
        # If the queue API is hiccuping, treat as overfull rather than
        # spamming — safer.
        if ! [[ "$depth" =~ ^[0-9]+$ ]]; then depth=$MAX_QUEUE_DEPTH; fi
        if [ "$depth" -lt "$MAX_QUEUE_DEPTH" ]; then break; fi
        sleep "$POLL_SECONDS"
    done

    elapsed=$((SECONDS - start))
    eta_sec=0
    if [ "$posted" -gt 0 ]; then
        eta_sec=$(( elapsed * (pending - i) / posted ))
    fi
    printf '\r[%4d/%-4d] queue=%-3d posted=%-4d fail=%-3d eta=%4ds  %s\033[K' \
        "$i" "$pending" "$depth" "$posted" "$failed" "$eta_sec" "$name"

    # Post the file. SAB API accepts multipart upload of "name" field; the
    # category goes on the query string (sending it as another -F field works
    # too in theory, but ordering quirks in ASP.NET's multipart parser can
    # leave it null and the request defaults to "uncategorized").
    body=$(mktemp)
    code=$(curl -sS -o "$body" -w '%{http_code}' \
        -F "name=@${nzb};type=application/x-nzb" \
        "${NZBDAV_URL}/api?mode=addfile&apikey=${API_KEY}&cat=${category}&output=json" || echo 000)

    ok=false
    if [[ "$code" =~ ^2 ]]; then
        # SAB-style: { "status": true, ... } means accepted.
        if jq -e '.status == true' "$body" >/dev/null 2>&1; then ok=true; fi
    fi

    if [ "$ok" = true ]; then
        posted=$((posted + 1))
    else
        failed=$((failed + 1))
        {
            echo "=== $(date -Is) ==="
            echo "category: $category"
            echo "nzb:      $nzb"
            echo "http:     $code"
            cat "$body"
            echo
        } >> "$FAILURE_LOG"
    fi
    rm -f "$body"
done

# Final newline after the in-place status.
printf '\n'
echo "done — posted=$posted skipped=$skipped failed=$failed elapsed=$((SECONDS - start))s"
if [ "$failed" -gt 0 ]; then
    echo "see $FAILURE_LOG for details. re-run the script to retry just the failures."
fi
