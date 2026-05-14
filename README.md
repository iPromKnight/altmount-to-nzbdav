# altmount → nzbdav migrator

A toolkit for migrating a working [altmount](https://github.com/javi11/altmount)
install to [nzbdav](https://github.com/nzbdav-dev/nzbdav) without re-acquiring
content. Designed to keep Sonarr/Radarr/Plex working continuously through the
cutover — the symlinks Sonarr created stay where they are, just point at the
new mount.

Tested end-to-end on a 2,058-file library (2,022 migrated, 36 acceptable
orphans, zero Plex downtime).

## What this does and why

altmount and nzbdav solve the same problem two different ways:

- Both mount Usenet content as a virtual filesystem via WebDAV+rclone-FUSE
- Both let Sonarr/Radarr import via symlinks that point into that filesystem
- Plex reads the symlinks, follows them into the mount, gets streamed bytes

When you swap altmount for nzbdav, the **symlink targets** under your Plex
library all still point at `/mnt/media/altmount/...` — paths that no longer
serve content. The migration is in two halves:

1. **Get every NZB's contents into nzbdav's database**, classified correctly
   (raw / RAR / 7z / multipart) so nzbdav can stream them
2. **Rewrite the existing symlinks** to point at the new nzbdav paths
   (`/mnt/media/nzbdav/.ids/<a>/<b>/<c>/<d>/<e>/<guid>`)

Neither Sonarr/Radarr nor Plex know the change happened.

## Why not a DB-to-DB migration?

The natural first impulse is "altmount has a sqlite DB, nzbdav has a sqlite DB,
let's just translate rows between them." That **does not work** for archive
content (~60% of a typical library), and figuring out why took the better part
of a day. Briefly:

- altmount stores per-segment byte ranges in its protobuf metadata, letting it
  carve the inner file out of an outer RAR/7z by skipping archive headers/
  footers at read time
- nzbdav's `MultipartFile` model expects different byte-range semantics — it
  re-reads each segment's yEnc `PartOffset`/`PartSize` from the wire to seek
  inside the *original* archive's address space, not the inner extracted file
- Translating altmount's representation into nzbdav's loses information for
  any partial-segment release; reading them returns archive bytes instead of
  the inner `.mkv`

If you want the long version, this repo's history includes a `migrate-db`
command that worked correctly for raw-stream releases but produced 7z magic
bytes (`37 7A BC AF`) at the start of every multipart file. It's been deleted
because the wire-format mismatch is fundamental, not a coding error.

**The workable approach** is to have nzbdav itself import the `.nzb` files —
it classifies them with its own correct semantics — and only do path-level
work in this migrator. That's what the tools here do.

## Prerequisites

- altmount still has the original `.nzb` files in its `.nzbs/{tv,movies}/`
  directories (typically `<altmount-config>/.nzbs/`)
- nzbdav is deployed alongside altmount, with the rclone-manager sidecar
  mounting at e.g. `/mnt/media/nzbdav/`
- nzbdav has a working usenet provider configured (Settings → Usenet)
- nzbdav has its WebDAV credentials set (Settings → WebDAV)
- You have access to both nzbdav's SAB API and read access to altmount's
  config dir
- Your Plex/Sonarr/Radarr libraries are symlink-based (the `--library` arg
  walks them and rewrites symlinks in place)

## The flow

```
Step 1: scripts/bulk-import-nzbs.sh     — feed every .nzb into nzbdav
Step 2: scripts/recategorise.sh         — fix uncategorized → tv/movies
Step 3: scripts/verify-multipart.sh     — spot-check streaming works
Step 4: migrator build-map              — pair altmount symlinks ↔ new nzbdav GUIDs
Step 5: migrator rewrite-symlinks       — point plex symlinks at nzbdav
Step 6: scripts/clear-history.sh        — wipe nzbdav history (before wiring arrs!)
Step 7: wire Sonarr/Radarr to nzbdav    — manual UI step
```

Run each as `--dry-run` first where supported; production runs with `--apply`.

## Step 1 — Bulk-import the existing NZBs into nzbdav

```bash
# Set up port-forward if you're hitting nzbdav over the cluster network
kubectl -n <ns> port-forward svc/nzbdav 8080:webdav

# Then from the host (or wherever has read access to altmount's .nzbs/):
NZBS_DIR=/var/cluster/local-storage/config/altmount/config/.nzbs \
NZBDAV_DB=/var/cluster/local-storage/config/nzbdav/config/db.sqlite \
NZBDAV_URL=http://localhost:8080 \
NZBDAV_API_KEY=<from-nzbdav-settings-sabnzbd> \
MAX_QUEUE_DEPTH=20 \
  scripts/bulk-import-nzbs.sh --dry-run
```

The script:
- Walks `$NZBS_DIR/{tv,movies}/*.nzb` (skips `failed/`)
- Posts each to nzbdav's SABnzbd `mode=addfile` endpoint
- Throttles by queue depth (default 20 in-flight) so you don't blow up sqlite
- Skips NZBs already in nzbdav's `HistoryItems`/`QueueItems`, so re-runs only
  retry failures
- Logs failures to `/tmp/nzbdav-import-failures.log` and continues

Probe traffic per .nzb is ~16KB; ~1800 NZBs costs a few GB and 30-60 min total.
Won't get you banned by any reasonable usenet provider.

**Re-run with the `--apply` semantics removed** (it's not a destructive script,
just remove `--dry-run`):

```bash
scripts/bulk-import-nzbs.sh
```

Watch the in-place status line until it prints
`done — posted=N skipped=M failed=K`.

## Step 2 — Re-categorise rows the bulk-import landed under "uncategorized"

nzbdav has an ordering quirk: if you POST via the SAB API before the `tv`/
`movies` categories are registered, rows get `Category='uncategorized'` even
though the API accepts the `cat=` parameter. Since the source `.nzbs/` are
already segregated into `tv/` and `movies/` subdirs, we can re-categorise the
rows in place rather than re-importing:

```bash
# Scale nzbdav to 0 first — sqlite WAL hates concurrent writers
kubectl -n <ns> scale deployment nzbdav --replicas=0

NZBS_DIR=/var/cluster/local-storage/config/altmount/config/.nzbs \
NZBDAV_DB=/var/cluster/local-storage/config/nzbdav/config/db.sqlite \
  scripts/recategorise.sh --dry-run

# If the dry-run looks right:
scripts/recategorise.sh

kubectl -n <ns> scale deployment nzbdav --replicas=1
```

This:
- Creates `/content/tv` and `/content/movies` directory rows
- Re-parents every mount-folder under whichever directory matches its source
  .nzb's containing folder
- Cascade-rewrites `DavItems.Path` strings
- Updates `HistoryItems.Category`
- Removes the now-empty `/content/uncategorized` directory row

Idempotent — re-running on a clean state is a no-op.

## Step 3 — Verify streaming works

Before touching any plex symlinks, prove that nzbdav can serve bytes for
files that came in as `MultipartFile` (SubType=203 — the partial-segment case
that breaks the naive DB-to-DB approach):

```bash
# Push to a pod that can see both /mnt/media/altmount and /mnt/media/nzbdav
# (the nzbdav pod itself works — both FUSE mounts are in its mount namespace)
kubectl -n <ns> cp scripts/verify-multipart.sh <nzbdav-pod>:/tmp/verify.sh
kubectl -n <ns> exec -it <nzbdav-pod> -c nzbdav -- sh -c \
    'apk add --no-cache sqlite jq >/dev/null && bash /tmp/verify.sh 3'
```

Each test compares `head -c 1024 | md5sum` and `tail -c 1024 | md5sum` between
the altmount-served file and the nzbdav-served file for the same content. If
all three pass, the wire-format pipeline is genuinely working.

If head matches but tail returns I/O error, **stop** — nzbdav's seek logic is
disagreeing with how the rows were created. Re-check the bulk-import
ran cleanly and that nzbdav's startup blob-store migration completed.

## Step 4 — Build the migration map

```bash
# Push the migrator binary to the nzbdav pod (alpine = musl build).
# Or run from the host if you've published linux-x64.
dotnet publish migrator/ -c Release -r linux-musl-x64 -o ./publish-musl

kubectl -n <ns> cp ./publish-musl/Migrator <nzbdav-pod>:/tmp/migrator
kubectl -n <ns> exec -it <nzbdav-pod> -c nzbdav -- chmod +x /tmp/migrator

# Build the map (no --apply needed; this command always writes the map).
kubectl -n <ns> exec -it <nzbdav-pod> -c nzbdav -- sh -c '
    ALTMOUNT_DB=/<path-to-altmount.db> \
    NZBDAV_DB=/config/db.sqlite \
        /tmp/migrator build-map'
```

For each altmount `file_health` row with a `library_path`, the map records:
- `AltMountId` — the original altmount row id (for forensics)
- `NzbDavId` — the new nzbdav DavItems guid for the same logical file
- `LibraryPath` — the plex symlink path that needs rewriting
- `JobName`, `Category`, `FilePath` — for the report

Matching is a two-step:
1. **Exact**: `(JobName, normalised basename)` matches
2. **Fallback**: jobname matches *and* nzbdav has exactly one leaf under it —
   catches obfuscated NZBs where altmount deobfuscated the inner filename and
   nzbdav didn't

Output writes `migration-map.json` next to `db.sqlite`. Expect ~98% match
rate on a typical library; the unmatched rest will simply be skipped during
the symlink rewrite and remain pointing at altmount.

## Step 5 — Rewrite plex symlinks

```bash
# Run from inside nzbdav pod (sees /mnt/media/* the same way altmount used to).
kubectl -n <ns> exec -it <nzbdav-pod> -c nzbdav -- sh -c '
    NZBDAV_DB=/config/db.sqlite \
    LIBRARY_PATH=/mnt/media/plex \
    ALTMOUNT_MOUNT=/mnt/media/altmount \
    NZBDAV_MOUNT=/mnt/media/nzbdav \
        /tmp/migrator rewrite-symlinks --report /tmp/rewrite-plan.csv'

# Inspect the report. If "will rewrite" matches your expectation and
# "orphan" is acceptably small:
kubectl -n <ns> exec -it <nzbdav-pod> -c nzbdav -- sh -c '
    NZBDAV_DB=/config/db.sqlite \
    LIBRARY_PATH=/mnt/media/plex \
    ALTMOUNT_MOUNT=/mnt/media/altmount \
    NZBDAV_MOUNT=/mnt/media/nzbdav \
        /tmp/migrator rewrite-symlinks --apply'
```

If you're running this from the **host** rather than the pod, the symlinks on
disk are at host paths but the migration-map says `/mnt/media/plex/...`. Use
the `--library-path-rewrite` flag to translate:

```bash
migrator rewrite-symlinks \
    --library-path-rewrite /mnt/media/plex=/var/cluster/local-storage/media/plex \
    --report /tmp/rewrite-plan.csv
```

The report has four columns: `status,symlink_path,old_target,new_target`. Each
row is one of `rewrite` / `already-nzbdav` / `not-altmount` / `orphan`. **Back
up the symlinks first** — they're tiny:

```bash
cd /var/cluster/local-storage/media
tar -czf /somewhere-safe/plex-symlinks-$(date -u +%Y%m%dT%H%M%SZ).tgz plex
```

Restore is just `tar -xzf` over a `mv plex plex.broken` — symlinks come back
pointing at altmount.

## Step 6 — Clear nzbdav's history before wiring Sonarr/Radarr

**Do not skip this step.**

nzbdav's `HistoryItems` table is exposed via the SAB API's `mode=history`
endpoint. Sonarr/Radarr poll this on startup and treat every entry as a
download that completed but never got imported. With ~1800 entries from the
bulk-import, this immediately floods Sonarr/Radarr's queues with thousands
of items they didn't request — and if you let any of those go through,
they'll re-import files that already exist via the symlinks, potentially
duplicating or worse.

```bash
kubectl -n <ns> scale deployment nzbdav --replicas=0

NZBDAV_DB=/var/cluster/local-storage/config/nzbdav/config/db.sqlite \
    scripts/clear-history.sh --dry-run

scripts/clear-history.sh

kubectl -n <ns> scale deployment nzbdav --replicas=1
```

The script wipes `HistoryItems` and `NzbNames` — both audit-log-only tables.
`DavItems`, `DavNzbFiles`/`DavMultipartFiles`/`DavRarFiles`, and the blob
store are all untouched. Streaming and symlink resolution keep working
identically.

After this, `mode=history` returns empty. Sonarr/Radarr only see fresh
downloads they themselves request.

## Step 7 — Wire Sonarr/Radarr to nzbdav

In each arr's Settings → Download Clients → Add SABnzbd:

- **Host**: `<nzbdav-service-name>` (in-cluster) or wherever nzbdav is reachable
- **Port**: `8080` (nzbdav's WebDAV/backend port, NOT the SSR UI port)
- **URL Base**: **leave empty** — Sonarr defaults to `/sabnzbd` which doesn't
  exist on nzbdav (it serves the SAB API at `/api`)
- **API Key**: from nzbdav Settings → SABnzbd
- **Username/Password**: blank (SAB API uses api-key auth, not basic-auth)

Test connection should succeed.

Also in nzbdav itself: Settings → Radarr/Sonarr → Add each arr instance, plus
Settings → SABnzbd → set "Rclone Mount Directory" to `/mnt/media/nzbdav` (the
path arrs will be told to look at for completed files).

The "Automatic Queue Management" rules under Settings → Radarr/Sonarr handle
auto-cleanup of failed imports. A sensible default set:

| Rule | Action |
|---|---|
| Found matching series/movie via grab history, but matched by ID. | Do Nothing |
| Episode was not found in the grabbed release | Do Nothing |
| Episode(s) was/were unexpected considering the folder name | Do Nothing |
| Not an upgrade for existing episode/movie file | **Remove** (no blocklist — preserves manual replacement workflow) |
| Not a Custom Format upgrade | **Remove** |
| No files found are eligible for import | Remove, Blocklist, and Search |
| Episode file already imported | Remove |
| No audio tracks detected | Remove, Blocklist, and Search |
| Invalid season or episode | Do Nothing |
| Single episode file contains all episodes in seasons | Do Nothing |
| Unable to determine if file is a sample | Do Nothing |
| Sample | Remove, Blocklist, and Search |
| Found archive file, might need to be extracted | Do Nothing |

## After all that

- Test playback in Plex on a couple of titles you haven't watched recently
- Sonarr/Radarr → Wanted → Missing → Search All for anything orphaned by step 5
- Leave altmount running for a few days as a fallback. When you're confident:
  scale to 0, then remove its helmrelease / flux Kustomization / ingress

## Project layout

```
nzbdav-migrator/
├── README.md                                 # this file
├── .gitignore
├── migrator/                                 # the dotnet project
│   ├── Migrator.csproj
│   ├── Program.cs
│   ├── MigrationMap.cs                       # sidecar map shape (JSON)
│   ├── Vendored/
│   │   └── DavSymlinkPath.cs                 # mirrors nzbdav's .ids/ path builder
│   └── Commands/
│       ├── MigrationSettings.cs              # shared CLI options + env-var fallbacks
│       ├── BuildMapCommand.cs                # build migration-map.json
│       └── RewriteSymlinksCommand.cs         # rewrite plex symlinks
└── scripts/
    ├── bulk-import-nzbs.sh                   # step 1: feed .nzbs into nzbdav
    ├── recategorise.sh                       # step 2: fix uncategorized
    ├── verify-multipart.sh                   # step 3: spot-check streaming
    └── clear-history.sh                      # step 6: wipe history before wiring arrs
```

## Building the migrator

Requires .NET SDK 10.0.

```bash
cd migrator/

# Linux glibc (host shell, most distros)
dotnet publish -c Release -r linux-x64       -o ./publish

# Linux musl (alpine pods — nzbdav, gort)
dotnet publish -c Release -r linux-musl-x64  -o ./publish-musl
```

Output is a single ~40MB self-contained binary at `publish/Migrator` or
`publish-musl/Migrator`. No runtime needed on the target.

## Notes & gotchas

- **GUID case asymmetry in nzbdav**: EF Core's Sqlite provider stores Guid
  columns as uppercase TEXT, but `IdPrefix` (a plain string column) is the
  lowercase `Guid.ToString()[..5]`. The vendored `DavSymlinkPath` mirrors
  the lowercase URL form the WebDAV resolver requires.
- **nzbdav's startup blob-store migration**: on first start after a
  bulk-import, nzbdav moves rows from `DavNzbFiles`/`DavMultipartFiles` into
  compressed disk blobs at `/config/blobs/<a>/<b>/<guid>` and empties the
  tables. This is expected — `DavItems.FileBlobId` keeps the pointer.
- **`failed/` directory in altmount's `.nzbs/`**: the bulk-import script
  skips it; these are NZBs altmount itself rejected.
- **Re-runs are safe**: every script does dedupe-by-existing-state, so an
  interrupted run can be resumed by re-running.

## License

MIT
