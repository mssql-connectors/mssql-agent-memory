using System.Text.Json;
using System.Text.RegularExpressions;

namespace Azure.Sql.AgentMemory;

public interface ISecretRedactor
{
    string Redact(string text);
    string RedactJson<T>(T value);
}

public sealed class SecretRedactor : ISecretRedactor
{
    private static readonly TimeSpan Timeout = TimeSpan.FromSeconds(1);
    private const string Keys = @"password|pwd|api[_-]?key|secret|token|access[_-]?token|client[_-]?secret|accountkey|sharedaccesssignature|sig";
    private static readonly Regex Assignment = new(
        """(\b(?:KEYS)\b["']?\s*[:=]\s*)(?:\{(?:[^}]|}})*(?:\}|$)|"(?:\\.|""|[^"\\])*(?:"|$)|'(?:\\.|''|[^'\\])*(?:'|$)|[^\s;,&}]+)""".Replace("KEYS", Keys),
        RegexOptions.IgnoreCase | RegexOptions.CultureInvariant, Timeout);
    private static readonly Regex SensitiveKey = new(
        $"^(?:{Keys}|authorization)$", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant, Timeout);
    private static readonly Regex Bearer = new(
        @"\bBearer\s+[A-Za-z0-9._~+/=-]+", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant, Timeout);
    private static readonly Regex ApiKey = new(@"\bsk-[A-Za-z0-9_-]{16,}\b", RegexOptions.CultureInvariant, Timeout);

    public string Redact(string text)
    {
        text = Assignment.Replace(text, m => m.Groups[1].Value + "[REDACTED]");
        return ApiKey.Replace(Bearer.Replace(text, "Bearer [REDACTED]"), "[REDACTED]");
    }

    public string RedactJson<T>(T value)
    {
        using var document = JsonDocument.Parse(JsonSerializer.Serialize(value));
        return JsonSerializer.Serialize(Clean(document.RootElement));
    }

    private object? Clean(JsonElement value) => value.ValueKind switch
    {
        JsonValueKind.Object => value.EnumerateObject().ToDictionary(
            p => Redact(p.Name),
            p => SensitiveKey.IsMatch(p.Name) ? "[REDACTED]" : Clean(p.Value)),
        JsonValueKind.Array => value.EnumerateArray().Select(Clean).ToArray(),
        JsonValueKind.String => Redact(value.GetString()!),
        _ => value.Clone()
    };
}
