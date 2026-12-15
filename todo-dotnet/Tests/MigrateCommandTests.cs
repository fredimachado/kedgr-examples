using Microsoft.EntityFrameworkCore;
using Microsoft.EntityFrameworkCore.Infrastructure;
using Microsoft.EntityFrameworkCore.Migrations;
using Npgsql;

namespace Todo.Tests;

[Collection(ServiceCollection.Name)]
public sealed class MigrateCommandTests
{
    private readonly ServiceFixture _services;

    public MigrateCommandTests(ServiceFixture services) => _services = services;

    [Fact]
    public async Task MigrateWithoutAConnectionStringNamesTheSetting()
    {
        var result = await MigrateProcess.RunAsync("");

        Assert.Equal(1, result.ExitCode);
        Assert.Equal("", result.StdOut);
        Assert.Contains(MigrateCommand.ConnectionStringName, result.StdErr);
    }

    [Fact]
    public async Task VersionPrintsNoneForADatabaseNeverMigratedAndCreatesNothing()
    {
        await using var database = await IsolatedDatabase.CreateAsync(_services.PostgresConnectionString);

        var result = await MigrateProcess.RunAsync(database.ConnectionString, ["version"]);

        Assert.Equal(0, result.ExitCode);
        Assert.Equal("none" + Environment.NewLine, result.StdOut);
        Assert.Equal("", result.StdErr);

        await using var conn = new NpgsqlConnection(database.ConnectionString);
        await conn.OpenAsync();
        await using var check = new NpgsqlCommand(
            """SELECT to_regclass('"__EFMigrationsHistory"')::text""",
            conn);
        var historyTable = await check.ExecuteScalarAsync();
        Assert.Equal(DBNull.Value, historyTable);
    }

    [Fact]
    public async Task VersionOnAMissingDatabasePrintsNoneAndCreatesNothing()
    {
        await using var database = IsolatedDatabase.Uncreated(_services.PostgresConnectionString);

        var result = await MigrateProcess.RunAsync(database.ConnectionString, ["version"]);

        Assert.Equal(0, result.ExitCode);
        Assert.Equal("none" + Environment.NewLine, result.StdOut);
        Assert.Equal("", result.StdErr);

        await using var admin = new NpgsqlConnection(_services.PostgresConnectionString);
        await admin.OpenAsync();
        await using var check = new NpgsqlCommand(
            "SELECT COUNT(*) FROM pg_database WHERE datname = @name",
            admin);
        check.Parameters.AddWithValue("name", database.DatabaseName);
        Assert.Equal(0L, (long)(await check.ExecuteScalarAsync())!);
    }

    [Fact]
    public async Task MigrateCreatesAMissingDatabase()
    {
        await using var database = IsolatedDatabase.Uncreated(_services.PostgresConnectionString);

        var migrate = await MigrateProcess.RunAsync(database.ConnectionString);

        Assert.Equal(0, migrate.ExitCode);
        Assert.Equal("", migrate.StdErr);

        var version = await MigrateProcess.RunAsync(database.ConnectionString, ["version"]);
        Assert.Equal(0, version.ExitCode);
        Assert.Equal(GetKnownMigrations().Last() + Environment.NewLine, version.StdOut);
        Assert.Equal("", version.StdErr);

        await using var conn = new NpgsqlConnection(database.ConnectionString);
        await conn.OpenAsync();
        await using var history = new NpgsqlCommand(
            """SELECT COUNT(*) FROM "__EFMigrationsHistory" """,
            conn);
        Assert.Equal(2L, (long)(await history.ExecuteScalarAsync())!);
    }

    [Fact]
    public async Task VersionPrintsTheLastAppliedMigration()
    {
        await using var database = await IsolatedDatabase.CreateAsync(_services.PostgresConnectionString);

        var apply = await MigrateProcess.RunAsync(database.ConnectionString);
        Assert.Equal(0, apply.ExitCode);

        var options = new DbContextOptionsBuilder<TodoDbContext>()
            .UseNpgsql(database.ConnectionString)
            .Options;
        await using var db = new TodoDbContext(options);
        var newest = db.Database.GetMigrations().Last();

        var version = await MigrateProcess.RunAsync(database.ConnectionString, ["version"]);

        Assert.Equal(0, version.ExitCode);
        Assert.Equal(newest + Environment.NewLine, version.StdOut);
        Assert.Equal("", version.StdErr);
    }

    public static TheoryData<string[]> InvalidSubcommands =>
    [
        ["bogus"],
        ["version", "extra"],
        ["down-to"],
        ["down-to", "a", "b"],
    ];

    [Theory]
    [MemberData(nameof(InvalidSubcommands))]
    public async Task OtherMigrateWordsPrintUsageAndExit2(string[] subcommand)
    {
        await using var database = await IsolatedDatabase.CreateAsync(_services.PostgresConnectionString);

        var result = await MigrateProcess.RunAsync(database.ConnectionString, subcommand);

        Assert.Equal(2, result.ExitCode);
        Assert.Equal("", result.StdOut);
        Assert.Contains(MigrateCommand.Usage, result.StdErr);
    }

    [Fact]
    public async Task UsageComesBeforeTheConnectionString()
    {
        var result = await MigrateProcess.RunAsync("", ["bogus"]);

        Assert.Equal(2, result.ExitCode);
        Assert.Equal("", result.StdOut);
        Assert.Contains(MigrateCommand.Usage, result.StdErr);
    }

    [Fact]
    public async Task DownToAnEarlierMigrationKeepsTheRowsThatSchemaHolds()
    {
        var first = GetKnownMigrations()[0];
        await using var database = await IsolatedDatabase.CreateAsync(_services.PostgresConnectionString);

        var apply = await MigrateProcess.RunAsync(database.ConnectionString);
        Assert.Equal(0, apply.ExitCode);

        await using var conn = new NpgsqlConnection(database.ConnectionString);
        await conn.OpenAsync();

        await using var insert = new NpgsqlCommand(
            "INSERT INTO todos (title, done) VALUES ('keep-me', true) RETURNING id, title, done, created_at, updated_at",
            conn);
        await using var reader = await insert.ExecuteReaderAsync();
        Assert.True(await reader.ReadAsync());
        var id = reader.GetInt64(0);
        var title = reader.GetString(1);
        var done = reader.GetBoolean(2);
        var createdAt = reader.GetFieldValue<DateTimeOffset>(3);
        var updatedAt = reader.GetFieldValue<DateTimeOffset>(4);
        await reader.CloseAsync();

        var revert = await MigrateProcess.RunAsync(database.ConnectionString, ["down-to", first]);

        Assert.Equal(0, revert.ExitCode);
        Assert.Equal($"version {first} (reverted 1)" + Environment.NewLine, revert.StdOut);
        Assert.Equal("", revert.StdErr);

        await using (var select = new NpgsqlCommand(
            "SELECT id, title, done, created_at, updated_at FROM todos WHERE id = @id",
            conn))
        {
            select.Parameters.AddWithValue("id", id);
            await using var after = await select.ExecuteReaderAsync();
            Assert.True(await after.ReadAsync());
            Assert.Equal(id, after.GetInt64(0));
            Assert.Equal(title, after.GetString(1));
            Assert.Equal(done, after.GetBoolean(2));
            Assert.Equal(createdAt, after.GetFieldValue<DateTimeOffset>(3));
            Assert.Equal(updatedAt, after.GetFieldValue<DateTimeOffset>(4));
            Assert.False(await after.ReadAsync());
        }

        await using (var checkIndex = new NpgsqlCommand(
            "SELECT to_regclass('todos_done_updated_at_idx')::text",
            conn))
        {
            Assert.Equal(DBNull.Value, await checkIndex.ExecuteScalarAsync());
        }

        var version = await MigrateProcess.RunAsync(database.ConnectionString, ["version"]);
        Assert.Equal(0, version.ExitCode);
        Assert.Equal(first + Environment.NewLine, version.StdOut);
        Assert.Equal("", version.StdErr);
    }

    [Fact]
    public async Task DownToNoneLeavesTheSchemaVersionCallsNone()
    {
        var newest = GetKnownMigrations().Last();
        await using var database = await IsolatedDatabase.CreateAsync(_services.PostgresConnectionString);

        var apply = await MigrateProcess.RunAsync(database.ConnectionString);
        Assert.Equal(0, apply.ExitCode);

        var revert = await MigrateProcess.RunAsync(database.ConnectionString, ["down-to", "none"]);

        Assert.Equal(0, revert.ExitCode);
        Assert.Equal("version none (reverted 2)" + Environment.NewLine, revert.StdOut);
        Assert.Equal("", revert.StdErr);

        var version = await MigrateProcess.RunAsync(database.ConnectionString, ["version"]);
        Assert.Equal(0, version.ExitCode);
        Assert.Equal("none" + Environment.NewLine, version.StdOut);
        Assert.Equal("", version.StdErr);

        await using (var conn = new NpgsqlConnection(database.ConnectionString))
        {
            await conn.OpenAsync();
            await using var checkTable = new NpgsqlCommand(
                "SELECT to_regclass('todos')::text",
                conn);
            Assert.Equal(DBNull.Value, await checkTable.ExecuteScalarAsync());
        }

        var reapply = await MigrateProcess.RunAsync(database.ConnectionString);
        Assert.Equal(0, reapply.ExitCode);

        var versionAfterReapply = await MigrateProcess.RunAsync(database.ConnectionString, ["version"]);
        Assert.Equal(0, versionAfterReapply.ExitCode);
        Assert.Equal(newest + Environment.NewLine, versionAfterReapply.StdOut);
        Assert.Equal("", versionAfterReapply.StdErr);
    }

    public static TheoryData<string> UnappliedTargets()
    {
        var migrations = GetKnownMigrations();
        return
        [
            migrations[1],
            "nope",
            "CreateTodos",
            migrations[0].ToLowerInvariant(),
        ];
    }

    [Theory]
    [MemberData(nameof(UnappliedTargets))]
    public async Task DownToRefusesATargetThatIsNotApplied(string target)
    {
        var first = GetKnownMigrations()[0];
        await using var database = await IsolatedDatabase.CreateAsync(_services.PostgresConnectionString);

        var options = new DbContextOptionsBuilder<TodoDbContext>()
            .UseNpgsql(database.ConnectionString)
            .Options;
        await using (var db = new TodoDbContext(options))
        {
            await db.GetService<IMigrator>().MigrateAsync(first);
        }

        var revert = await MigrateProcess.RunAsync(database.ConnectionString, ["down-to", target]);

        Assert.Equal(1, revert.ExitCode);
        Assert.Equal("", revert.StdOut);
        Assert.Equal($"down-to: {target} is not an applied migration" + Environment.NewLine, revert.StdErr);

        var version = await MigrateProcess.RunAsync(database.ConnectionString, ["version"]);
        Assert.Equal(0, version.ExitCode);
        Assert.Equal(first + Environment.NewLine, version.StdOut);
        Assert.Equal("", version.StdErr);
    }

    [Fact]
    public async Task DownToRefusesADatabaseNewerThanTheBuild()
    {
        const string futureMigration = "99990101000000_FromTheFuture";
        var first = GetKnownMigrations()[0];
        await using var database = await IsolatedDatabase.CreateAsync(_services.PostgresConnectionString);

        var apply = await MigrateProcess.RunAsync(database.ConnectionString);
        Assert.Equal(0, apply.ExitCode);

        await using var conn = new NpgsqlConnection(database.ConnectionString);
        await conn.OpenAsync();

        string productVersion;
        await using (var readVersion = new NpgsqlCommand(
            """SELECT "ProductVersion" FROM "__EFMigrationsHistory" LIMIT 1""",
            conn))
        {
            productVersion = (string)(await readVersion.ExecuteScalarAsync())!;
        }

        await using (var insertFuture = new NpgsqlCommand(
            """INSERT INTO "__EFMigrationsHistory" ("MigrationId", "ProductVersion") VALUES (@id, @version)""",
            conn))
        {
            insertFuture.Parameters.AddWithValue("id", futureMigration);
            insertFuture.Parameters.AddWithValue("version", productVersion);
            await insertFuture.ExecuteNonQueryAsync();
        }

        var revert = await MigrateProcess.RunAsync(database.ConnectionString, ["down-to", first]);

        Assert.Equal(1, revert.ExitCode);
        Assert.Equal("", revert.StdOut);
        Assert.Equal(
            $"down-to: the database has migration {futureMigration}, which this image does not know; run down-to from the newer image" + Environment.NewLine,
            revert.StdErr);

        await using (var countHistory = new NpgsqlCommand(
            """SELECT COUNT(*) FROM "__EFMigrationsHistory" """,
            conn))
        {
            Assert.Equal(3L, (long)(await countHistory.ExecuteScalarAsync())!);
        }

        await using (var checkIndex = new NpgsqlCommand(
            "SELECT to_regclass('todos_done_updated_at_idx')::text",
            conn))
        {
            Assert.Equal("todos_done_updated_at_idx", await checkIndex.ExecuteScalarAsync());
        }
    }

    private static string[] GetKnownMigrations()
    {
        var options = new DbContextOptionsBuilder<TodoDbContext>()
            .UseNpgsql("Host=localhost")
            .Options;
        using var db = new TodoDbContext(options);
        return db.Database.GetMigrations().ToArray();
    }
}
