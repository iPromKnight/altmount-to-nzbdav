using System.Text.Json;
using System.Text.Json.Serialization;

namespace Migrator;

// Sidecar audit map written at the end of `migrate-db --apply`. The next phase
// (`rewrite-symlinks`) consumes it to rewrite each on-disk symlink whose target
// pointed at the old altmount mount path to the new nzbdav .ids/<...>/<guid>
// path. Persisting the explicit altmount-id → nzbdav-id link removes any
// reliance on path-join lookups, which would silently mismatch on quirky
// inputs (e.g. the .mkv.nzb double-extension case).
public sealed record MigrationMap(
    string AltMountDb,
    string NzbDavDb,
    DateTime GeneratedAt,
    IReadOnlyList<MigrationMap.Entry> Entries)
{
    public sealed record Entry(
        long AltMountId,
        Guid NzbDavId,
        string Category,
        string JobName,
        string FilePath,
        string LibraryPath);

    private static readonly JsonSerializerOptions JsonOpts = new()
    {
        WriteIndented = true,
        DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull,
        Converters = { new JsonStringEnumConverter() },
    };

    public void WriteTo(string path)
    {
        using var fs = File.Create(path);
        JsonSerializer.Serialize(fs, this, JsonOpts);
    }

    public static MigrationMap ReadFrom(string path)
    {
        using var fs = File.OpenRead(path);
        return JsonSerializer.Deserialize<MigrationMap>(fs, JsonOpts)
               ?? throw new InvalidDataException($"Could not parse migration map at {path}");
    }

    // Default location: alongside the nzbdav db. Keeps map + state together so
    // copying/moving the nzbdav data dir takes the audit log with it.
    public static string DefaultPathFor(string nzbDavDb) =>
        Path.Combine(Path.GetDirectoryName(nzbDavDb)!, "migration-map.json");
}
