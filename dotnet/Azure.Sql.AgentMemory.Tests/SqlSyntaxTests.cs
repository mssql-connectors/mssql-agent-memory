using Microsoft.SqlServer.TransactSql.ScriptDom;
using Xunit;

namespace Azure.Sql.AgentMemory.Tests;

public sealed class SqlSyntaxTests
{
    [Theory]
    [InlineData("001_schema.sql")]
    [InlineData("002_operations.sql")]
    [InlineData("003_diskann.sql")]
    public void PackagedSqlParses(string file)
    {
        var assembly = typeof(SqlMemoryClient).Assembly;
        var name = assembly.GetManifestResourceNames().Single(name => name.EndsWith("." + file, StringComparison.Ordinal));
        using var reader = new StreamReader(assembly.GetManifestResourceStream(name)!);
        var parser = new TSql180Parser(true);
        var script = parser.Parse(reader, out var errors);
        Assert.True(errors.Count == 0, string.Join("\n", errors.Select(error =>
            $"{file}:{error.Line}:{error.Column} {error.Message}")));
        script.Accept(new DynamicSqlVisitor());
    }

    private sealed class DynamicSqlVisitor : TSqlFragmentVisitor
    {
        public override void ExplicitVisit(StringLiteral node)
        {
            var sql = node.Value.TrimStart();
            if (!sql.StartsWith("CREATE ", StringComparison.OrdinalIgnoreCase)
                && !sql.Contains("VECTOR_SEARCH(", StringComparison.Ordinal))
                return;
            new TSql180Parser(true).Parse(new StringReader(sql), out var errors);
            Assert.True(errors.Count == 0, string.Join("\n", errors.Select(error => error.Message)));
        }
    }
}
