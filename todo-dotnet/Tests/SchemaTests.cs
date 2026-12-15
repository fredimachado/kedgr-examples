using Microsoft.EntityFrameworkCore;
using Microsoft.EntityFrameworkCore.Infrastructure;
using Microsoft.EntityFrameworkCore.Migrations;
using Npgsql;

namespace Todo.Tests;

[Collection(ServiceCollection.Name)]
public sealed class SchemaTests
{
    private readonly ServiceFixture _services;

    public SchemaTests(ServiceFixture services) => _services = services;

    [Fact]
    public async Task MigrationCanRunTwiceWithoutChangingRows()
    {
        await using var database = await IsolatedDatabase.CreateAsync(_services.PostgresConnectionString);

        var first = await MigrateProcess.RunAsync(database.ConnectionString);
        Assert.Equal(0, first.ExitCode);

        await using (var conn = new NpgsqlConnection(database.ConnectionString))
        {
            await conn.OpenAsync();
            await using var insert = new NpgsqlCommand(
                "INSERT INTO todos (title) VALUES ('keep-me') RETURNING id, title, done",
                conn);
            await using var reader = await insert.ExecuteReaderAsync();
            Assert.True(await reader.ReadAsync());
            var id = reader.GetInt64(0);
            var title = reader.GetString(1);
            var done = reader.GetBoolean(2);
            await reader.CloseAsync();

            var second = await MigrateProcess.RunAsync(database.ConnectionString);
            Assert.Equal(0, second.ExitCode);

            await using var select = new NpgsqlCommand(
                "SELECT id, title, done FROM todos WHERE id = @id",
                conn);
            select.Parameters.AddWithValue("id", id);
            await using var after = await select.ExecuteReaderAsync();
            Assert.True(await after.ReadAsync());
            Assert.Equal(id, after.GetInt64(0));
            Assert.Equal(title, after.GetString(1));
            Assert.Equal(done, after.GetBoolean(2));
            Assert.False(await after.ReadAsync());
        }
    }

    [Fact]
    public async Task ConcurrentMigratorsProduceOneSchema()
    {
        await using var database = await IsolatedDatabase.CreateAsync(_services.PostgresConnectionString);

        var first = MigrateProcess.RunAsync(database.ConnectionString);
        var second = MigrateProcess.RunAsync(database.ConnectionString);
        var results = await Task.WhenAll(first, second);

        Assert.All(results, r => Assert.Equal(0, r.ExitCode));

        await using var conn = new NpgsqlConnection(database.ConnectionString);
        await conn.OpenAsync();

        await using (var history = new NpgsqlCommand(
            """
            SELECT COUNT(*) FROM "__EFMigrationsHistory"
            """,
            conn))
        {
            var applied = (long)(await history.ExecuteScalarAsync())!;
            Assert.Equal(2, applied);
        }

        await using (var table = new NpgsqlCommand(
            """
            SELECT COUNT(*) FROM information_schema.tables
            WHERE table_schema = 'public' AND table_name = 'todos'
            """,
            conn))
        {
            var tables = (long)(await table.ExecuteScalarAsync())!;
            Assert.Equal(1, tables);
        }

        await using var probe = new NpgsqlCommand(
            "INSERT INTO todos (title) VALUES ('concurrent-ok') RETURNING id",
            conn);
        var id = await probe.ExecuteScalarAsync();
        Assert.NotNull(id);
    }

    [Fact]
    public async Task ConcurrentMigratorsCreateOneDatabase()
    {
        await using var database = IsolatedDatabase.Uncreated(_services.PostgresConnectionString);

        var runs = Enumerable.Range(0, 4)
            .Select(_ => MigrateProcess.RunAsync(database.ConnectionString))
            .ToArray();
        var results = await Task.WhenAll(runs);

        Assert.All(results, r => Assert.Equal(0, r.ExitCode));

        await using (var admin = new NpgsqlConnection(_services.PostgresConnectionString))
        {
            await admin.OpenAsync();
            await using var dbCount = new NpgsqlCommand(
                "SELECT COUNT(*) FROM pg_database WHERE datname = @name",
                admin);
            dbCount.Parameters.AddWithValue("name", database.DatabaseName);
            Assert.Equal(1L, (long)(await dbCount.ExecuteScalarAsync())!);
        }

        await using var conn = new NpgsqlConnection(database.ConnectionString);
        await conn.OpenAsync();

        await using (var history = new NpgsqlCommand(
            """
            SELECT COUNT(*) FROM "__EFMigrationsHistory"
            """,
            conn))
        {
            Assert.Equal(2L, (long)(await history.ExecuteScalarAsync())!);
        }

        await using (var index = new NpgsqlCommand(
            """
            SELECT COUNT(*) FROM pg_indexes
            WHERE schemaname = 'public' AND tablename = 'todos' AND indexname = 'todos_done_updated_at_idx'
            """,
            conn))
        {
            Assert.Equal(1L, (long)(await index.ExecuteScalarAsync())!);
        }
    }

    [Fact]
    public async Task DatabaseEnforcesTitleLength()
    {
        await using var database = await IsolatedDatabase.CreateAsync(_services.PostgresConnectionString);
        var migrate = await MigrateProcess.RunAsync(database.ConnectionString);
        Assert.Equal(0, migrate.ExitCode);

        await using var conn = new NpgsqlConnection(database.ConnectionString);
        await conn.OpenAsync();

        await Assert.ThrowsAsync<PostgresException>(async () =>
        {
            await using var empty = new NpgsqlCommand(
                "INSERT INTO todos (title) VALUES ('')",
                conn);
            await empty.ExecuteNonQueryAsync();
        });

        var tooLong = new string('x', 201);
        await Assert.ThrowsAsync<PostgresException>(async () =>
        {
            await using var cmd = new NpgsqlCommand(
                "INSERT INTO todos (title) VALUES (@title)",
                conn);
            cmd.Parameters.AddWithValue("title", tooLong);
            await cmd.ExecuteNonQueryAsync();
        });

        var ok = new string('y', 200);
        await using (var cmd = new NpgsqlCommand(
            "INSERT INTO todos (title) VALUES (@title) RETURNING id",
            conn))
        {
            cmd.Parameters.AddWithValue("title", ok);
            var id = await cmd.ExecuteScalarAsync();
            Assert.NotNull(id);
        }
    }

    [Fact]
    public async Task TheSecondMigrationKeepsRowsAndAddsTheIndex()
    {
        await using var database = await IsolatedDatabase.CreateAsync(_services.PostgresConnectionString);

        var options = new DbContextOptionsBuilder<TodoDbContext>()
            .UseNpgsql(database.ConnectionString)
            .Options;
        await using (var db = new TodoDbContext(options))
        {
            await db.GetService<IMigrator>().MigrateAsync("20261127092609_CreateTodos");
        }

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

        var migrate = await MigrateProcess.RunAsync(database.ConnectionString);
        Assert.Equal(0, migrate.ExitCode);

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

        var indexDefs = new List<string>();
        await using (var indexQuery = new NpgsqlCommand(
            """
            SELECT indexdef FROM pg_indexes
            WHERE schemaname = 'public' AND tablename = 'todos' AND indexname = 'todos_done_updated_at_idx'
            """,
            conn))
        {
            await using var indexReader = await indexQuery.ExecuteReaderAsync();
            while (await indexReader.ReadAsync())
            {
                indexDefs.Add(indexReader.GetString(0));
            }
        }

        var indexDef = Assert.Single(indexDefs);
        Assert.EndsWith("WHERE done", indexDef, StringComparison.Ordinal);
    }

    [Fact]
    public async Task TheBuildKnowsTwoMigrationsInOrder()
    {
        var options = new DbContextOptionsBuilder<TodoDbContext>()
            .UseNpgsql(_services.PostgresConnectionString)
            .Options;
        await using var db = new TodoDbContext(options);

        var migrations = db.Database.GetMigrations().ToArray();

        Assert.Equal(2, migrations.Length);
        Assert.Equal("20261127092609_CreateTodos", migrations[0]);
        Assert.EndsWith("_AddDoneUpdatedAtIndex", migrations[1], StringComparison.Ordinal);
    }
}

internal sealed class IsolatedDatabase : IAsyncDisposable
{
    private readonly string _adminConnectionString;
    private readonly string _databaseName;

    private IsolatedDatabase(string adminConnectionString, string databaseName, string connectionString)
    {
        _adminConnectionString = adminConnectionString;
        _databaseName = databaseName;
        ConnectionString = connectionString;
    }

    public string DatabaseName => _databaseName;

    public string ConnectionString { get; }

    public static IsolatedDatabase Uncreated(string adminConnectionString)
    {
        var name = "todo_" + Guid.NewGuid().ToString("N");
        var builder = new NpgsqlConnectionStringBuilder(adminConnectionString)
        {
            Database = name,
        };
        return new IsolatedDatabase(adminConnectionString, name, builder.ConnectionString);
    }

    public static async Task<IsolatedDatabase> CreateAsync(string adminConnectionString)
    {
        var name = "todo_" + Guid.NewGuid().ToString("N");
        await using (var conn = new NpgsqlConnection(adminConnectionString))
        {
            await conn.OpenAsync();
            await using var create = new NpgsqlCommand(
                $"CREATE DATABASE \"{name}\"",
                conn);
            await create.ExecuteNonQueryAsync();
        }

        var builder = new NpgsqlConnectionStringBuilder(adminConnectionString)
        {
            Database = name,
        };
        return new IsolatedDatabase(adminConnectionString, name, builder.ConnectionString);
    }

    public async ValueTask DisposeAsync()
    {
        await using var conn = new NpgsqlConnection(_adminConnectionString);
        await conn.OpenAsync();
        await using (var terminate = new NpgsqlCommand(
            """
            SELECT pg_terminate_backend(pid)
            FROM pg_stat_activity
            WHERE datname = @name AND pid <> pg_backend_pid()
            """,
            conn))
        {
            terminate.Parameters.AddWithValue("name", _databaseName);
            await terminate.ExecuteNonQueryAsync();
        }

        await using var drop = new NpgsqlCommand(
            $"DROP DATABASE IF EXISTS \"{_databaseName}\"",
            conn);
        await drop.ExecuteNonQueryAsync();
    }
}
