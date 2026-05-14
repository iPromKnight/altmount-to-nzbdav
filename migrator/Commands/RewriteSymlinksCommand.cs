using System.ComponentModel;
using Migrator.Vendored;
using Spectre.Console;
using Spectre.Console.Cli;

namespace Migrator.Commands;

// Walks a real library tree (Sonarr/Radarr import target) and rewrites every
// symlink whose target was the old altmount mount path, pointing it instead
// at the new nzbdav .ids/<...>/<guid> path. Source of truth is the sidecar
// migration map — no path-join lookup ambiguity.
public class RewriteSymlinksCommand : AsyncCommand<RewriteSymlinksCommand.Settings>
{
    public class Settings : MigrationSettings
    {
        [CommandOption("--library <PATH>")]
        [Description("Library root to walk (the dir Sonarr/Radarr import into). Falls back to $LIBRARY_PATH.")]
        public string? LibraryOpt { get; init; }

        [CommandOption("--altmount-mount <PATH>")]
        [Description("Old mount path symlinks pointed at (e.g. /mnt/media/altmount). Falls back to $ALTMOUNT_MOUNT.")]
        public string? AltMountMountOpt { get; init; }

        [CommandOption("--nzbdav-mount <PATH>")]
        [Description("New mount path nzbdav rclone-mounts at (e.g. /mnt/media/nzbdav). Falls back to $NZBDAV_MOUNT.")]
        public string? NzbDavMountOpt { get; init; }

        [CommandOption("--map <PATH>")]
        [Description("Path to the migration-map.json (defaults to <nzbdav-db dir>/migration-map.json).")]
        public string? MapPath { get; init; }

        [CommandOption("--report <PATH>")]
        [Description("Optional CSV path to write the planned rewrite report to (in addition to console).")]
        public string? ReportPath { get; init; }

        [CommandOption("--library-path-rewrite <OLD=NEW>")]
        [Description("Translate map LibraryPath prefixes before walking — e.g. /mnt/media/plex=/var/cluster/local-storage/media/plex when running on host without bind-mount. Repeatable.")]
        public string[]? LibraryPathRewrites { get; init; }

        public string Library       => LibraryOpt       ?? Environment.GetEnvironmentVariable("LIBRARY_PATH")    ?? string.Empty;
        public string AltMountMount => AltMountMountOpt ?? Environment.GetEnvironmentVariable("ALTMOUNT_MOUNT")  ?? string.Empty;
        public string NzbDavMount   => NzbDavMountOpt   ?? Environment.GetEnvironmentVariable("NZBDAV_MOUNT")    ?? string.Empty;

        // rewrite-symlinks doesn't read the altmount db or metadata at all —
        // it consumes the migration map (already produced by migrate-db) and
        // walks the on-disk library tree. So the only inherited requirement
        // is NZBDAV_DB (used to derive the default map path), plus the three
        // rewrite-specific args.
        public override ValidationResult Validate()
        {
            // --map overrides the default; in that case nzbdav-db isn't needed.
            if (string.IsNullOrWhiteSpace(MapPath))
            {
                var r = RequirePath("nzbdav-db", NzbDavDb, "NZBDAV_DB");
                if (!r.Successful) return r;
            }

            var v1 = RequirePath("library",        Library,       "LIBRARY_PATH");    if (!v1.Successful) return v1;
            var v2 = RequirePath("altmount-mount", AltMountMount, "ALTMOUNT_MOUNT");  if (!v2.Successful) return v2;
            var v3 = RequirePath("nzbdav-mount",   NzbDavMount,   "NZBDAV_MOUNT");    if (!v3.Successful) return v3;
            return ValidationResult.Success();
        }
    }

    public override Task<int> ExecuteAsync(CommandContext ctx, Settings s)
    {
        // Settings.Validate() already proved every required path is non-empty.
        // Verify the library actually exists on disk before walking it.
        if (!Directory.Exists(s.Library))
        {
            AnsiConsole.MarkupLine($"[red]library does not exist: {s.Library}[/]");
            return Task.FromResult(2);
        }

        var mapPath = s.MapPath ?? MigrationMap.DefaultPathFor(s.NzbDavDb);
        if (!File.Exists(mapPath))
        {
            AnsiConsole.MarkupLine($"[red]migration map not found at {mapPath}[/]");
            AnsiConsole.MarkupLine("Run [yellow]migrate-db --apply[/] first.");
            return Task.FromResult(2);
        }

        // Parse --library-path-rewrite OLD=NEW pairs once, validate format.
        var rewrites = new List<(string Old, string New)>();
        foreach (var pair in s.LibraryPathRewrites ?? Array.Empty<string>())
        {
            var eq = pair.IndexOf('=');
            if (eq <= 0 || eq == pair.Length - 1)
            {
                AnsiConsole.MarkupLine($"[red]bad --library-path-rewrite (need OLD=NEW): {pair}[/]");
                return Task.FromResult(2);
            }
            rewrites.Add((pair[..eq], pair[(eq + 1)..]));
        }

        AnsiConsole.MarkupLine($"[bold]rewrite-symlinks[/]  apply: [yellow]{s.Apply}[/]");
        AnsiConsole.MarkupLine($"  library         : {s.Library}");
        AnsiConsole.MarkupLine($"  altmount mount  : {s.AltMountMount}");
        AnsiConsole.MarkupLine($"  nzbdav mount    : {s.NzbDavMount}");
        AnsiConsole.MarkupLine($"  map             : {mapPath}");
        foreach (var (o, n) in rewrites)
            AnsiConsole.MarkupLine($"  path rewrite    : [grey]{o} → {n}[/]");

        var map = MigrationMap.ReadFrom(mapPath);
        var byLibrary = map.Entries
            .GroupBy(e => ApplyPathRewrites(e.LibraryPath, rewrites), StringComparer.Ordinal)
            .ToDictionary(g => g.Key, g => g.First(), StringComparer.Ordinal);

        AnsiConsole.MarkupLine($"  map entries     : [cyan]{byLibrary.Count:N0}[/]");

        var altRoot   = NormalizeMountPrefix(s.AltMountMount);
        var nzbRoot   = NormalizeMountPrefix(s.NzbDavMount);

        var plan = new List<RewritePlanRow>();
        var counters = new Counters();

        foreach (var symlinkPath in EnumerateSymlinks(s.Library))
        {
            counters.Total++;

            var oldTarget = ReadLink(symlinkPath);
            if (oldTarget is null)
            {
                counters.Errors++;
                continue;
            }

            // Already migrated.
            if (oldTarget.StartsWith(nzbRoot, StringComparison.Ordinal))
            {
                counters.AlreadyNzbDav++;
                continue;
            }

            // Not pointing at altmount → leave it alone.
            if (!oldTarget.StartsWith(altRoot, StringComparison.Ordinal))
            {
                counters.NotAltMount++;
                continue;
            }

            if (!byLibrary.TryGetValue(symlinkPath, out var entry))
            {
                counters.NoMapEntry++;
                plan.Add(new RewritePlanRow(symlinkPath, oldTarget, NewTarget: null, Status: "orphan"));
                continue;
            }

            var newTarget = DavSymlinkPath.GetTargetPath(entry.NzbDavId, nzbRoot.TrimEnd('/'), '/');
            plan.Add(new RewritePlanRow(symlinkPath, oldTarget, newTarget, Status: "rewrite"));
            counters.WillRewrite++;
        }

        // Report — always print, optionally CSV.
        PrintReport(plan, counters);
        if (!string.IsNullOrEmpty(s.ReportPath))
            WriteCsv(s.ReportPath!, plan);

        if (!s.Apply)
        {
            AnsiConsole.MarkupLine("[yellow]dry-run — no symlinks changed. Re-run with --apply to write.[/]");
            return Task.FromResult(0);
        }

        // Apply phase.
        var rewrote = 0;
        var failed = 0;
        foreach (var row in plan.Where(p => p.Status == "rewrite" && p.NewTarget is not null))
        {
            try
            {
                File.Delete(row.SymlinkPath);
                File.CreateSymbolicLink(row.SymlinkPath, row.NewTarget!);
                rewrote++;
            }
            catch (Exception ex)
            {
                failed++;
                AnsiConsole.MarkupLine($"[red]fail[/] {Markup.Escape(row.SymlinkPath)}: {Markup.Escape(ex.Message)}");
            }
        }

        AnsiConsole.MarkupLine($"[green]applied[/]  rewrote: [cyan]{rewrote:N0}[/]  failed: [red]{failed:N0}[/]");
        return Task.FromResult(failed == 0 ? 0 : 1);
    }

    private static IEnumerable<string> EnumerateSymlinks(string root)
    {
        // EnumerateFiles with no filter chases symlinks by default for stat;
        // we use the FileInfo to check ReparsePoint without ever opening the
        // file. AttributesToSkip = 0 ensures we *include* hidden/system-tagged
        // entries (some media tools tag dotfiles).
        var enumOpts = new EnumerationOptions
        {
            RecurseSubdirectories = true,
            IgnoreInaccessible = true,
            AttributesToSkip = 0,
            ReturnSpecialDirectories = false,
        };
        foreach (var path in Directory.EnumerateFiles(root, "*", enumOpts))
        {
            var fi = new FileInfo(path);
            if (fi.LinkTarget is not null) yield return path;
        }
    }

    private static string? ReadLink(string path)
    {
        try
        {
            var fi = new FileInfo(path);
            return fi.LinkTarget;
        }
        catch
        {
            return null;
        }
    }

    // Treat both "/foo" and "/foo/" as identical prefixes by always normalising
    // to a trailing slash so we can use StartsWith on raw target strings.
    private static string NormalizeMountPrefix(string mount) =>
        mount.EndsWith('/') ? mount : mount + "/";

    private record RewritePlanRow(string SymlinkPath, string OldTarget, string? NewTarget, string Status);

    private class Counters
    {
        public int Total;
        public int WillRewrite;
        public int AlreadyNzbDav;
        public int NotAltMount;
        public int NoMapEntry;
        public int Errors;
    }

    private static void PrintReport(List<RewritePlanRow> plan, Counters c)
    {
        var t = new Table()
            .AddColumn("status")
            .AddColumn(new TableColumn("count").RightAligned());
        t.AddRow("symlinks scanned", c.Total.ToString("N0"));
        t.AddRow("[green]will rewrite[/]", c.WillRewrite.ToString("N0"));
        t.AddRow("[grey]already nzbdav[/]", c.AlreadyNzbDav.ToString("N0"));
        t.AddRow("[grey]not altmount[/]", c.NotAltMount.ToString("N0"));
        t.AddRow("[yellow]orphan (no map entry)[/]", c.NoMapEntry.ToString("N0"));
        t.AddRow("[red]read errors[/]", c.Errors.ToString("N0"));
        AnsiConsole.Write(t);

        // Show first few orphans so the user can spot pattern issues.
        var orphans = plan.Where(p => p.Status == "orphan").Take(10).ToList();
        if (orphans.Count > 0)
        {
            AnsiConsole.MarkupLine("[yellow]first 10 orphans (target → no map entry; symlink left untouched):[/]");
            foreach (var o in orphans)
                AnsiConsole.WriteLine($"  {o.SymlinkPath}  →  {o.OldTarget}");
        }
    }

    private static void WriteCsv(string path, List<RewritePlanRow> plan)
    {
        using var w = new StreamWriter(path);
        w.WriteLine("status,symlink_path,old_target,new_target");
        foreach (var p in plan)
        {
            w.WriteLine(string.Join(',', new[]
            {
                p.Status,
                Csv(p.SymlinkPath),
                Csv(p.OldTarget),
                Csv(p.NewTarget ?? ""),
            }));
        }
        AnsiConsole.MarkupLine($"  csv report → [cyan]{path}[/]");
    }

    private static string Csv(string field)
    {
        if (field.Contains(',') || field.Contains('"') || field.Contains('\n'))
            return "\"" + field.Replace("\"", "\"\"") + "\"";
        return field;
    }

    // Apply --library-path-rewrite OLD=NEW substitutions in order. Only the
    // first matching prefix wins; first-rule-wins keeps behaviour predictable
    // when an operator passes overlapping rules.
    private static string ApplyPathRewrites(string path, List<(string Old, string New)> rewrites)
    {
        foreach (var (oldPrefix, newPrefix) in rewrites)
        {
            if (path.StartsWith(oldPrefix, StringComparison.Ordinal))
                return newPrefix + path[oldPrefix.Length..];
        }
        return path;
    }
}
