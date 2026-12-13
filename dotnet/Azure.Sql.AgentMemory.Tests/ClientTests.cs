using System.Collections.Concurrent;
using System.Text.Json;
using Xunit;

namespace Azure.Sql.AgentMemory.Tests;

internal sealed class FakeEmbeddings : IEmbeddingProvider
{
    public float[] Values { get; set; } = [1, .. new float[1535]];
    public ConcurrentBag<string> Inputs { get; } = [];
    public ValueTask<ReadOnlyMemory<float>> EmbedAsync(string text, CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        Inputs.Add(text);
        return ValueTask.FromResult<ReadOnlyMemory<float>>(Values);
    }
}

internal sealed record Call(MemoryScope Scope, string Procedure, IReadOnlyDictionary<string, object?> Parameters);

internal sealed class FakeExecutor : IMemoryExecutor
{
    public ConcurrentQueue<Call> Calls { get; } = [];
    public IReadOnlyList<MemoryRow> Rows { get; set; } = [];
    public Exception? Error { get; set; }

    public Task<IReadOnlyList<MemoryRow>> ExecuteAsync(MemoryScope scope, string procedure,
        IReadOnlyDictionary<string, object?> parameters, CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        Calls.Enqueue(new(scope, procedure, parameters));
        if (Error is not null)
            throw Error;
        IReadOnlyList<MemoryRow> rows = procedure == "upsert_memory"
            ? [new() { ["memory_id"] = parameters["memory_id"] }] : Rows;
        return Task.FromResult(rows);
    }
}

public sealed class ClientTests
{
    [Theory]
    [InlineData("")]
    [InlineData("alice ")]
    [InlineData(" alice")]
    public void RejectsAmbiguousScopeIdentifiers(string user)
    {
        Assert.Throws<ArgumentException>(() => new MemoryScope("tenant", user));
        Assert.Throws<ArgumentException>(() => new MemoryScope("tenant", new string('a', 129)));
    }

    [Fact]
    public async Task UpsertRedactsBeforeEmbeddingAndDatabase()
    {
        var db = new FakeExecutor();
        var embeddings = new FakeEmbeddings();
        var client = new SqlMemoryClient(db, embeddings, "test-v1");
        var memory = new Memory
        {
            Content = "password=supersecret likes tea",
            Tags = ["api_key=hidden"],
            Activation = new Dictionary<string, object?> { ["api_key"] = "nestedsecret" }
        };
        Assert.Equal(memory.MemoryId, await client.UpsertMemoryAsync(new("t", "u"), memory));
        Assert.Equal("password=[REDACTED] likes tea", Assert.Single(embeddings.Inputs));
        var args = Assert.Single(db.Calls).Parameters;
        Assert.Equal("password=[REDACTED] likes tea", args["content"]);
        Assert.DoesNotContain("nestedsecret", (string)args["activation"]!);
        Assert.Equal(1536, JsonSerializer.Deserialize<float[]>((string)args["embedding"]!)!.Length);
    }

    [Theory]
    [InlineData("size")]
    [InlineData("zero")]
    [InlineData("nan")]
    [InlineData("infinity")]
    public async Task InvalidEmbeddingsFailBeforeDatabase(string mode)
    {
        var db = new FakeExecutor();
        var embeddings = new FakeEmbeddings
        {
            Values = mode switch
            {
                "size" => [1],
                "zero" => new float[1536],
                "nan" => [float.NaN, .. new float[1535]],
                _ => [float.PositiveInfinity, .. new float[1535]]
            }
        };
        await Assert.ThrowsAsync<ArgumentException>(() =>
            new SqlMemoryClient(db, embeddings, "test").UpsertMemoryAsync(new("t", "u"), new() { Content = "text" }));
        Assert.Empty(db.Calls);
    }

    [Fact]
    public async Task SearchBindsScopeRrfAndFiltersWithoutInterpolatingQuery()
    {
        var db = new FakeExecutor { Rows = [new() { ["score"] = 0.02 }] };
        var client = new SqlMemoryClient(db, new FakeEmbeddings(), "test");
        var scope = new MemoryScope("tenant'; DROP TABLE x;--", "user");
        var result = await client.SearchAsync(scope, "token=hidden tea", new()
        {
            Limit = 3, Candidates = 25, RrfK = 40, Kind = "procedural", ThreadId = "thread", Tag = "preference"
        });
        Assert.Same(db.Rows, result);
        var call = Assert.Single(db.Calls);
        Assert.Equal(scope, call.Scope);
        Assert.Equal("search", call.Procedure);
        Assert.Equal(scope.TenantId, call.Parameters["tenant_id"]);
        Assert.Equal("token=[REDACTED] tea", call.Parameters["query"]);
        Assert.Equal(40, call.Parameters["rrf_k"]);
        Assert.Equal(25, call.Parameters["candidates"]);
        Assert.Equal("procedural", call.Parameters["kind"]);
        Assert.Equal(false, call.Parameters["approximate"]);
    }

    [Fact]
    public async Task WritesTurnsAsSingleRedactedBatchAndRejectsDuplicateIds()
    {
        var db = new FakeExecutor();
        var client = new SqlMemoryClient(db, new FakeEmbeddings(), "test");
        Turn[] turns = [new("user", "pwd=hidden"), new("assistant", "ok")];
        await client.AppendTurnsAsync(new("t", "u"), "thread", turns);
        var args = Assert.Single(db.Calls).Parameters;
        using var json = JsonDocument.Parse((string)args["turns"]!);
        Assert.Equal(2, json.RootElement.GetArrayLength());
        Assert.Equal("pwd=[REDACTED]", json.RootElement[0].GetProperty("content").GetString());
        Assert.Equal(turns[0].TurnId, json.RootElement[0].GetProperty("turn_id").GetGuid());
        await Assert.ThrowsAsync<ArgumentException>(() =>
            client.AppendTurnsAsync(new("t", "u"), "thread", [turns[0], turns[0]]));
        Assert.Single(db.Calls);
    }

    [Fact]
    public async Task ReadPaginationAndScopesRemainSeparate()
    {
        var db = new FakeExecutor();
        var client = new SqlMemoryClient(db, new FakeEmbeddings(), "test");
        await client.GetThreadAsync(new("a", "1"), "thread", afterId: 123);
        await client.GetMemoriesAsync(new("b", "2"), tag: "diet", afterId: 456);
        var calls = db.Calls.ToArray();
        Assert.Equal(123L, calls[0].Parameters["after_id"]);
        Assert.Equal(456, calls[1].Parameters["after_id"]);
        Assert.NotEqual(calls[0].Scope, calls[1].Scope);
    }

    [Fact]
    public async Task TopologyRejectsDisabledRls()
    {
        var db = new FakeExecutor { Rows = [new()
        {
            ["schema_version"] = 2, ["dimensions"] = 1536, ["column_dimensions"] = 1536,
            ["fulltext_installed"] = 1, ["fulltext_indexes"] = 3, ["rls_enabled"] = 1, ["rls_predicates"] = 18,
            ["scoped_foreign_keys"] = 6, ["surrogate_primary_keys"] = 3,
            ["vector_index_version"] = 0
        }] };
        var client = new SqlMemoryClient(db, new FakeEmbeddings(), "test");
        await client.ValidateTopologyAsync(new("t", "u"));
        foreach (var key in new[] { "scoped_foreign_keys", "surrogate_primary_keys" })
        {
            var saved = db.Rows[0][key];
            db.Rows[0][key] = 0;
            await Assert.ThrowsAsync<InvalidOperationException>(() => client.ValidateTopologyAsync(new("t", "u")));
            db.Rows[0][key] = saved;
        }
        db.Rows[0]["rls_enabled"] = 0;
        await Assert.ThrowsAsync<InvalidOperationException>(() => client.ValidateTopologyAsync(new("t", "u")));
        db.Rows[0]["rls_enabled"] = 1;
        db.Rows[0]["vector_index_version"] = 2;
        await Assert.ThrowsAsync<InvalidOperationException>(() => client.ValidateTopologyAsync(new("t", "u")));
    }

    [Fact]
    public async Task CancellationAndDatabaseErrorsPropagate()
    {
        var db = new FakeExecutor();
        var client = new SqlMemoryClient(db, new FakeEmbeddings(), "test");
        using var source = new CancellationTokenSource();
        source.Cancel();
        await Assert.ThrowsAnyAsync<OperationCanceledException>(() =>
            client.SearchAsync(new("t", "u"), "query", cancellationToken: source.Token));
        Assert.Empty(db.Calls);
        db.Error = new InvalidOperationException("database unavailable");
        var error = await Assert.ThrowsAsync<InvalidOperationException>(() => client.SearchAsync(new("t", "u"), "query"));
        Assert.Equal("database unavailable", error.Message);
    }

    [Theory]
    [InlineData("{\"password\": \"two words\"}", "two words")]
    [InlineData("Authorization: Bearer abc.def-123", "abc.def-123")]
    [InlineData("https://example.test/?sig=abcdef&name=ok", "abcdef")]
    [InlineData("Server=x;Pwd=hunter2;Database=y", "hunter2")]
    [InlineData("sk-0123456789abcdefghijklmn", "0123456789abcdefghijklmn")]
    public void RedactsSecretPatterns(string text, string secret)
    {
        var result = new SecretRedactor().Redact(text);
        Assert.DoesNotContain(secret, result);
        Assert.Contains("[REDACTED]", result);
    }
}
