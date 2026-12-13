using System.Data;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using Microsoft.Data.SqlClient;
using Xunit;

namespace Azure.Sql.AgentMemory.Tests;

public sealed class SqlFactAttribute : FactAttribute
{
    public SqlFactAttribute()
    {
        if (string.IsNullOrWhiteSpace(Environment.GetEnvironmentVariable("SQL_MEMORY_TEST_DOTNET_CONNECTION_STRING")))
            Skip = "Requires SQL_MEMORY_TEST_DOTNET_CONNECTION_STRING for a disposable vector/full-text SQL database.";
    }
}

public sealed class CrossLanguageFactAttribute : FactAttribute
{
    public CrossLanguageFactAttribute()
    {
        if (string.IsNullOrWhiteSpace(Environment.GetEnvironmentVariable("SQL_MEMORY_TEST_DOTNET_CONNECTION_STRING"))
            || string.IsNullOrWhiteSpace(Environment.GetEnvironmentVariable("SQL_MEMORY_TEST_CROSS_SCOPE")))
            Skip = "Requires a Python-prepared SQL_MEMORY_TEST_CROSS_SCOPE and the .NET SQL test connection.";
    }
}

[CollectionDefinition("SQL integration", DisableParallelization = true)]
public sealed class SqlIntegrationCollection;

[Collection("SQL integration")]
public sealed partial class IntegrationTests
{
    internal sealed class DeterministicEmbeddings : IEmbeddingProvider
    {
        public ValueTask<ReadOnlyMemory<float>> EmbedAsync(string text, CancellationToken cancellationToken = default)
        {
            cancellationToken.ThrowIfCancellationRequested();
            var hash = SHA256.HashData(Encoding.UTF8.GetBytes(text));
            var vector = Enumerable.Range(0, SqlMemoryClient.Dimensions)
                .Select(index => (hash[index % hash.Length] - 127.5f) / 128f).ToArray();
            return ValueTask.FromResult<ReadOnlyMemory<float>>(vector);
        }
    }

    private sealed class Store : IAsyncDisposable
    {
        public required string ConnectionString { get; init; }
        public required SqlMemoryClient Client { get; init; }
        public MemoryScope Scope { get; } = new("sdk-dotnet-" + Guid.NewGuid(), "alice");

        public static async Task<Store> CreateAsync()
        {
            var connectionString = Environment.GetEnvironmentVariable("SQL_MEMORY_TEST_DOTNET_CONNECTION_STRING")
                ?? throw new InvalidOperationException("Missing test database configuration.");
            var store = new Store
            {
                ConnectionString = connectionString,
                Client = SqlMemoryClient.Connect(connectionString, new DeterministicEmbeddings(), "integration-sha256-v1")
            };
            await store.Client.CreateMemoryStoreAsync(store.Scope);
            return store;
        }

        public async Task<SqlConnection> OpenScopedAsync(string? user = null)
        {
            var connection = new SqlConnection(ConnectionString);
            try
            {
                await connection.OpenAsync();
                using var command = new SqlCommand(
                    "EXEC sys.sp_set_session_context @key=N'agent_memory_tenant', @value=@tenant;" +
                    "EXEC sys.sp_set_session_context @key=N'agent_memory_user', @value=@user;", connection);
                command.Parameters.Add(new SqlParameter("@tenant", SqlDbType.NVarChar, 128) { Value = Scope.TenantId });
                command.Parameters.Add(new SqlParameter("@user", SqlDbType.NVarChar, 128) { Value = user ?? Scope.UserId });
                await command.ExecuteNonQueryAsync();
                return connection;
            }
            catch
            {
                await connection.DisposeAsync();
                throw;
            }
        }

        public async ValueTask DisposeAsync()
        {
            await using var connection = await OpenScopedAsync();
            using var command = new SqlCommand(
                "DELETE FROM agent_memory.memory_sources WHERE tenant_id=@tenant AND user_id=@user;" +
                "DELETE FROM agent_memory.tags WHERE tenant_id=@tenant AND user_id=@user;" +
                "DELETE FROM agent_memory.conflict_links WHERE tenant_id=@tenant AND user_id=@user;" +
                "DELETE FROM agent_memory.memories WHERE tenant_id=@tenant AND user_id=@user;" +
                "DELETE FROM agent_memory.summaries WHERE tenant_id=@tenant AND user_id=@user;" +
                "DELETE FROM agent_memory.turns WHERE tenant_id=@tenant AND user_id=@user;", connection);
            command.Parameters.Add(new SqlParameter("@tenant", SqlDbType.NVarChar, 128) { Value = Scope.TenantId });
            command.Parameters.Add(new SqlParameter("@user", SqlDbType.NVarChar, 128) { Value = Scope.UserId });
            await command.ExecuteNonQueryAsync();
        }
    }

    [SqlFact]
    [Trait("Category", "Integration")]
    public async Task UpsertThreadHybridSearchAndMemoryPagesRoundTrip()
    {
        await using var store = await Store.CreateAsync();
        var turn = new Turn("user", "I prefer jasmine tea.");
        await store.Client.AppendTurnsAsync(store.Scope, "thread", [turn, new("assistant", "Noted.")]);
        var memory = new Memory
        {
            Content = "The user prefers jasmine tea.", ThreadId = "thread",
            Tags = ["diet"], SourceTurnIds = [turn.TurnId]
        };
        await store.Client.UpsertMemoryAsync(store.Scope, memory);
        memory = memory with { Content = "The user prefers jasmine tea with toast." };
        await store.Client.UpsertMemoryAsync(store.Scope, memory);
        var rows = await store.Client.GetMemoriesAsync(store.Scope, tag: "diet");
        Assert.Equal(memory.Content, Assert.Single(rows).Content);
        Assert.Empty(await store.Client.GetMemoriesAsync(store.Scope, afterId: checked((int)rows[0].Id)));
        var history = await store.Client.GetThreadAsync(store.Scope, "thread", limit: 1);
        Assert.Equal(turn.Content, Assert.Single(history).Content);
        Assert.Equal("Noted.", Assert.Single(await store.Client.GetThreadAsync(
            store.Scope, "thread", afterId: history[0].Id)).Content);
        var hits = await store.Client.SearchAsync(store.Scope, memory.Content, new() { Tag = "diet", Kind = "fact" });
        var hit = Assert.Single(hits);
        double expected = 0;
        foreach (var key in new[] { "vector_rank", "lexical_rank" })
            if (hit[key] is not null)
                expected += 1.0 / (60 + Convert.ToInt64(hit[key]));
        Assert.InRange(Math.Abs(Convert.ToDouble(hit["score"]) - expected), 0, 1e-6);
        Assert.Empty(await store.Client.GetMemoriesAsync(new(store.Scope.TenantId, "bob")));
        Assert.Empty(await store.Client.SearchAsync(new(store.Scope.TenantId, "bob"), memory.Content));
    }

    [SqlFact]
    [Trait("Category", "Integration")]
    public async Task DeploymentReapplicationPreservesDataAndTurnIdsAreImmutable()
    {
        await using var store = await Store.CreateAsync();
        var turn = new Turn("user", "original");
        await store.Client.AppendTurnsAsync(store.Scope, "retry-thread", [turn]);
        await store.Client.CreateMemoryStoreAsync(store.Scope);
        await store.Client.AppendTurnsAsync(store.Scope, "retry-thread", [turn]);
        Assert.Single(await store.Client.GetThreadAsync(store.Scope, "retry-thread"));
        var error = await Assert.ThrowsAsync<SqlException>(() => store.Client.AppendTurnsAsync(
            store.Scope, "retry-thread", [turn with { Content = "changed" }]));
        Assert.Equal(51011, error.Number);
    }

    [SqlFact]
    [Trait("Category", "Integration")]
    public async Task RlsBlocksMismatchedWritesAndTrailingSpaceAliases()
    {
        await using var store = await Store.CreateAsync();
        await store.Client.UpsertMemoryAsync(store.Scope, new() { Content = "private to alice" });
        await using (var connection = await store.OpenScopedAsync("alice "))
        {
            using var command = new SqlCommand(
                "SELECT COUNT(*) FROM agent_memory.memories WHERE tenant_id=@tenant", connection);
            command.Parameters.Add(new SqlParameter("@tenant", SqlDbType.NVarChar, 128) { Value = store.Scope.TenantId });
            Assert.Equal(0, Convert.ToInt32(await command.ExecuteScalarAsync()));
        }
        var executor = new SqlMemoryExecutor(store.ConnectionString);
        var error = await Assert.ThrowsAsync<SqlException>(() => executor.ExecuteAsync(store.Scope, "append_turns",
            new Dictionary<string, object?>
            {
                ["tenant_id"] = store.Scope.TenantId, ["user_id"] = "bob", ["thread_id"] = "other",
                ["turns"] = JsonSerializer.Serialize(new[] { new { turn_id = Guid.NewGuid(), role = "user", content = "blocked" } })
            }));
        Assert.Equal(33504, error.Number);
        Assert.Single(await store.Client.GetMemoriesAsync(store.Scope));
    }

    [SqlFact]
    [Trait("Category", "Integration")]
    public async Task ExpiredRowsAreHiddenAndPhysicallyDeleted()
    {
        await using var store = await Store.CreateAsync();
        await store.Client.UpsertMemoryAsync(store.Scope, new()
        {
            Content = "expired", ExpiresAt = DateTimeOffset.UtcNow.AddHours(-1)
        });
        Assert.Empty(await store.Client.GetMemoriesAsync(store.Scope));
        await store.Client.CleanupExpiredAsync(store.Scope);
        await using var connection = await store.OpenScopedAsync();
        using var command = new SqlCommand(
            "SELECT COUNT(*) FROM agent_memory.memories WHERE tenant_id=@tenant AND user_id=@user", connection);
        command.Parameters.Add(new SqlParameter("@tenant", SqlDbType.NVarChar, 128) { Value = store.Scope.TenantId });
        command.Parameters.Add(new SqlParameter("@user", SqlDbType.NVarChar, 128) { Value = store.Scope.UserId });
        Assert.Equal(0, Convert.ToInt32(await command.ExecuteScalarAsync()));
    }

    [SqlFact]
    [Trait("Category", "Integration")]
    public async Task DiskAnnCreationSearchAndPostIndexWrites()
    {
        await using var store = await Store.CreateAsync();
        var memories = Enumerable.Range(0, 120).Select(index => new Memory
        {
            Content = $"Distinct deterministic memory {index} about jasmine tea.", Tags = ["ann"]
        }).ToArray();
        foreach (var memory in memories)
            await store.Client.UpsertMemoryAsync(store.Scope, memory);
        await store.Client.CreateVectorIndexAsync(store.Scope);
        Assert.True(Convert.ToInt32((await store.Client.ValidateTopologyAsync(store.Scope))["vector_index_version"]) >= 3);
        var changed = memories[0] with { Content = "Updated after index creation: jasmine tea and toast." };
        await store.Client.UpsertMemoryAsync(store.Scope, changed);
        var hits = await store.Client.SearchAsync(store.Scope, changed.Content,
            new() { Approximate = true, Tag = "ann", Limit = 5 });
        Assert.Equal(changed.MemoryId, (Guid)hits[0]["memory_id"]!);
        Assert.Equal(changed.Content, hits[0].Content);
        Assert.Empty(await store.Client.SearchAsync(new(store.Scope.TenantId, "bob"),
            changed.Content, new() { Approximate = true }));
    }

    [CrossLanguageFact]
    [Trait("Category", "Integration")]
    public async Task PythonPreparedMemoryIsSearchableAndUpdatableFromDotNet()
    {
        var connectionString = Environment.GetEnvironmentVariable("SQL_MEMORY_TEST_DOTNET_CONNECTION_STRING")
            ?? throw new InvalidOperationException("Missing .NET test connection.");
        var tenant = Environment.GetEnvironmentVariable("SQL_MEMORY_TEST_CROSS_SCOPE")
            ?? throw new InvalidOperationException("Missing Python-prepared test scope.");
        var scope = new MemoryScope(tenant, "alice");
        var client = SqlMemoryClient.Connect(connectionString, new DeterministicEmbeddings(), "integration-sha256-v1");
        var memoryId = Guid.Parse("10000000-0000-4000-8000-000000000001");
        var pythonTurnId = Guid.Parse("10000000-0000-4000-8000-000000000002");
        var row = Assert.Single(await client.GetMemoriesAsync(scope, tag: "interop"));
        Assert.Equal(memoryId, (Guid)row["memory_id"]!);
        Assert.Equal("Jasmine tea interoperability verification from Python.", row.Content);
        Assert.Equal(pythonTurnId, Assert.Single(JsonSerializer.Deserialize<Guid[]>((string)row["source_turn_ids"]!)!));
        var hit = Assert.Single(await client.SearchAsync(scope, "Jasmine tea interoperability", new() { Tag = "interop" }));
        Assert.Equal(1L, Convert.ToInt64(hit["vector_rank"]));
        Assert.NotNull(hit["lexical_rank"]);
        Assert.Equal(1L, Convert.ToInt64(hit["lexical_rank"]));
        Assert.InRange(Math.Abs(Convert.ToDouble(hit["score"]) - 2.0 / 61), 0, 1e-6);
        await client.UpsertMemoryAsync(scope, new()
        {
            MemoryId = memoryId, Content = "Jasmine tea interoperability verified by .NET.",
            ThreadId = "interop-thread", Tags = ["interop"], SourceTurnIds = [pythonTurnId]
        });
        await client.AppendTurnsAsync(scope, "interop-thread", [new("assistant", "Preference verified by .NET.")
        {
            TurnId = Guid.Parse("10000000-0000-4000-8000-000000000003")
        }]);
    }
}
