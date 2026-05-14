#!/bin/sh
# Verify a migrated MultipartFile (partial-segments) byte-for-byte against the
# original altmount-served file. Run inside the nzbdav container — needs both
# /mnt/media/altmount and /mnt/media/nzbdav FUSE mounts visible.
#
# Picks the N smallest MultipartFile (SubType=203) entries from the nzbdav db,
# resolves their plex symlink → altmount target, computes the matching nzbdav
# .ids/<...>/<guid> target, and runs first/last-1KB md5 comparisons.
#
# Usage:
#   /tmp/verify-multipart.sh           # 3 smallest entries, head+tail-1KB
#   /tmp/verify-multipart.sh 10        # 10 entries
#   /tmp/verify-multipart.sh 3 full    # 3 entries with full-file md5 too
#                                       # (downloads both files in full — slow)

set -e

NZBDAV_DB="${NZBDAV_DB:-/config/db.sqlite}"
MAP_FILE="${MAP_FILE:-/config/migration-map.json}"

count="${1:-3}"
mode="${2:-head-tail}"   # head-tail | full

if [ ! -f "$NZBDAV_DB" ]; then echo "missing $NZBDAV_DB"; exit 1; fi
if [ ! -f "$MAP_FILE" ]; then echo "missing $MAP_FILE"; exit 1; fi

# Fail fast if dependencies are missing — the alpine container needs sqlite + jq
for bin in sqlite3 jq md5sum; do
    command -v "$bin" >/dev/null 2>&1 || { echo "need $bin (apk add ${bin%%[0-9]*})"; exit 1; }
done

# Pick the N smallest MultipartFile rows.
rows=$(sqlite3 -separator '|' "$NZBDAV_DB" \
    "SELECT FileSize, Id, Name FROM DavItems WHERE SubType=203 ORDER BY FileSize ASC LIMIT $count;")

if [ -z "$rows" ]; then
    echo "no SubType=203 (MultipartFile) rows found in $NZBDAV_DB"
    exit 1
fi

pass=0
fail=0
echo "$rows" | while IFS='|' read -r size guid_uc name; do
    guid_lc=$(echo "$guid_uc" | tr '[:upper:]' '[:lower:]')
    path5=$(echo "$guid_lc" | head -c 5 | sed 's:.:&/:g; s:/$::')
    new="/mnt/media/nzbdav/.ids/$path5/$guid_lc"

    lib=$(jq -r --arg g "$guid_lc" \
        '.Entries[] | select(.NzbDavId == $g) | .LibraryPath' "$MAP_FILE")
    if [ -z "$lib" ]; then
        echo "─── $name ($size bytes)"
        echo "  [SKIP] guid not in map: $guid_lc"
        continue
    fi
    if [ ! -L "$lib" ]; then
        echo "─── $name ($size bytes)"
        echo "  [SKIP] not a symlink on disk: $lib"
        continue
    fi
    alt=$(readlink "$lib")

    echo "─── $name ($size bytes)"
    echo "  altmount: $alt"
    echo "  nzbdav  : $new"

    # Sizes — first cheap correctness check.
    alt_sz=$(stat -c%s "$alt" 2>/dev/null || echo "")
    new_sz=$(stat -c%s "$new" 2>/dev/null || echo "")
    if [ -z "$alt_sz" ] || [ -z "$new_sz" ]; then
        echo "  [FAIL] could not stat one or both targets"
        fail=$((fail+1)); continue
    fi
    if [ "$alt_sz" != "$new_sz" ]; then
        echo "  [FAIL] size mismatch  altmount=$alt_sz  nzbdav=$new_sz"
        fail=$((fail+1)); continue
    fi
    echo "  size match: $alt_sz bytes"

    # Head 1KB.
    h_alt=$(head -c 1024 "$alt" | md5sum | cut -d' ' -f1)
    h_new=$(head -c 1024 "$new" | md5sum | cut -d' ' -f1)
    if [ "$h_alt" != "$h_new" ]; then
        echo "  [FAIL] head 1KB differs  altmount=$h_alt  nzbdav=$h_new"
        fail=$((fail+1)); continue
    fi
    echo "  head 1KB match: $h_alt"

    # Tail 1KB. Skip the seek if the file is shorter than 1KB.
    if [ "$alt_sz" -gt 1024 ]; then
        t_alt=$(tail -c 1024 "$alt" | md5sum | cut -d' ' -f1)
        t_new=$(tail -c 1024 "$new" | md5sum | cut -d' ' -f1)
        if [ "$t_alt" != "$t_new" ]; then
            echo "  [FAIL] tail 1KB differs  altmount=$t_alt  nzbdav=$t_new"
            fail=$((fail+1)); continue
        fi
        echo "  tail 1KB match: $t_alt"
    fi

    if [ "$mode" = "full" ]; then
        echo "  computing full md5 (this downloads the whole file twice)..."
        f_alt=$(md5sum "$alt" | cut -d' ' -f1)
        f_new=$(md5sum "$new" | cut -d' ' -f1)
        if [ "$f_alt" != "$f_new" ]; then
            echo "  [FAIL] full md5 differs  altmount=$f_alt  nzbdav=$f_new"
            fail=$((fail+1)); continue
        fi
        echo "  full md5 match: $f_alt"
    fi

    pass=$((pass+1))
    echo "  [OK]"
done

echo
echo "done — pass=$pass fail=$fail"
