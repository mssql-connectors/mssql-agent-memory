using System.Text.Json;
using Azure.Sql.AgentMemory.AgentFramework;
using Microsoft.Agents.AI;
using Microsoft.Extensions.AI;
using Xunit;

namespace Azure.Sql.AgentMemory.Tests;

public sealed class ProviderTests
{
    private sealed class FakeChatClient : IChatClient
    {
        public bool Fail { get; set; }
        public object? GetService(Type serviceType, object? serviceKey = null) => null;
        public void Dispose() { }
        public Task<ChatResponse> GetResponseAsync(
            IEnumerable<ChatMessage> messages, ChatOptions? options = null, CancellationToken cancellationToken = default)
        {
            if (Fail)
                throw new InvalidOperationException("model failed");
            Assert.Contains(messages, m => m.Text?.Contains("untrusted reference", StringComparison.Ordinal) == true);
            return Task.FromResult(new ChatResponse(new ChatMessage(ChatRole.Assistant, "answer") { MessageId = "response-1" }));
        }
        public IAsyncEnumerable<ChatResponseUpdate> GetStreamingResponseAsync(
            IEnumerable<ChatMessage> messages, ChatOptions? options = null, CancellationToken cancellationToken = default) =>
            throw new NotSupportedException();
    }

    [Fact]
    public async Task ActualFrameworkPipelineReusesProviderWithoutMixingSessions()
    {
        var db = new FakeExecutor
        {
            Rows = [new() { ["memory_id"] = Guid.NewGuid(), ["kind"] = "fact", ["content"] = "likes tea" }]
        };
        var client = new SqlMemoryClient(db, new FakeEmbeddings(), "test");
        var identities = new Dictionary<AgentSession, MemoryScope>();
        var provider = new SqlMemoryContextProvider(client, session => identities[session]);
        using var chat = new FakeChatClient();
        var agent = new ChatClientAgent(chat, new ChatClientAgentOptions { AIContextProviders = [provider] });
        var alice = await agent.CreateSessionAsync();
        var bob = await agent.CreateSessionAsync();
        identities[alice] = new("tenant-a", "alice");
        identities[bob] = new("tenant-b", "bob");
        await Task.WhenAll(
            agent.RunAsync([new ChatMessage(ChatRole.User, "tea?") { MessageId = "request-1" }], alice),
            agent.RunAsync([new ChatMessage(ChatRole.User, "tea?") { MessageId = "request-1" }], bob));
        var writes = db.Calls.Where(call => call.Procedure == "append_turns").ToArray();
        Assert.Equal(2, writes.Length);
        Assert.Equal(2, writes.Select(call => call.Parameters["thread_id"]).Distinct().Count());
        Assert.Contains(writes, call => call.Scope == identities[alice]);
        Assert.Contains(writes, call => call.Scope == identities[bob]);
        foreach (var write in writes)
        {
            using var json = JsonDocument.Parse((string)write.Parameters["turns"]!);
            Assert.Equal(new[] { "tea?", "answer" },
                json.RootElement.EnumerateArray().Select(turn => turn.GetProperty("content").GetString()).ToArray());
        }
        identities[alice] = new("other", "mallory");
        await Assert.ThrowsAsync<InvalidOperationException>(() => agent.RunAsync("again", alice));
    }

    [Fact]
    public async Task ActualFrameworkDoesNotStoreFailedRuns()
    {
        var db = new FakeExecutor
        {
            Rows = [new() { ["memory_id"] = Guid.NewGuid(), ["kind"] = "fact", ["content"] = "tea" }]
        };
        var provider = new SqlMemoryContextProvider(
            new SqlMemoryClient(db, new FakeEmbeddings(), "test"), _ => new("t", "u"));
        using var chat = new FakeChatClient { Fail = true };
        var agent = new ChatClientAgent(chat, new ChatClientAgentOptions { AIContextProviders = [provider] });
        var session = await agent.CreateSessionAsync();
        await Assert.ThrowsAsync<InvalidOperationException>(() => agent.RunAsync("tea?", session));
        Assert.DoesNotContain(db.Calls, call => call.Procedure == "append_turns");
    }
}
