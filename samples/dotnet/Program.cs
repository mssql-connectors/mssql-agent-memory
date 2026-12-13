using System.Net.Http.Json;
using System.Text.Json;
using Azure.Sql.AgentMemory;
using Azure.Sql.AgentMemory.AgentFramework;
using Microsoft.Agents.AI;

static string Required(string name) => Environment.GetEnvironmentVariable(name)
    ?? throw new InvalidOperationException($"Set {name}.");

using var http = new HttpClient { Timeout = TimeSpan.FromSeconds(60) };
var embeddings = new AzureOpenAIEmbeddings(
    http, Required("AZURE_OPENAI_ENDPOINT"), Required("AZURE_OPENAI_API_KEY"),
    Required("AZURE_OPENAI_EMBEDDING_DEPLOYMENT"));
var client = SqlMemoryClient.Connect(
    Required("SQL_MEMORY_CONNECTION_STRING"), embeddings, Required("SQL_MEMORY_EMBEDDING_MODEL_ID"));
var scope = new MemoryScope(Required("SQL_MEMORY_TENANT_ID"), Required("SQL_MEMORY_USER_ID"));
if (args.Contains("--setup", StringComparer.Ordinal))
    await client.CreateMemoryStoreAsync(scope);
await client.ValidateTopologyAsync(scope);
var turn = new Turn("user", "I prefer vegetarian food.");
await client.AppendTurnsAsync(scope, "sample-thread", [turn]);
await client.UpsertMemoryAsync(scope, new()
{
    Content = "The user prefers vegetarian food.", SourceTurnIds = [turn.TurnId], Tags = ["diet"]
});
foreach (var row in await client.SearchAsync(scope, "What should I cook?"))
    Console.WriteLine($"{row["memory_id"]}: {row["score"]} {row.Content}");

// Single-user sample only. A multi-user service must resolve authenticated identity per session.
var provider = new SqlMemoryContextProvider(client, _ => scope);
var agentOptions = new ChatClientAgentOptions { AIContextProviders = [provider] };
Console.WriteLine($"Provider ready: {agentOptions.AIContextProviders.Count()}");

internal sealed class AzureOpenAIEmbeddings : IEmbeddingProvider
{
    private readonly HttpClient _http;
    private readonly Uri _url;
    private readonly string _key;
    private readonly string _deployment;

    public AzureOpenAIEmbeddings(HttpClient http, string endpoint, string key, string deployment)
    {
        _http = http;
        _url = new Uri(endpoint.TrimEnd('/') + "/openai/v1/embeddings");
        if (_url.Scheme != "https")
            throw new ArgumentException("Embedding endpoint must use HTTPS.", nameof(endpoint));
        _key = key;
        _deployment = deployment;
    }

    public async ValueTask<ReadOnlyMemory<float>> EmbedAsync(string text, CancellationToken cancellationToken = default)
    {
        using var request = new HttpRequestMessage(HttpMethod.Post, _url);
        request.Headers.Add("api-key", _key);
        request.Content = JsonContent.Create(new { model = _deployment, input = text, dimensions = 1536 });
        using var response = await _http.SendAsync(request, cancellationToken).ConfigureAwait(false);
        response.EnsureSuccessStatusCode();
        using var json = await JsonDocument.ParseAsync(
            await response.Content.ReadAsStreamAsync(cancellationToken).ConfigureAwait(false),
            cancellationToken: cancellationToken).ConfigureAwait(false);
        return json.RootElement.GetProperty("data")[0].GetProperty("embedding")
            .EnumerateArray().Select(element => element.GetSingle()).ToArray();
    }
}
