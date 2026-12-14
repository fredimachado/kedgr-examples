using Microsoft.EntityFrameworkCore;

internal static class MigrateCommand
{
    internal const string ConnectionStringName = "ConnectionStrings:tododb";
    internal const string EmptySchema = "none";
    internal const string Usage = "usage: migrate [version | down-to <target>]";

    internal static async Task<int> RunAsync(
        string[] arguments,
        IConfiguration configuration,
        CancellationToken cancellationToken)
    {
        var request = Parse(arguments);
        if (request is null or Request.DownTo)
        {
            await Console.Error.WriteLineAsync(Usage);
            return 2;
        }

        var connectionString = configuration[ConnectionStringName];
        if (string.IsNullOrWhiteSpace(connectionString))
        {
            await Console.Error.WriteLineAsync($"Missing required configuration setting '{ConnectionStringName}'.");
            return 1;
        }

        try
        {
            var options = new DbContextOptionsBuilder<TodoDbContext>()
                .UseNpgsql(connectionString)
                .Options;

            await using var db = new TodoDbContext(options);
            switch (request)
            {
                case Request.Apply:
                    await db.Database.MigrateAsync(cancellationToken);
                    return 0;

                case Request.Version:
                    // Kedgr reads stdout and stderr together as the schema state, so write only this line.
                    var applied = await db.Database.GetAppliedMigrationsAsync(cancellationToken);
                    await Console.Out.WriteLineAsync(applied.LastOrDefault() ?? EmptySchema);
                    return 0;

                default:
                    throw new InvalidOperationException($"Unhandled migrate request: {request.GetType().Name}.");
            }
        }
        catch (Exception ex)
        {
            // Never echo the connection string; report the failure class only.
            await Console.Error.WriteLineAsync($"Migration failed: {ex.GetType().Name}: {ex.Message}");
            return 1;
        }
    }

    private static Request? Parse(string[] arguments) => arguments switch
    {
        [] => new Request.Apply(),
        ["version"] => new Request.Version(),
        ["down-to", { Length: > 0 } target] => new Request.DownTo(target),
        _ => null,
    };

    private abstract record Request
    {
        public sealed record Apply : Request;
        public sealed record Version : Request;
        public sealed record DownTo(string Target) : Request;
    }
}
