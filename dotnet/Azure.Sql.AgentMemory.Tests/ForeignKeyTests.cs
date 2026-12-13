using System.Data;
using System.Text.Json;
using Microsoft.Data.SqlClient;
using Xunit;

namespace Azure.Sql.AgentMemory.Tests;

public sealed partial class IntegrationTests
{
    [SqlFact]
    [Trait("Category", "Integration")]
    public async Task AllSixForeignKeysRejectOrphansAndCrossUserLinks()
    {
        await using var store = await Store.CreateAsync();
        var foreign = new MemoryScope(store.Scope.TenantId, "bob");
        await store.Client.UpsertMemoryAsync(store.Scope, new() { Content = "first" });
        await store.Client.UpsertMemoryAsync(foreign, new() { Content = "foreign" });
        await store.Client.UpsertMemoryAsync(store.Scope, new() { Content = "last" });
        await store.Client.AppendTurnsAsync(store.Scope, "fk", [new("user", "local")]);
        await store.Client.AppendTurnsAsync(foreign, "fk", [new("user", "foreign")]);
        var local = await store.Client.GetMemoriesAsync(store.Scope);
        var first = checked((int)local[0].Id);
        var last = checked((int)local[1].Id);
        var other = checked((int)(await store.Client.GetMemoriesAsync(foreign))[0].Id);
        var turn = (await store.Client.GetThreadAsync(store.Scope, "fk"))[0].Id;
        var otherTurn = (await store.Client.GetThreadAsync(foreign, "fk"))[0].Id;
        try
        {
            await using var connection = await store.OpenScopedAsync();
            async Task ExecuteAsync(string sql, int memory, long source, int a, int b, bool reject)
            {
                using var transaction = connection.BeginTransaction();
                using var command = new SqlCommand(sql, connection, transaction);
                command.Parameters.AddWithValue("@tenant", store.Scope.TenantId);
                command.Parameters.AddWithValue("@user", store.Scope.UserId);
                command.Parameters.AddWithValue("@memory", memory);
                command.Parameters.AddWithValue("@turn", source);
                command.Parameters.AddWithValue("@a", a);
                command.Parameters.AddWithValue("@b", b);
                command.Parameters.AddWithValue("@first", first);
                if (reject)
                {
                    var error = await Assert.ThrowsAsync<SqlException>(() => command.ExecuteNonQueryAsync());
                    Assert.Equal(547, error.Number);
                }
                else
                    await command.ExecuteNonQueryAsync();
                transaction.Rollback();
            }

            string[] statements =
            [
                "INSERT agent_memory.memory_sources(memory_id,turn_id,tenant_id,user_id) VALUES(@memory,@turn,@tenant,@user)",
                "INSERT agent_memory.memory_sources(memory_id,turn_id,tenant_id,user_id) VALUES(@first,@turn,@tenant,@user)",
                "INSERT agent_memory.conflict_links(fact_a,fact_b,tenant_id,user_id,reason) VALUES(@a,@b,@tenant,@user,N'test')",
                "INSERT agent_memory.conflict_links(fact_a,fact_b,tenant_id,user_id,reason) VALUES(@a,@b,@tenant,@user,N'test')",
                "UPDATE agent_memory.memories SET superseded_by=@memory WHERE id=@first",
                "INSERT agent_memory.tags(memory_id,tenant_id,user_id,tag) VALUES(@memory,@tenant,@user,N'test')"
            ];
            for (var index = 0; index < statements.Length; index++)
            {
                await ExecuteAsync(statements[index], last, turn, first, last, false);
                await ExecuteAsync(statements[index], 2_000_000_000,
                    index == 1 ? 9_000_000_000_000_000_000L : turn,
                    index == 2 ? -1 : first, index == 2 ? last : 2_000_000_000, true);
                await ExecuteAsync(statements[index], other, index == 1 ? otherTurn : turn,
                    index == 2 ? other : first, index == 2 ? last : other, true);
            }
        }
        finally
        {
            await using var connection = await store.OpenScopedAsync("bob");
            using var command = new SqlCommand(
                "DELETE agent_memory.memories WHERE tenant_id=@tenant AND user_id=N'bob';" +
                "DELETE agent_memory.turns WHERE tenant_id=@tenant AND user_id=N'bob';", connection);
            command.Parameters.AddWithValue("@tenant", store.Scope.TenantId);
            await command.ExecuteNonQueryAsync();
        }
    }

    [SqlFact]
    [Trait("Category", "Integration")]
    public async Task MissingSourceRollsBackContentAndTags()
    {
        await using var store = await Store.CreateAsync();
        var original = new Memory { Content = "original", Tags = ["original"] };
        await store.Client.UpsertMemoryAsync(store.Scope, original);
        await Assert.ThrowsAsync<SqlException>(() => store.Client.UpsertMemoryAsync(store.Scope,
            original with { Content = "rollback", Tags = ["changed"], SourceTurnIds = [Guid.NewGuid()] }));
        var row = Assert.Single(await store.Client.GetMemoriesAsync(store.Scope));
        Assert.Equal("original", row.Content);
        Assert.Equal(new[] { "original" }, JsonSerializer.Deserialize<string[]>((string)row["tags"]!));
        Assert.Empty(JsonSerializer.Deserialize<Guid[]>((string)row["source_turn_ids"]!)!);
    }

    [SqlFact]
    [Trait("Category", "Integration")]
    public async Task TopologyRejectsDisabledAndUntrustedForeignKey()
    {
        await using var store = await Store.CreateAsync();
        await using var connection = await store.OpenScopedAsync();
        async Task AlterAsync(string statement)
        {
            using var command = new SqlCommand(statement, connection);
            await command.ExecuteNonQueryAsync();
        }
        try
        {
            await AlterAsync("ALTER TABLE agent_memory.tags NOCHECK CONSTRAINT FK_tag_memory");
            await Assert.ThrowsAsync<InvalidOperationException>(() => store.Client.ValidateTopologyAsync(store.Scope));
            await AlterAsync("ALTER TABLE agent_memory.tags CHECK CONSTRAINT FK_tag_memory");
            await Assert.ThrowsAsync<InvalidOperationException>(() => store.Client.ValidateTopologyAsync(store.Scope));
        }
        finally
        {
            await AlterAsync("ALTER TABLE agent_memory.tags WITH CHECK CHECK CONSTRAINT FK_tag_memory");
        }
        Assert.Equal(6, Convert.ToInt32((await store.Client.ValidateTopologyAsync(store.Scope))["scoped_foreign_keys"]));
    }
}
