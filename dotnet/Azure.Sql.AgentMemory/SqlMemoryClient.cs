using System.Text.Json;

namespace Azure.Sql.AgentMemory;

public sealed class SqlMemoryClient
{
    public const int Dimensions = 1536;
    private readonly IMemoryExecutor _executor;
    private readonly IEmbeddingProvider _embeddings;
    private readonly string _model;
    private readonly ISecretRedactor _redactor;

    public SqlMemoryClient(IMemoryExecutor executor, IEmbeddingProvider embeddings, string embeddingModel, ISecretRedactor? redactor = null)
    {
        _executor = executor ?? throw new ArgumentNullException(nameof(executor));
        _embeddings = embeddings ?? throw new ArgumentNullException(nameof(embeddings));
        _model = Guard.Identifier(embeddingModel, nameof(embeddingModel));
        _redactor = redactor ?? new SecretRedactor();
    }

    public static SqlMemoryClient Connect(string connectionString, IEmbeddingProvider embeddings, string embeddingModel) =>
        new(new SqlMemoryExecutor(connectionString), embeddings, embeddingModel);

    public async Task CreateMemoryStoreAsync(MemoryScope scope, CancellationToken cancellationToken = default)
    {
        if (_executor is not SqlMemoryExecutor sql)
            throw new InvalidOperationException("Setup requires a SQL executor with deployment credentials.");
        await sql.InstallAsync(scope, false, cancellationToken).ConfigureAwait(false);
        await ValidateTopologyAsync(scope, cancellationToken).ConfigureAwait(false);
    }

    public async Task CreateVectorIndexAsync(MemoryScope scope, CancellationToken cancellationToken = default)
    {
        if (_executor is not SqlMemoryExecutor sql)
            throw new InvalidOperationException("Index setup requires a SQL executor with deployment credentials.");
        await sql.InstallAsync(scope, true, cancellationToken).ConfigureAwait(false);
    }

    public async Task<MemoryRow> ValidateTopologyAsync(MemoryScope scope, CancellationToken cancellationToken = default)
    {
        var rows = await _executor.ExecuteAsync(scope, "validate_topology", new Dictionary<string, object?>(), cancellationToken).ConfigureAwait(false);
        Dictionary<string, int> expected = new()
        {
            ["schema_version"] = 2, ["dimensions"] = Dimensions, ["column_dimensions"] = Dimensions,
            ["fulltext_installed"] = 1, ["fulltext_indexes"] = 3, ["rls_enabled"] = 1, ["rls_predicates"] = 18,
            ["scoped_foreign_keys"] = 6, ["surrogate_primary_keys"] = 3
        };
        if (rows.Count != 1 || expected.Any(pair =>
                !rows[0].TryGetValue(pair.Key, out var value) || value is null || Convert.ToInt32(value) != pair.Value))
            throw new InvalidOperationException("Incompatible or incomplete SQL memory store topology.");
        if (!rows[0].TryGetValue("vector_index_version", out var indexVersion) || indexVersion is null)
            throw new InvalidOperationException("Missing vector index topology.");
        var version = Convert.ToInt32(indexVersion);
        if (version != 0 && version < 3)
            throw new InvalidOperationException("Legacy or unknown vector index format can block writes; migrate the index.");
        return rows[0];
    }

    public async Task<Guid> UpsertMemoryAsync(MemoryScope scope, Memory memory, CancellationToken cancellationToken = default)
    {
        Guard.Kind(memory.Kind);
        var args = Filters(scope, memory.ThreadId, memory.Kind, null);
        args.Remove("tag");
        if (!double.IsFinite(memory.Confidence) || memory.Confidence is < 0 or > 1 ||
            !double.IsFinite(memory.Salience) || memory.Salience is < 0 or > 1)
            throw new ArgumentOutOfRangeException(nameof(memory), "Confidence and salience must be in [0,1].");
        foreach (var (value, maximum) in new[] { (memory.Category, 128), (memory.Subject, 256), (memory.Attribute, 256) })
            if (value is not null && value.Length > maximum)
                throw new ArgumentException("Memory metadata exceeds its SQL column limit.", nameof(memory));
        foreach (var tag in memory.Tags)
            Guard.Identifier(tag, nameof(memory.Tags));
        var content = Text(memory.Content);
        args["memory_id"] = memory.MemoryId;
        args["content"] = content;
        args["embedding_model"] = _model;
        args["confidence"] = memory.Confidence;
        args["salience"] = memory.Salience;
        args["category"] = memory.Category is null ? null : _redactor.Redact(memory.Category);
        args["subject"] = memory.Subject is null ? null : _redactor.Redact(memory.Subject);
        args["attribute"] = memory.Attribute is null ? null : _redactor.Redact(memory.Attribute);
        args["entities"] = _redactor.RedactJson(memory.Entities);
        args["source_turn_ids"] = JsonSerializer.Serialize(memory.SourceTurnIds);
        args["tags"] = _redactor.RedactJson(memory.Tags);
        args["activation"] = _redactor.RedactJson(memory.Activation);
        args["expires_at"] = memory.ExpiresAt?.UtcDateTime;
        args["embedding"] = await VectorAsync(content, cancellationToken).ConfigureAwait(false);
        var rows = await _executor.ExecuteAsync(scope, "upsert_memory", args, cancellationToken).ConfigureAwait(false);
        if (rows.Count != 1 || Guid.Parse(rows[0]["memory_id"]!.ToString()!) != memory.MemoryId)
            throw new InvalidOperationException("SQL did not confirm the requested memory upsert.");
        return memory.MemoryId;
    }

    public async Task AppendTurnsAsync(MemoryScope scope, string threadId, IReadOnlyList<Turn> turns, CancellationToken cancellationToken = default)
    {
        Guard.Identifier(threadId, nameof(threadId));
        if (turns.Count == 0)
            return;
        if (turns.Select(turn => turn.TurnId).Distinct().Count() != turns.Count)
            throw new ArgumentException("Duplicate turn IDs in batch.", nameof(turns));
        var payload = turns.Select(turn =>
        {
            if (turn.Role is not ("user" or "assistant" or "system" or "tool"))
                throw new ArgumentException("Unsupported turn role.", nameof(turns));
            return new
            {
                turn_id = turn.TurnId, role = turn.Role, content = Text(turn.Content),
                expires_at = turn.ExpiresAt?.UtcDateTime
            };
        }).ToArray();
        await _executor.ExecuteAsync(scope, "append_turns", new Dictionary<string, object?>
        {
            ["tenant_id"] = scope.TenantId, ["user_id"] = scope.UserId,
            ["thread_id"] = threadId, ["turns"] = JsonSerializer.Serialize(payload)
        }, cancellationToken).ConfigureAwait(false);
    }

    public Task<IReadOnlyList<MemoryRow>> GetThreadAsync(
        MemoryScope scope, string threadId, int limit = 100, long afterId = 0, CancellationToken cancellationToken = default)
    {
        Guard.Page(limit, afterId);
        Guard.Identifier(threadId, nameof(threadId));
        return _executor.ExecuteAsync(scope, "get_thread", new Dictionary<string, object?>
        {
            ["tenant_id"] = scope.TenantId, ["user_id"] = scope.UserId, ["thread_id"] = threadId,
            ["limit"] = limit, ["after_id"] = afterId,
        }, cancellationToken);
    }

    public Task<IReadOnlyList<MemoryRow>> GetMemoriesAsync(
        MemoryScope scope, string? threadId = null, string? kind = null, string? tag = null,
        int limit = 100, int afterId = 0, CancellationToken cancellationToken = default)
    {
        Guard.Page(limit, afterId);
        var args = Filters(scope, threadId, kind, tag);
        args["limit"] = limit;
        args["after_id"] = afterId;
        return _executor.ExecuteAsync(scope, "get_memories", args, cancellationToken);
    }

    public async Task<IReadOnlyList<MemoryRow>> SearchAsync(
        MemoryScope scope, string query, SearchOptions? options = null, CancellationToken cancellationToken = default)
    {
        options ??= new SearchOptions();
        Guard.Page(options.Limit, 0);
        if (options.Candidates < options.Limit || options.Candidates > 10000 || options.RrfK < 1)
            throw new ArgumentOutOfRangeException(nameof(options));
        var args = Filters(scope, options.ThreadId, options.Kind, options.Tag);
        query = Text(query);
        if (query.Length > 4000)
            throw new ArgumentException("Search query exceeds 4000 UTF-16 code units.", nameof(query));
        args["query"] = query;
        args["embedding"] = await VectorAsync(query, cancellationToken).ConfigureAwait(false);
        args["embedding_model"] = _model;
        args["limit"] = options.Limit;
        args["candidates"] = options.Candidates;
        args["rrf_k"] = options.RrfK;
        args["approximate"] = options.Approximate;
        return await _executor.ExecuteAsync(scope, "search", args, cancellationToken).ConfigureAwait(false);
    }

    public async Task CleanupExpiredAsync(MemoryScope scope, int batchSize = 1000, CancellationToken cancellationToken = default)
    {
        if (batchSize is < 1 or > 10000)
            throw new ArgumentOutOfRangeException(nameof(batchSize));
        await _executor.ExecuteAsync(scope, "cleanup_expired", new Dictionary<string, object?>
        {
            ["tenant_id"] = scope.TenantId, ["user_id"] = scope.UserId, ["batch_size"] = batchSize
        }, cancellationToken).ConfigureAwait(false);
    }

    private Dictionary<string, object?> Filters(MemoryScope scope, string? threadId, string? kind, string? tag)
    {
        if (threadId is not null)
            Guard.Identifier(threadId, nameof(threadId));
        Guard.Kind(kind);
        if (tag is not null)
            Guard.Identifier(tag, nameof(tag));
        return new()
        {
            ["tenant_id"] = scope.TenantId, ["user_id"] = scope.UserId,
            ["thread_id"] = threadId, ["kind"] = kind, ["tag"] = tag is null ? null : _redactor.Redact(tag)
        };
    }

    private string Text(string text)
    {
        if (string.IsNullOrWhiteSpace(text))
            throw new ArgumentException("Content/query must be nonempty text.", nameof(text));
        return _redactor.Redact(text);
    }

    private async Task<string> VectorAsync(string text, CancellationToken cancellationToken)
    {
        var vector = await _embeddings.EmbedAsync(text, cancellationToken).ConfigureAwait(false);
        if (vector.Length != Dimensions)
            throw new ArgumentException($"Embedding must contain {Dimensions} finite float32 values.");
        var values = vector.ToArray();
        if (values.Any(value => !float.IsFinite(value)) || !values.Any(value => value != 0))
            throw new ArgumentException("Cosine embeddings must be finite and nonzero.");
        return JsonSerializer.Serialize(values);
    }
}
