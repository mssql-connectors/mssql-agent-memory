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
    INSERT agent_memory.store_version VALUES (1, 2, 1536);
END;
IF NOT EXISTS (SELECT 1 FROM agent_memory.store_version WHERE version = 2 AND dimensions = 1536)
    THROW 51002, 'Schema v2 requires a fresh store; migrate v1 data explicitly before deployment.', 1;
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
        CONSTRAINT UQ_turn_id_scope UNIQUE (id, tenant_id, user_id),
        CONSTRAINT CK_turns_scope CHECK (
            DATALENGTH(tenant_id) > 0 AND DATALENGTH(user_id) > 0
            AND DATALENGTH(tenant_id) = DATALENGTH(RTRIM(tenant_id))
            AND DATALENGTH(user_id) = DATALENGTH(RTRIM(user_id)))
    );
    CREATE UNIQUE INDEX UQ_memory_turn ON agent_memory.turns (tenant_id, user_id, turn_id);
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
        superseded_by int NULL,
        activation nvarchar(max) NOT NULL CHECK (ISJSON(activation) = 1),
        created_at datetime2(7) NOT NULL CONSTRAINT DF_memory_created DEFAULT SYSUTCDATETIME(),
        updated_at datetime2(7) NOT NULL CONSTRAINT DF_memory_updated DEFAULT SYSUTCDATETIME(),
        expires_at datetime2(7) NULL,
        CONSTRAINT UQ_memory_id_scope UNIQUE (id, tenant_id, user_id),
        CONSTRAINT CK_memory_superseded CHECK (superseded_by <> id),
        CONSTRAINT FK_memory_superseded FOREIGN KEY (superseded_by, tenant_id, user_id)
            REFERENCES agent_memory.memories (id, tenant_id, user_id),
        CONSTRAINT CK_memories_scope CHECK (
            DATALENGTH(tenant_id) > 0 AND DATALENGTH(user_id) > 0
            AND DATALENGTH(tenant_id) = DATALENGTH(RTRIM(tenant_id))
            AND DATALENGTH(user_id) = DATALENGTH(RTRIM(user_id)))
    );
    CREATE UNIQUE INDEX UQ_memory_scope ON agent_memory.memories (tenant_id, user_id, memory_id);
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
        CONSTRAINT UQ_summary_id_scope UNIQUE (id, tenant_id, user_id),
        CONSTRAINT CK_summaries_scope CHECK (
            DATALENGTH(tenant_id) > 0 AND DATALENGTH(user_id) > 0
            AND DATALENGTH(tenant_id) = DATALENGTH(RTRIM(tenant_id))
            AND DATALENGTH(user_id) = DATALENGTH(RTRIM(user_id)))
    );
END;
IF OBJECT_ID(N'agent_memory.memory_sources', N'U') IS NULL
BEGIN
    CREATE TABLE agent_memory.memory_sources (
        memory_id int NOT NULL,
        turn_id bigint NOT NULL,
        tenant_id nvarchar(128) COLLATE Latin1_General_100_BIN2 NOT NULL,
        user_id nvarchar(128) COLLATE Latin1_General_100_BIN2 NOT NULL,
        ordinal int NOT NULL DEFAULT 0,
        CONSTRAINT PK_memory_sources PRIMARY KEY (memory_id, turn_id),
        CONSTRAINT FK_source_memory FOREIGN KEY (memory_id, tenant_id, user_id)
            REFERENCES agent_memory.memories (id, tenant_id, user_id),
        CONSTRAINT FK_source_turn FOREIGN KEY (turn_id, tenant_id, user_id)
            REFERENCES agent_memory.turns (id, tenant_id, user_id),
        CONSTRAINT CK_memory_sources_scope CHECK (
            DATALENGTH(tenant_id) > 0 AND DATALENGTH(user_id) > 0
            AND DATALENGTH(tenant_id) = DATALENGTH(RTRIM(tenant_id))
            AND DATALENGTH(user_id) = DATALENGTH(RTRIM(user_id)))
    );
    CREATE INDEX IX_source_turn ON agent_memory.memory_sources (turn_id, tenant_id, user_id);
END;
IF OBJECT_ID(N'agent_memory.conflict_links', N'U') IS NULL
BEGIN
    CREATE TABLE agent_memory.conflict_links (
        tenant_id nvarchar(128) COLLATE Latin1_General_100_BIN2 NOT NULL,
        user_id nvarchar(128) COLLATE Latin1_General_100_BIN2 NOT NULL,
        fact_a int NOT NULL,
        fact_b int NOT NULL,
        reason nvarchar(1000) NOT NULL,
        created_at datetime2(7) NOT NULL DEFAULT SYSUTCDATETIME(),
        CONSTRAINT PK_conflict_links PRIMARY KEY (fact_a, fact_b),
        CONSTRAINT CK_conflict_order CHECK (fact_a < fact_b),
        CONSTRAINT FK_conflict_left FOREIGN KEY (fact_a, tenant_id, user_id)
            REFERENCES agent_memory.memories (id, tenant_id, user_id),
        CONSTRAINT FK_conflict_right FOREIGN KEY (fact_b, tenant_id, user_id)
            REFERENCES agent_memory.memories (id, tenant_id, user_id),
        CONSTRAINT CK_conflict_links_scope CHECK (
            DATALENGTH(tenant_id) > 0 AND DATALENGTH(user_id) > 0
            AND DATALENGTH(tenant_id) = DATALENGTH(RTRIM(tenant_id))
            AND DATALENGTH(user_id) = DATALENGTH(RTRIM(user_id)))
    );
    CREATE INDEX IX_conflict_right ON agent_memory.conflict_links (fact_b, tenant_id, user_id);
END;
IF OBJECT_ID(N'agent_memory.tags', N'U') IS NULL
BEGIN
    CREATE TABLE agent_memory.tags (
        tenant_id nvarchar(128) COLLATE Latin1_General_100_BIN2 NOT NULL,
        user_id nvarchar(128) COLLATE Latin1_General_100_BIN2 NOT NULL,
        memory_id int NOT NULL,
        tag nvarchar(128) COLLATE Latin1_General_100_BIN2 NOT NULL,
        ordinal int NOT NULL DEFAULT 0,
        CONSTRAINT PK_memory_tags PRIMARY KEY (memory_id, tag),
        CONSTRAINT FK_tag_memory FOREIGN KEY (memory_id, tenant_id, user_id)
            REFERENCES agent_memory.memories (id, tenant_id, user_id),
        CONSTRAINT CK_tags_scope CHECK (
            DATALENGTH(tenant_id) > 0 AND DATALENGTH(user_id) > 0
            AND DATALENGTH(tenant_id) = DATALENGTH(RTRIM(tenant_id))
            AND DATALENGTH(user_id) = DATALENGTH(RTRIM(user_id)))
    );
    CREATE INDEX IX_tag_scope ON agent_memory.tags (tenant_id, user_id, tag, memory_id);
END;
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'agent_memory.summaries') AND name = N'UQ_memory_summary')
    CREATE UNIQUE INDEX UQ_memory_summary ON agent_memory.summaries (tenant_id, user_id, thread_id);
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'agent_memory.memories') AND name = N'IX_memory_superseded')
    CREATE INDEX IX_memory_superseded ON agent_memory.memories (superseded_by, tenant_id, user_id);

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
        ADD FILTER PREDICATE agent_memory.scope_access(tenant_id, user_id) ON agent_memory.conflict_links,
        ADD BLOCK PREDICATE agent_memory.scope_access(tenant_id, user_id) ON agent_memory.conflict_links AFTER INSERT,
        ADD BLOCK PREDICATE agent_memory.scope_access(tenant_id, user_id) ON agent_memory.conflict_links AFTER UPDATE,
        ADD FILTER PREDICATE agent_memory.scope_access(tenant_id, user_id) ON agent_memory.memory_sources,
        ADD BLOCK PREDICATE agent_memory.scope_access(tenant_id, user_id) ON agent_memory.memory_sources AFTER INSERT,
        ADD BLOCK PREDICATE agent_memory.scope_access(tenant_id, user_id) ON agent_memory.memory_sources AFTER UPDATE,
        ADD FILTER PREDICATE agent_memory.scope_access(tenant_id, user_id) ON agent_memory.tags,
        ADD BLOCK PREDICATE agent_memory.scope_access(tenant_id, user_id) ON agent_memory.tags AFTER INSERT,
        ADD BLOCK PREDICATE agent_memory.scope_access(tenant_id, user_id) ON agent_memory.tags AFTER UPDATE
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
