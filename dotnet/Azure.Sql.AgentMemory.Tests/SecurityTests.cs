using System.Text.Json;
using Xunit;

namespace Azure.Sql.AgentMemory.Tests;

public sealed class SecurityTests
{
    [Theory]
    [InlineData("Server=example;PWD={alpha;bravo}}charlie};Database=memory;", "Server=example;PWD=[REDACTED];Database=memory;")]
    [InlineData("password=\"alpha\\\"bravo;charlie\";mode=safe", "password=[REDACTED];mode=safe")]
    [InlineData("password=\"alpha\"\"bravo;charlie\";mode=safe", "password=[REDACTED];mode=safe")]
    [InlineData("password='alpha''bravo;charlie';mode=safe", "password=[REDACTED];mode=safe")]
    [InlineData("PWD={alpha;bravo", "PWD=[REDACTED]")]
    [InlineData("password=\"alpha;bravo", "password=[REDACTED]")]
    [InlineData("PWD={};Database=memory", "PWD=[REDACTED];Database=memory")]
    [InlineData("A normal memory about tea.", "A normal memory about tea.")]
    public void DelimitedSecretIsRemovedCompletely(string text, string expected)
    {
        Assert.Equal(expected, new SecretRedactor().Redact(text));
    }

    [Fact]
    public async Task DelimitedCredentialsNeverReachEmbeddingOrWriteParameters()
    {
        var db = new FakeExecutor();
        var embeddings = new FakeEmbeddings();
        var client = new SqlMemoryClient(db, embeddings, "test");
        const string text = "PWD={alpha;bravo}}charlie}; topic=tea";
        const string safe = "PWD=[REDACTED]; topic=tea";
        var scope = new MemoryScope("tenant", "user");
        await client.UpsertMemoryAsync(scope, new()
        {
            Content = text, Tags = [text], Entities = [text],
            Activation = new Dictionary<string, object?> { ["note"] = text }
        });
        await client.AppendTurnsAsync(scope, "thread", [new("user", text)]);
        await client.SearchAsync(scope, text);
        Assert.Equal(2, embeddings.Inputs.Count);
        Assert.All(embeddings.Inputs, input => Assert.Equal(safe, input));
        var calls = db.Calls.ToArray();
        Assert.Equal(safe, calls[0].Parameters["content"]);
        using var activation = JsonDocument.Parse((string)calls[0].Parameters["activation"]!);
        Assert.Equal(safe, activation.RootElement.GetProperty("note").GetString());
        using var turns = JsonDocument.Parse((string)calls[1].Parameters["turns"]!);
        Assert.Equal(safe, turns.RootElement[0].GetProperty("content").GetString());
        Assert.Equal(safe, calls[2].Parameters["query"]);
        foreach (var call in calls)
        {
            var serialized = JsonSerializer.Serialize(call.Parameters);
            foreach (var fragment in new[] { "alpha", "bravo", "charlie" })
                Assert.DoesNotContain(fragment, serialized);
        }
    }
}
