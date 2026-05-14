using System.ComponentModel;
using Spectre.Console;
using Spectre.Console.Cli;

namespace Migrator.Commands;

// Shared settings — paths are provided one of two ways:
//   1. Explicit CLI flags (--altmount-db, etc.)
//   2. Environment variables (ALTMOUNT_DB, NZBDAV_DB)
//
// CLI flags win when both are set. There are no built-in path defaults so the
// migrator can't accidentally point at the wrong dataset just because someone
// forgot a flag — Validate() refuses to run if any required path is empty.
public class MigrationSettings : CommandSettings
{
    [CommandOption("--altmount-db <PATH>")]
    [Description("Path to altmount sqlite database. Falls back to $ALTMOUNT_DB.")]
    public string? AltMountDbOpt { get; init; }

    [CommandOption("--nzbdav-db <PATH>")]
    [Description("Path to target nzbdav sqlite database. Falls back to $NZBDAV_DB.")]
    public string? NzbDavDbOpt { get; init; }

    public string AltMountDb => AltMountDbOpt ?? Env("ALTMOUNT_DB");
    public string NzbDavDb   => NzbDavDbOpt   ?? Env("NZBDAV_DB");

    // Apply opt-in. We use a positive flag (rather than --dry-run / --no-dry-run)
    // so omitting the flag is *always* safe — Spectre boolean options default to
    // false regardless of init defaults, so a misspelled --dry-run wouldn't have
    // protected anything.
    [CommandOption("--apply")]
    [Description("Actually modify the nzbdav DB / symlinks. Without this flag, run is dry.")]
    public bool Apply { get; init; }

    public bool DryRun => !Apply;

    // Default validator is permissive — each command overrides and calls
    // RequirePath() for the paths it actually needs. This keeps the failure
    // mode predictable instead of erroring deep inside the SQLite open call.
    public override ValidationResult Validate() => ValidationResult.Success();

    protected static ValidationResult RequirePath(string label, string value, string envVar) =>
        string.IsNullOrWhiteSpace(value)
            ? ValidationResult.Error($"{label} is required — pass --{label.Replace(' ', '-')} or set ${envVar}.")
            : ValidationResult.Success();

    private static string Env(string name) =>
        Environment.GetEnvironmentVariable(name) ?? string.Empty;
}

// For commands that read both DBs. Fails fast if either is unset.
public class FullPathSettings : MigrationSettings
{
    public override ValidationResult Validate()
    {
        var r = RequirePath("altmount-db", AltMountDb, "ALTMOUNT_DB"); if (!r.Successful) return r;
        r     = RequirePath("nzbdav-db",   NzbDavDb,   "NZBDAV_DB");   if (!r.Successful) return r;
        return ValidationResult.Success();
    }
}
