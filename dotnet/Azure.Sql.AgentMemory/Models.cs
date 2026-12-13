namespace Azure.Sql.AgentMemory;

public sealed record MemoryScope
{
    public string TenantId { get; }
    public string UserId { get; }

    public MemoryScope(string tenantId, string userId)
    {
        TenantId = Guard.Identifier(tenantId, nameof(tenantId));
        UserId = Guard.Identifier(userId, nameof(userId));
    }
}

public sealed record Memory
{
    public required string Content { get; init; }
    public Guid MemoryId { get; init; } = Guid.NewGuid();
    public string Kind { get; init; } = "fact";
    public string? ThreadId { get; init; }
    public double Confidence { get; init; } = 1;
    public double Salience { get; init; } = 0.5;
    public string? Category { get; init; }
    public string? Subject { get; init; }
    public string? Attribute { get; init; }
    public IReadOnlyList<string> Entities { get; init; } = [];
    public IReadOnlyList<Guid> SourceTurnIds { get; init; } = [];
    public IReadOnlyList<string> Tags { get; init; } = [];
    public IReadOnlyDictionary<string, object?> Activation { get; init; } = new Dictionary<string, object?>();
    public DateTimeOffset? ExpiresAt { get; init; }
}

public sealed record Turn(string Role, string Content)
{
    public Guid TurnId { get; init; } = Guid.NewGuid();
    public DateTimeOffset? ExpiresAt { get; init; }
}

public sealed record SearchOptions
{
    public int Limit { get; init; } = 10;
    public int Candidates { get; init; } = 100;
    public int RrfK { get; init; } = 60;
    public bool Approximate { get; init; }
    public string? ThreadId { get; init; }
    public string? Kind { get; init; }
    public string? Tag { get; init; }
}

// Rows expose all SQL result columns, including provenance, metadata and paging IDs.
public sealed class MemoryRow : Dictionary<string, object?>
{
    public string Content => (string)this["content"]!;
    public long Id => Convert.ToInt64(this["id"], System.Globalization.CultureInfo.InvariantCulture);
}

public interface IEmbeddingProvider
{
    ValueTask<ReadOnlyMemory<float>> EmbedAsync(string text, CancellationToken cancellationToken = default);
}

public interface IMemoryExecutor
{
    Task<IReadOnlyList<MemoryRow>> ExecuteAsync(
        MemoryScope scope, string procedure, IReadOnlyDictionary<string, object?> parameters,
        CancellationToken cancellationToken = default);
}

internal static class Guard
{
    public static string Identifier(string value, string name)
    {
        if (string.IsNullOrWhiteSpace(value) || value.Length > 128 || value != value.Trim())
            throw new ArgumentException("Identifier must contain 1-128 UTF-16 code units without surrounding whitespace.", name);
        return value;
    }

    public static void Kind(string? value)
    {
        if (value is not null and not ("fact" or "episodic" or "procedural"))
            throw new ArgumentException("Unknown memory kind.", nameof(value));
    }

    public static void Page(int limit, long afterId)
    {
        if (limit is < 1 or > 1000 || afterId < 0)
            throw new ArgumentOutOfRangeException(nameof(limit), "Invalid page bounds.");
    }
}
