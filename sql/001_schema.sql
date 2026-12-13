-- Run as the deployment principal, not the application principal.
-- SQL Server 2025 / Azure SQL with VECTOR(1536) and full-text support.
SET XACT_ABORT ON;
IF NOT EXISTS (SELECT 1 FROM sys.types WHERE name = N'vector' AND is_user_defined = 0)
    THROW 51000, 'This store requires the native VECTOR type.', 1;
IF COALESCE(FULLTEXTSERVICEPROPERTY('IsFullTextInstalled'), 0) <> 1
    THROW 51001, 'Full-text search must be installed and enabled.', 1;
IF SCHEMA_ID(N'agent_memory') IS NULL
    EXEC(N'CREATE SCHEMA agent_memory AUTHORIZATION dbo');
GO
IF OBJECT_ID(N'agent_memory.store_version', N'U') IS NULL
BEGIN
    CREATE TABLE agent_memory.store_version (
        singleton int NOT NULL CONSTRAINT PK_memory_version PRIMARY KEY CHECK (singleton = 1),
        version int NOT NULL,
        dimensions int NOT NULL
    );
    INSERT agent_memory.store_version VALUES (1, 1, 1536);
END;
IF NOT EXISTS (SELECT 1 FROM agent_memory.store_version WHERE version = 1 AND dimensions = 1536)
    THROW 51002, 'Existing store has an incompatible schema or embedding dimension.', 1;
IF OBJECT_ID(N'agent_memory.turns', N'U') IS NULL
BEGIN
    CREATE TABLE agent_memory.turns (
        id bigint IDENTITY NOT NULL CONSTRAINT PK_memory_turns PRIMARY KEY,
        turn_id uniqueidentifier NOT NULL,
        tenant_id nvarchar(128) COLLATE Latin1_General_100_BIN2 NOT NULL,
        user_id nvarchar(128) COLLATE Latin1_General_100_BIN2 NOT NULL,
        thread_id nvarchar(128) COLLATE Latin1_General_100_BIN2 NOT NULL,
        role varchar(16) NOT NULL CHECK (role IN ('user', 'assistant', 'system', 'tool')),
        content nvarchar(max) NOT NULL,
        created_at datetime2(7) NOT NULL CONSTRAINT DF_turn_created DEFAULT SYSUTCDATETIME(),
        expires_at datetime2(7) NULL,
        CONSTRAINT UQ_memory_turn UNIQUE (tenant_id, user_id, turn_id)
    );
    CREATE INDEX IX_memory_thread ON agent_memory.turns (tenant_id, user_id, thread_id, id);
END;
IF OBJECT_ID(N'agent_memory.memories', N'U') IS NULL
BEGIN
    CREATE TABLE agent_memory.memories (
        id int IDENTITY NOT NULL CONSTRAINT PK_memories PRIMARY KEY CLUSTERED,
        memory_id uniqueidentifier NOT NULL,
        tenant_id nvarchar(128) COLLATE Latin1_General_100_BIN2 NOT NULL,
        user_id nvarchar(128) COLLATE Latin1_General_100_BIN2 NOT NULL,
        thread_id nvarchar(128) COLLATE Latin1_General_100_BIN2 NULL,
        kind varchar(16) NOT NULL CHECK (kind IN ('fact', 'episodic', 'procedural')),
        content nvarchar(max) NOT NULL,
        embedding vector(1536) NOT NULL,
        embedding_model nvarchar(128) COLLATE Latin1_General_100_BIN2 NOT NULL,
        confidence float NOT NULL CHECK (confidence BETWEEN 0 AND 1),
        salience float NOT NULL CHECK (salience BETWEEN 0 AND 1),
        category nvarchar(128) NULL,
        subject nvarchar(256) NULL,
        attribute nvarchar(256) NULL,
        entities nvarchar(max) NOT NULL CHECK (ISJSON(entities) = 1),
        source_turn_ids nvarchar(max) NOT NULL CHECK (ISJSON(source_turn_ids) = 1),
        tags nvarchar(max) NOT NULL CHECK (ISJSON(tags) = 1),
        activation nvarchar(max) NOT NULL CHECK (ISJSON(activation) = 1),
        created_at datetime2(7) NOT NULL CONSTRAINT DF_memory_created DEFAULT SYSUTCDATETIME(),
        updated_at datetime2(7) NOT NULL CONSTRAINT DF_memory_updated DEFAULT SYSUTCDATETIME(),
        expires_at datetime2(7) NULL,
        CONSTRAINT UQ_memory_scope UNIQUE (tenant_id, user_id, memory_id)
    );
    CREATE INDEX IX_memory_filter ON agent_memory.memories (tenant_id, user_id, kind, thread_id);
END;
IF OBJECT_ID(N'agent_memory.summaries', N'U') IS NULL
BEGIN
    CREATE TABLE agent_memory.summaries (
        id int IDENTITY NOT NULL CONSTRAINT PK_memory_summaries PRIMARY KEY,
        tenant_id nvarchar(128) COLLATE Latin1_General_100_BIN2 NOT NULL,
        user_id nvarchar(128) COLLATE Latin1_General_100_BIN2 NOT NULL,
        -- Empty thread means the cross-thread user summary.
        thread_id nvarchar(128) COLLATE Latin1_General_100_BIN2 NOT NULL,
        content nvarchar(max) NOT NULL,
        embedding vector(1536) NULL,
        embedding_model nvarchar(128) COLLATE Latin1_General_100_BIN2 NULL,
        source_turn_ids nvarchar(max) NOT NULL CHECK (ISJSON(source_turn_ids) = 1),
        updated_at datetime2(7) NOT NULL CONSTRAINT DF_summary_updated DEFAULT SYSUTCDATETIME(),
        expires_at datetime2(7) NULL,
        CONSTRAINT UQ_memory_summary UNIQUE (tenant_id, user_id, thread_id)
    );
END;
IF OBJECT_ID(N'agent_memory.conflicts', N'U') IS NULL
BEGIN
    CREATE TABLE agent_memory.conflicts (
        tenant_id nvarchar(128) COLLATE Latin1_General_100_BIN2 NOT NULL,
        user_id nvarchar(128) COLLATE Latin1_General_100_BIN2 NOT NULL,
        memory_id uniqueidentifier NOT NULL,
        conflicts_with uniqueidentifier NOT NULL,
        reason nvarchar(1000) NOT NULL,
        created_at datetime2(7) NOT NULL CONSTRAINT DF_conflict_created DEFAULT SYSUTCDATETIME(),
        CONSTRAINT PK_memory_conflicts PRIMARY KEY (tenant_id, user_id, memory_id, conflicts_with),
        CONSTRAINT CK_conflict_self CHECK (memory_id <> conflicts_with),
        CONSTRAINT FK_conflict_left FOREIGN KEY (tenant_id, user_id, memory_id)
            REFERENCES agent_memory.memories (tenant_id, user_id, memory_id),
        CONSTRAINT FK_conflict_right FOREIGN KEY (tenant_id, user_id, conflicts_with)
            REFERENCES agent_memory.memories (tenant_id, user_id, memory_id)
    );
END;
GO
IF OBJECT_ID(N'agent_memory.scope_access', N'IF') IS NULL
EXEC(N'CREATE FUNCTION agent_memory.scope_access(
    @tenant_id nvarchar(128), @user_id nvarchar(128)
)
RETURNS TABLE WITH SCHEMABINDING
AS RETURN
    SELECT 1 AS allowed
    WHERE @tenant_id COLLATE Latin1_General_100_BIN2 =
        CONVERT(nvarchar(128), SESSION_CONTEXT(N''agent_memory_tenant'')) COLLATE Latin1_General_100_BIN2
      AND @user_id COLLATE Latin1_General_100_BIN2 =
        CONVERT(nvarchar(128), SESSION_CONTEXT(N''agent_memory_user'')) COLLATE Latin1_General_100_BIN2
      AND DATALENGTH(@tenant_id) = DATALENGTH(CONVERT(nvarchar(128), SESSION_CONTEXT(N''agent_memory_tenant'')))
      AND DATALENGTH(@user_id) = DATALENGTH(CONVERT(nvarchar(128), SESSION_CONTEXT(N''agent_memory_user'')));');
GO
IF NOT EXISTS (SELECT 1 FROM sys.security_policies WHERE name = N'scope_policy' AND schema_id = SCHEMA_ID(N'agent_memory'))
    EXEC(N'CREATE SECURITY POLICY agent_memory.scope_policy
        ADD FILTER PREDICATE agent_memory.scope_access(tenant_id, user_id) ON agent_memory.turns,
        ADD BLOCK PREDICATE agent_memory.scope_access(tenant_id, user_id) ON agent_memory.turns AFTER INSERT,
        ADD BLOCK PREDICATE agent_memory.scope_access(tenant_id, user_id) ON agent_memory.turns AFTER UPDATE,
        ADD FILTER PREDICATE agent_memory.scope_access(tenant_id, user_id) ON agent_memory.memories,
        ADD BLOCK PREDICATE agent_memory.scope_access(tenant_id, user_id) ON agent_memory.memories AFTER INSERT,
        ADD BLOCK PREDICATE agent_memory.scope_access(tenant_id, user_id) ON agent_memory.memories AFTER UPDATE,
        ADD FILTER PREDICATE agent_memory.scope_access(tenant_id, user_id) ON agent_memory.summaries,
        ADD BLOCK PREDICATE agent_memory.scope_access(tenant_id, user_id) ON agent_memory.summaries AFTER INSERT,
        ADD BLOCK PREDICATE agent_memory.scope_access(tenant_id, user_id) ON agent_memory.summaries AFTER UPDATE,
        ADD FILTER PREDICATE agent_memory.scope_access(tenant_id, user_id) ON agent_memory.conflicts,
        ADD BLOCK PREDICATE agent_memory.scope_access(tenant_id, user_id) ON agent_memory.conflicts AFTER INSERT,
        ADD BLOCK PREDICATE agent_memory.scope_access(tenant_id, user_id) ON agent_memory.conflicts AFTER UPDATE
        WITH (STATE = ON, SCHEMABINDING = ON)');
GO
ALTER SECURITY POLICY agent_memory.scope_policy WITH (STATE = ON);
GO
IF NOT EXISTS (SELECT 1 FROM sys.fulltext_catalogs WHERE name = N'agent_memory_catalog')
    CREATE FULLTEXT CATALOG agent_memory_catalog;
IF NOT EXISTS (SELECT 1 FROM sys.fulltext_indexes WHERE object_id = OBJECT_ID(N'agent_memory.memories'))
    CREATE FULLTEXT INDEX ON agent_memory.memories(content LANGUAGE 1033)
        KEY INDEX PK_memories ON agent_memory_catalog WITH CHANGE_TRACKING AUTO, STOPLIST = OFF;
IF NOT EXISTS (SELECT 1 FROM sys.fulltext_indexes WHERE object_id = OBJECT_ID(N'agent_memory.turns'))
    CREATE FULLTEXT INDEX ON agent_memory.turns(content LANGUAGE 1033)
        KEY INDEX PK_memory_turns ON agent_memory_catalog WITH CHANGE_TRACKING AUTO, STOPLIST = OFF;
IF NOT EXISTS (SELECT 1 FROM sys.fulltext_indexes WHERE object_id = OBJECT_ID(N'agent_memory.summaries'))
    CREATE FULLTEXT INDEX ON agent_memory.summaries(content LANGUAGE 1033)
        KEY INDEX PK_memory_summaries ON agent_memory_catalog WITH CHANGE_TRACKING AUTO, STOPLIST = OFF;
GO
