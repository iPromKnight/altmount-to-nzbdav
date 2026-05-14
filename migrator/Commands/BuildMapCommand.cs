using Microsoft.Data.Sqlite;
using Spectre.Console;
using Spectre.Console.Cli;

namespace Migrator.Commands;

// Build a migration-map.json by joining altmount's file_health table (which
// owns the on-disk plex symlink paths) against nzbdav's DavItems table (which
// owns the new file GUIDs after the bulk-import).
//
// Match key: (JobName, file basename). Both stores derive these the same way
// from the source NZB filename + the file's name in the NZB body. Category is
// implied by the join — TV and movies are separate trees on both sides.
//
// Output map shape is identical to what MigrateDbCommand emits, so the
// existing rewrite-symlinks command consumes it unmodified.
public class BuildMapCommand : AsyncCommand<FullPathSettings>
{
    public override async Task<int> ExecuteAsync(CommandContext ctx, FullPathSettings s)
    {
        if (!File.Exists(s.AltMountDb))
        {
            AnsiConsole.MarkupLine($"[red]altmount db not found at {s.AltMountDb}[/]");
            return 2;
        }
        if (!File.Exists(s.NzbDavDb))
        {
            AnsiConsole.MarkupLine($"[red]nzbdav db not found at {s.NzbDavDb}[/]");
            return 2;
        }

        AnsiConsole.MarkupLine($"[bold]build-map[/]");
        AnsiConsole.MarkupLine($"  altmount db    : {s.AltMountDb}");
        AnsiConsole.MarkupLine($"  nzbdav db      : {s.NzbDavDb}");

        // 1. Index nzbdav: (jobname, normalised-basename) → (id, category) for
        //    every leaf, plus a per-jobname leaf list for single-file fallback.
        var nzbLeaves = LoadNzbDavLeaves(s.NzbDavDb);
        var nzbIndex = new Dictionary<(string, string), (Guid Id, string Category)>();
        var byJobName = new Dictionary<string, List<(Guid Id, string Category, string Name)>>();
        foreach (var leaf in nzbLeaves)
        {
            nzbIndex.TryAdd((leaf.JobName, NormaliseBasename(leaf.Name)), (leaf.Id, leaf.Category));
            if (!byJobName.TryGetValue(leaf.JobName, out var list))
                byJobName[leaf.JobName] = list = new();
            list.Add((leaf.Id, leaf.Category, leaf.Name));
        }
        AnsiConsole.MarkupLine($"  nzbdav leaf files: [cyan]{nzbLeaves.Count:N0}[/]  jobnames: [cyan]{byJobName.Count:N0}[/]");

        // 2. Walk altmount file_health, look up each in the nzbdav index.
        //    Two-step match:
        //      a. exact (jobname, normalised basename) — works for releases
        //         where both stores agree on the inner filename.
        //      b. fallback: jobname-only match when nzbdav has exactly one
        //         leaf under that jobname. Catches obfuscated NZBs where
        //         altmount deobfuscated and nzbdav didn't (or vice versa).
        var entries = new List<MigrationMap.Entry>(capacity: nzbIndex.Count);
        var unmatched = new List<(long Id, string Category, string JobName, string Basename)>();
        var altCount = 0;
        var matchedExact = 0;
        var matchedFallback = 0;

        foreach (var (id, filePath, sourceNzbPath, libraryPath) in ReadAltmountRows(s.AltMountDb))
        {
            altCount++;
            var category = filePath.Split('/', 2)[0];
            var jobName = JobNameFromNzbPath(sourceNzbPath);
            var basename = Path.GetFileName(filePath);

            (Guid Id, string Category)? hit = null;

            if (nzbIndex.TryGetValue((jobName, NormaliseBasename(basename)), out var exact))
            {
                hit = exact;
                matchedExact++;
            }
            else if (byJobName.TryGetValue(jobName, out var leaves) && leaves.Count == 1)
            {
                // Single-file release with a name mismatch — almost certainly
                // an obfuscated NZB where the two stores disagree on the
                // displayed filename. Safe to bind to the lone leaf.
                hit = (leaves[0].Id, leaves[0].Category);
                matchedFallback++;
            }

            if (hit is { } h)
            {
                entries.Add(new MigrationMap.Entry(
                    AltMountId: id,
                    NzbDavId: h.Id,
                    Category: h.Category,
                    JobName: jobName,
                    FilePath: filePath,
                    LibraryPath: libraryPath));
            }
            else
            {
                unmatched.Add((id, category, jobName, basename));
            }
        }

        AnsiConsole.MarkupLine(
            $"  matched exact: [green]{matchedExact:N0}[/]  matched-by-jobname (single-file fallback): [green]{matchedFallback:N0}[/]");

        AnsiConsole.MarkupLine(
            $"  altmount rows  : [cyan]{altCount:N0}[/]  →  matched: [green]{entries.Count:N0}[/]  unmatched: [yellow]{unmatched.Count:N0}[/]");

        if (unmatched.Count > 0 && unmatched.Count <= 30)
        {
            AnsiConsole.MarkupLine("[yellow]unmatched (no nzbdav DavItems leaf with matching JobName+basename):[/]");
            foreach (var u in unmatched)
                AnsiConsole.WriteLine($"  id={u.Id}  jobname={u.JobName}  basename={u.Basename}");
        }
        else if (unmatched.Count > 30)
        {
            AnsiConsole.MarkupLine($"[yellow]first 30 of {unmatched.Count} unmatched:[/]");
            foreach (var u in unmatched.Take(30))
                AnsiConsole.WriteLine($"  id={u.Id}  jobname={u.JobName}  basename={u.Basename}");
        }

        var mapPath = MigrationMap.DefaultPathFor(s.NzbDavDb);
        var map = new MigrationMap(
            AltMountDb: Path.GetFullPath(s.AltMountDb),
            NzbDavDb:   Path.GetFullPath(s.NzbDavDb),
            GeneratedAt: DateTime.UtcNow,
            Entries: entries);
        map.WriteTo(mapPath);
        AnsiConsole.MarkupLine($"  map → [cyan]{mapPath}[/]");
        await Task.CompletedTask;
        return 0;
    }

    private record NzbDavLeaf(Guid Id, string Category, string JobName, string Name);

    // Every leaf file row (Type=2) under /content/<cat>/<jobname>/... in nzbdav,
    // with the category + jobname extracted from the Path string.
    private static List<NzbDavLeaf> LoadNzbDavLeaves(string nzbdavDb)
    {
        var leaves = new List<NzbDavLeaf>();

        using var conn = new SqliteConnection($"Data Source={nzbdavDb};Mode=ReadOnly");
        conn.Open();

        using var cmd = conn.CreateCommand();
        cmd.CommandText = """
            SELECT lower(Id), Path, Name
            FROM DavItems
            WHERE Type = 2
              AND Path LIKE '/content/%';
            """;

        using var r = cmd.ExecuteReader();
        while (r.Read())
        {
            var idStr = r.GetString(0);
            var path  = r.GetString(1);
            var name  = r.GetString(2);

            // Path is /content/<category>/<jobname>/[subdirs]/<file>.
            var parts = path.Split('/', StringSplitOptions.RemoveEmptyEntries);
            if (parts.Length < 4) continue;
            var category = parts[1];
            var jobname  = parts[2];

            if (!Guid.TryParse(idStr, out var id)) continue;
            leaves.Add(new NzbDavLeaf(id, category, jobname, name));
        }
        return leaves;
    }

    private static IEnumerable<(long Id, string FilePath, string SourceNzbPath, string LibraryPath)>
        ReadAltmountRows(string altmountDb)
    {
        using var conn = new SqliteConnection($"Data Source={altmountDb};Mode=ReadOnly");
        conn.Open();

        using var cmd = conn.CreateCommand();
        cmd.CommandText = """
            SELECT id, file_path, source_nzb_path, library_path
            FROM file_health
            WHERE status = 'healthy'
              AND library_path IS NOT NULL
              AND library_path != ''
              AND source_nzb_path IS NOT NULL
              AND source_nzb_path != '';
            """;

        using var r = cmd.ExecuteReader();
        while (r.Read())
        {
            yield return (r.GetInt64(0), r.GetString(1), r.GetString(2), r.GetString(3));
        }
    }

    // nzbdav's FilenameUtil.GetJobName does Path.GetFileNameWithoutExtension
    // on the .nzb filename. So "Foo.S01E03.nzb" → "Foo.S01E03". Match exactly.
    private static string JobNameFromNzbPath(string sourceNzbPath) =>
        Path.GetFileNameWithoutExtension(Path.GetFileName(sourceNzbPath));

    // Normalise a file basename so altmount's "Foo Bar.mkv" matches nzbdav's
    // "Foo_Bar.mkv" matches "Foo.Bar.mkv". We collapse spaces, dots, and
    // underscores all to a single underscore, then lowercase. Brutal but
    // effective for the same-content-different-renaming case we hit.
    private static string NormaliseBasename(string name)
    {
        Span<char> buf = stackalloc char[name.Length];
        for (var i = 0; i < name.Length; i++)
        {
            var c = name[i];
            buf[i] = (c == ' ' || c == '.' || c == '_') ? '_' : char.ToLowerInvariant(c);
        }
        return new string(buf);
    }
}
