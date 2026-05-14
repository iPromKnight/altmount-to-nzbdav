// Vendored from nzbdav: backend/WebDav/DatabaseStoreSymlinkFile.GetTargetPath.
// Source: https://github.com/nzbdav-dev/nzbdav
//
// Computes the canonical .ids/<a>/<b>/<c>/<d>/<e>/<guid> path layout that
// nzbdav's WebDAV layer serves for each file id. The five-char prefix
// matches GuidExtensions.GetFiveLengthPrefix — first five hex chars of the
// (lowercase) GUID. This layout is fixed by the nzbdav WebDAV resolver
// (DatabaseStoreIdsCollection, which only enumerates "0123456789abcdef"),
// so it is stable across nzbdav releases.

namespace Migrator.Vendored;

public static class DavSymlinkPath
{
    public static string GetTargetPath(Guid davItemId, string mountDir, char? pathSeparator = null)
    {
        var sep = pathSeparator ?? Path.DirectorySeparatorChar;
        var prefix = davItemId.ToString().AsSpan(0, 5);
        var parts = new List<string>(8) { mountDir, ".ids" };
        foreach (var c in prefix) parts.Add(c.ToString());
        parts.Add(davItemId.ToString());
        return string.Join(sep, parts);
    }
}
