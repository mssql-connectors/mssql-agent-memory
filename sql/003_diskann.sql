-- OPTIONAL deployment step, after ingesting >=100 real vectors in this scope.
-- Never enables ALLOW_STALE_VECTOR_INDEX or changes the database preview policy.
-- Azure SQL current builds support v3; SQL Server 2025 preview may not.
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'agent_memory.memories') AND name = N'IX_memory_vector')
BEGIN
    IF (SELECT COUNT(*) FROM agent_memory.memories WHERE embedding IS NOT NULL) < 100
        THROW 51008, 'DiskANN requires at least 100 visible vectors. Bootstrap with exact search first.', 1;
    CREATE VECTOR INDEX IX_memory_vector ON agent_memory.memories(embedding)
        WITH (METRIC = 'cosine', TYPE = 'DISKANN');
    IF NOT EXISTS (
        SELECT 1 FROM sys.vector_indexes WHERE object_id = OBJECT_ID(N'agent_memory.memories')
            AND name = N'IX_memory_vector'
            AND TRY_CONVERT(int, JSON_VALUE(build_parameters, '$.Version')) >= 3
    )
    BEGIN
        -- Remove only the index just created, so an old server cannot strand writes.
        DROP INDEX IX_memory_vector ON agent_memory.memories;
        THROW 51009, 'Server created a legacy read-only index; it was removed. Use exact search or upgrade.', 1;
    END;
END;
IF NOT EXISTS (
    SELECT 1 FROM sys.vector_indexes WHERE object_id = OBJECT_ID(N'agent_memory.memories')
        AND name = N'IX_memory_vector'
        AND TRY_CONVERT(int, JSON_VALUE(build_parameters, '$.Version')) >= 3
)
    THROW 51010, 'Existing vector index is not v3. An administrator must migrate it.', 1;
GO
