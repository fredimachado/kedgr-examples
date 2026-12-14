using Microsoft.EntityFrameworkCore;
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
}
