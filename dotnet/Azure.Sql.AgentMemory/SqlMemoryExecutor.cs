using System.Data;
using System.Reflection;
using System.Text.RegularExpressions;
using Microsoft.Data.SqlClient;

namespace Azure.Sql.AgentMemory;

public sealed class SqlMemoryExecutor(string connectionString) : IMemoryExecutor
{
    private static readonly Regex SqlName = new("^[a-z_]+$", RegexOptions.CultureInvariant);

    public async Task<IReadOnlyList<MemoryRow>> ExecuteAsync(
        MemoryScope scope, string procedure, IReadOnlyDictionary<string, object?> parameters,
        CancellationToken cancellationToken = default)
    {
        if (!SqlName.IsMatch(procedure) || parameters.Keys.Any(key => !SqlName.IsMatch(key)))
            throw new ArgumentException("Invalid SQL procedure or parameter identifier.");
        await using var connection = new SqlConnection(connectionString);
        await connection.OpenAsync(cancellationToken).ConfigureAwait(false);
        await SetScopeAsync(connection, scope, cancellationToken).ConfigureAwait(false);
        await using var transaction = (SqlTransaction)await connection.BeginTransactionAsync(cancellationToken).ConfigureAwait(false);
        using var command = new SqlCommand($"agent_memory.{procedure}", connection, transaction)
        {
            CommandType = CommandType.StoredProcedure
        };
        foreach (var pair in parameters)
            command.Parameters.Add(Parameter(pair.Key, pair.Value));
        List<MemoryRow> rows = [];
        await using (var reader = await command.ExecuteReaderAsync(cancellationToken).ConfigureAwait(false))
        {
            do
            {
                if (reader.FieldCount == 0)
                    continue;
                while (await reader.ReadAsync(cancellationToken).ConfigureAwait(false))
                {
                    var row = new MemoryRow();
                    for (var index = 0; index < reader.FieldCount; index++)
                        row[reader.GetName(index)] = reader.IsDBNull(index) ? null : reader.GetValue(index);
                    rows.Add(row);
                }
            } while (await reader.NextResultAsync(cancellationToken).ConfigureAwait(false));
        }
        await transaction.CommitAsync(cancellationToken).ConfigureAwait(false);
        return rows;
    }

    internal async Task InstallAsync(MemoryScope scope, bool diskann, CancellationToken cancellationToken)
    {
        await using var connection = new SqlConnection(connectionString);
        await connection.OpenAsync(cancellationToken).ConfigureAwait(false);
        await SetScopeAsync(connection, scope, cancellationToken).ConfigureAwait(false);
        var assembly = typeof(SqlMemoryExecutor).Assembly;
        string[] scripts = diskann ? ["003_diskann.sql"] : ["001_schema.sql", "002_operations.sql"];
        foreach (var script in scripts)
        {
            var resource = assembly.GetManifestResourceNames().Single(name => name.EndsWith("." + script, StringComparison.Ordinal));
            using var stream = assembly.GetManifestResourceStream(resource)!;
            using var reader = new StreamReader(stream);
            var sql = await reader.ReadToEndAsync(cancellationToken).ConfigureAwait(false);
            foreach (var batch in Regex.Split(sql, @"^\s*GO\s*$", RegexOptions.Multiline | RegexOptions.IgnoreCase))
            {
                if (string.IsNullOrWhiteSpace(batch))
                    continue;
                // Full-text DDL must not be wrapped in a user transaction.
                using var command = new SqlCommand(batch, connection) { CommandTimeout = 120 };
                await command.ExecuteNonQueryAsync(cancellationToken).ConfigureAwait(false);
            }
        }
    }

    private static async Task SetScopeAsync(SqlConnection connection, MemoryScope scope, CancellationToken cancellationToken)
    {
        using var command = new SqlCommand(
            "EXEC sys.sp_set_session_context @key=N'agent_memory_tenant', @value=@tenant;" +
            "EXEC sys.sp_set_session_context @key=N'agent_memory_user', @value=@user;", connection);
        command.Parameters.Add(new SqlParameter("@tenant", SqlDbType.NVarChar, 128) { Value = scope.TenantId });
        command.Parameters.Add(new SqlParameter("@user", SqlDbType.NVarChar, 128) { Value = scope.UserId });
        await command.ExecuteNonQueryAsync(cancellationToken).ConfigureAwait(false);
    }

    private static SqlParameter Parameter(string name, object? value)
    {
        var type = value switch
        {
            Guid => SqlDbType.UniqueIdentifier,
            int => SqlDbType.Int,
            long => SqlDbType.BigInt,
            bool => SqlDbType.Bit,
            double => SqlDbType.Float,
            DateTime => SqlDbType.DateTime2,
            _ => name == "expires_at" ? SqlDbType.DateTime2 : SqlDbType.NVarChar
        };
        return new SqlParameter("@" + name, type)
        {
            Size = type == SqlDbType.NVarChar ? -1 : 0,
            Value = value ?? DBNull.Value
        };
    }
}
