using System.Data;
using Microsoft.EntityFrameworkCore;
using Microsoft.EntityFrameworkCore.Infrastructure;
using Microsoft.EntityFrameworkCore.Migrations;
using Microsoft.EntityFrameworkCore.Storage;
using Npgsql;

internal static class MigrateCommand
{
    internal const string ConnectionStringName = "ConnectionStrings:tododb";
    internal const string EmptySchema = "none";
    internal const string Usage = "usage: migrate [version | down-to <target>]";

    // Npgsql's EF Core migration lock is transaction-scoped (LOCK TABLE "__EFMigrationsHistory")
    // and releases between migrations, letting concurrent migrators race on the second migration.
    // Hold a session-scoped advisory lock on the same connection EF migrates through (same key as Go's migrator),
    // so losing the session ends the lock and the migration together.
    private const long MigrationLockKey = 7_461_209_315L;

    internal static async Task<int> RunAsync(
        string[] arguments,
        IConfiguration configuration,
        CancellationToken cancellationToken)
    {
        var request = Parse(arguments);
        if (request is null)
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
            switch (request)
            {
                case Request.Apply:
                    await EnsureDatabaseExistsAsync(connectionString, cancellationToken);
                    return await WithMigrationLockAsync(
                        connectionString,
                        async db =>
                        {
                            await db.Database.MigrateAsync(cancellationToken);
                            return 0;
                        },
                        cancellationToken);

                case Request.Version:
                    // Kedgr reads stdout and stderr together as the schema state, so write only this line.
                    await using (var db = CreateContext(connectionString))
                    {
                        var applied = await db.Database.GetAppliedMigrationsAsync(cancellationToken);
                        await Console.Out.WriteLineAsync(applied.LastOrDefault() ?? EmptySchema);
                        return 0;
                    }

                case Request.DownTo(var target):
                    return await WithMigrationLockAsync(
                        connectionString,
                        db => DownToAsync(db, target, cancellationToken),
                        cancellationToken);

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

    private static TodoDbContext CreateContext(string connectionString) =>
        new(new DbContextOptionsBuilder<TodoDbContext>()
            .UseNpgsql(connectionString)
            .Options);

    private static async Task EnsureDatabaseExistsAsync(
        string connectionString,
        CancellationToken cancellationToken)
    {
        await using var db = CreateContext(connectionString);
        var creator = db.GetService<IRelationalDatabaseCreator>();
        if (await creator.ExistsAsync(cancellationToken))
        {
            return;
        }

        try
        {
            await creator.CreateAsync(cancellationToken);
        }
        catch (PostgresException ex) when (ex.SqlState == PostgresErrorCodes.DuplicateDatabase)
        {
            // Another concurrent migrator created the database between ExistsAsync and CreateAsync.
        }
    }

    private static async Task<int> DownToAsync(
        TodoDbContext db,
        string target,
        CancellationToken cancellationToken)
    {
        var applied = (await db.Database.GetAppliedMigrationsAsync(cancellationToken)).ToArray();
        var known = db.Database.GetMigrations();

        // IMigrator.MigrateAsync ignores applied rows this build does not know; refuse before changing the schema.
        var unknown = applied.Except(known, StringComparer.Ordinal).FirstOrDefault();
        if (unknown is not null)
        {
            await Console.Error.WriteLineAsync(
                $"down-to: the database has migration {unknown}, which this image does not know; run down-to from the newer image");
            return 1;
        }

        // IMigrator.MigrateAsync moves forward to ahead targets and accepts short or differently cased names.
        int reverted;
        if (string.Equals(target, EmptySchema, StringComparison.Ordinal))
        {
            reverted = applied.Length;
        }
        else
        {
            var targetIndex = Array.FindIndex(applied, id => string.Equals(id, target, StringComparison.Ordinal));
            if (targetIndex < 0)
            {
                await Console.Error.WriteLineAsync($"down-to: {target} is not an applied migration");
                return 1;
            }

            reverted = applied.Length - 1 - targetIndex;
        }

        await db.GetService<IMigrator>().MigrateAsync(
            string.Equals(target, EmptySchema, StringComparison.Ordinal) ? Migration.InitialDatabase : target,
            cancellationToken);
        await Console.Out.WriteLineAsync($"version {target} (reverted {reverted})");
        return 0;
    }

    private static async Task<int> WithMigrationLockAsync(
        string connectionString,
        Func<TodoDbContext, Task<int>> action,
        CancellationToken cancellationToken)
    {
        var lockBuilder = new NpgsqlConnectionStringBuilder(connectionString)
        {
            Pooling = false,
        };
        await using var connection = new NpgsqlConnection(lockBuilder.ConnectionString);
        await connection.OpenAsync(cancellationToken);

        await using (var lockCommand = new NpgsqlCommand("SELECT pg_advisory_lock(@key)", connection))
        {
            lockCommand.Parameters.AddWithValue("key", MigrationLockKey);
            await lockCommand.ExecuteNonQueryAsync(cancellationToken);
        }

        try
        {
            var options = new DbContextOptionsBuilder<TodoDbContext>()
                .UseNpgsql(connection)
                .Options;
            await using var db = new TodoDbContext(options);
            return await action(db);
        }
        finally
        {
            if (connection.State == ConnectionState.Open)
            {
                try
                {
                    await using var unlockCommand = new NpgsqlCommand("SELECT pg_advisory_unlock(@key)", connection);
                    unlockCommand.Parameters.AddWithValue("key", MigrationLockKey);
                    await unlockCommand.ExecuteNonQueryAsync(CancellationToken.None);
                }
                catch (Exception)
                {
                    // Pooling is disabled, so closing the connection releases the session advisory lock.
                }
            }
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
