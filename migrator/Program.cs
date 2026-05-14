using Migrator.Commands;
using Spectre.Console.Cli;

var app = new CommandApp();
app.Configure(config =>
{
    config.SetApplicationName("migrator");
    config.AddCommand<BuildMapCommand>("build-map")
        .WithDescription("Build a migration-map.json by joining altmount.file_health to existing nzbdav DavItems (use after a bulk-import).");
    config.AddCommand<RewriteSymlinksCommand>("rewrite-symlinks")
        .WithDescription("Walk a library tree and rewrite altmount symlink targets to the new nzbdav .ids/<...> paths.");
});

return await app.RunAsync(args);
