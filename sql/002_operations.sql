CREATE OR ALTER PROCEDURE agent_memory.upsert_memory
    @memory_id uniqueidentifier, @tenant_id nvarchar(128), @user_id nvarchar(128),
    @thread_id nvarchar(128), @kind varchar(16), @content nvarchar(max),
    @embedding nvarchar(max), @embedding_model nvarchar(128),
    @confidence float, @salience float, @category nvarchar(128), @subject nvarchar(256),
    @attribute nvarchar(256), @entities nvarchar(max), @source_turn_ids nvarchar(max),
    @tags nvarchar(max), @activation nvarchar(max), @expires_at datetime2(7)
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    BEGIN TRANSACTION;
    UPDATE agent_memory.memories WITH (UPDLOCK, SERIALIZABLE)
    SET thread_id = @thread_id, kind = @kind, content = @content,
        embedding = CAST(@embedding AS vector(1536)), embedding_model = @embedding_model,
        confidence = @confidence, salience = @salience, category = @category,
        subject = @subject, attribute = @attribute, entities = @entities,
        source_turn_ids = @source_turn_ids, tags = @tags, activation = @activation,
        expires_at = @expires_at, updated_at = SYSUTCDATETIME()
    WHERE tenant_id = @tenant_id AND user_id = @user_id AND memory_id = @memory_id;
    IF @@ROWCOUNT = 0
        INSERT agent_memory.memories
            (memory_id, tenant_id, user_id, thread_id, kind, content, embedding,
             embedding_model, confidence, salience, category, subject, attribute,
             entities, source_turn_ids, tags, activation, expires_at)
        VALUES
            (@memory_id, @tenant_id, @user_id, @thread_id, @kind, @content,
             CAST(@embedding AS vector(1536)), @embedding_model, @confidence, @salience,
             @category, @subject, @attribute, @entities, @source_turn_ids, @tags, @activation, @expires_at);
    COMMIT;
    SELECT memory_id FROM agent_memory.memories
    WHERE tenant_id = @tenant_id AND user_id = @user_id AND memory_id = @memory_id;
END;
GO
CREATE OR ALTER PROCEDURE agent_memory.append_turns
    @tenant_id nvarchar(128), @user_id nvarchar(128), @thread_id nvarchar(128), @turns nvarchar(max)
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    IF ISJSON(@turns, ARRAY) <> 1 THROW 51003, 'Turns must be a JSON array.', 1;
    DECLARE @incoming TABLE (
        ordinal int NOT NULL, turn_id uniqueidentifier PRIMARY KEY,
        role varchar(16) NOT NULL, content nvarchar(max) NOT NULL, expires_at datetime2(7)
    );
    INSERT @incoming (ordinal, turn_id, role, content, expires_at)
    SELECT CONVERT(int, j.[key]), t.turn_id, t.role, t.content, t.expires_at
    FROM OPENJSON(@turns) j
    CROSS APPLY OPENJSON(j.value) WITH (
        turn_id uniqueidentifier, role varchar(16), content nvarchar(max), expires_at datetime2(7)
    ) t;
    BEGIN TRANSACTION;
    IF EXISTS (
        SELECT 1 FROM @incoming i
        JOIN agent_memory.turns e WITH (UPDLOCK, HOLDLOCK)
            ON e.tenant_id = @tenant_id AND e.user_id = @user_id AND e.turn_id = i.turn_id
        WHERE e.thread_id <> @thread_id OR DATALENGTH(e.thread_id) <> DATALENGTH(@thread_id)
            OR e.role <> i.role
            OR e.content COLLATE Latin1_General_100_BIN2 <> i.content COLLATE Latin1_General_100_BIN2
            OR DATALENGTH(e.content) <> DATALENGTH(i.content)
            OR e.expires_at <> i.expires_at
            OR (e.expires_at IS NULL AND i.expires_at IS NOT NULL)
            OR (e.expires_at IS NOT NULL AND i.expires_at IS NULL)
    ) THROW 51011, 'Turn IDs are immutable; an existing ID has different content or metadata.', 1;
    INSERT agent_memory.turns (turn_id, tenant_id, user_id, thread_id, role, content, expires_at)
    SELECT t.turn_id, @tenant_id, @user_id, @thread_id, t.role, t.content, t.expires_at
    FROM @incoming t
    WHERE NOT EXISTS (
        SELECT 1 FROM agent_memory.turns existing WITH (UPDLOCK, SERIALIZABLE)
        WHERE existing.tenant_id = @tenant_id AND existing.user_id = @user_id AND existing.turn_id = t.turn_id
    )
    ORDER BY t.ordinal;
    COMMIT;
END;
GO
CREATE OR ALTER PROCEDURE agent_memory.get_thread
    @tenant_id nvarchar(128), @user_id nvarchar(128), @thread_id nvarchar(128),
    @limit int = 100, @after_id bigint = 0
AS
BEGIN
    SET NOCOUNT ON;
    IF @limit NOT BETWEEN 1 AND 1000 OR @after_id < 0 THROW 51004, 'Invalid page bounds.', 1;
    SELECT TOP (@limit) id, turn_id, thread_id, role, content, created_at, expires_at
    FROM agent_memory.turns
    WHERE tenant_id = @tenant_id AND user_id = @user_id AND thread_id = @thread_id
        AND id > @after_id AND (expires_at IS NULL OR expires_at > SYSUTCDATETIME())
    ORDER BY id;
END;
GO
CREATE OR ALTER PROCEDURE agent_memory.get_memories
    @tenant_id nvarchar(128), @user_id nvarchar(128), @thread_id nvarchar(128) = NULL,
    @kind varchar(16) = NULL, @tag nvarchar(128) = NULL, @limit int = 100, @after_id int = 0
AS
BEGIN
    SET NOCOUNT ON;
    IF @limit NOT BETWEEN 1 AND 1000 OR @after_id < 0 THROW 51004, 'Invalid page bounds.', 1;
    SELECT TOP (@limit) id, memory_id, thread_id, kind, content, embedding_model,
        confidence, salience, category, subject, attribute, entities, source_turn_ids,
        tags, activation, created_at, updated_at, expires_at
    FROM agent_memory.memories m
    WHERE tenant_id = @tenant_id AND user_id = @user_id AND id > @after_id
        AND (@thread_id IS NULL OR thread_id = @thread_id)
        AND (@kind IS NULL OR kind = @kind)
        AND (@tag IS NULL OR EXISTS (SELECT 1 FROM OPENJSON(m.tags) WHERE value = @tag))
        AND (expires_at IS NULL OR expires_at > SYSUTCDATETIME())
    ORDER BY id;
END;
GO
CREATE OR ALTER PROCEDURE agent_memory.search
    @tenant_id nvarchar(128), @user_id nvarchar(128), @query nvarchar(4000),
    @embedding nvarchar(max), @embedding_model nvarchar(128),
    @thread_id nvarchar(128) = NULL, @kind varchar(16) = NULL, @tag nvarchar(128) = NULL,
    @limit int = 10, @candidates int = 100, @rrf_k int = 60, @approximate bit = 0
AS
BEGIN
    SET NOCOUNT ON;
    IF @limit NOT BETWEEN 1 AND 1000 OR @candidates < @limit OR @candidates > 10000 OR @rrf_k < 1
        THROW 51005, 'Invalid search bounds.', 1;
    DECLARE @qv vector(1536) = CAST(@embedding AS vector(1536));
    CREATE TABLE #vector_candidates (id int PRIMARY KEY, distance float NOT NULL);
    IF @approximate = 0
        INSERT #vector_candidates
        SELECT TOP (@candidates) m.id, VECTOR_DISTANCE('cosine', m.embedding, @qv)
        FROM agent_memory.memories m
        WHERE m.tenant_id = @tenant_id AND m.user_id = @user_id
            AND m.embedding_model = @embedding_model
            AND (@thread_id IS NULL OR m.thread_id = @thread_id)
            AND (@kind IS NULL OR m.kind = @kind)
            AND (@tag IS NULL OR EXISTS (SELECT 1 FROM OPENJSON(m.tags) WHERE value = @tag))
            AND (m.expires_at IS NULL OR m.expires_at > SYSUTCDATETIME())
        ORDER BY VECTOR_DISTANCE('cosine', m.embedding, @qv), m.id;
    ELSE
    BEGIN
        -- Dynamic SQL keeps newer ANN grammar out of the exact-search deployment path.
        EXEC sys.sp_executesql N'
            IF NOT EXISTS (
                SELECT 1 FROM sys.vector_indexes
                WHERE object_id = OBJECT_ID(N''agent_memory.memories'')
                  AND name = N''IX_memory_vector''
                  AND TRY_CONVERT(int, JSON_VALUE(build_parameters, ''$.Version'')) >= 3
            ) THROW 51006, ''Approximate search requires a verified v3 DiskANN index.'', 1;
            INSERT #vector_candidates
            SELECT TOP (@candidates) WITH APPROXIMATE m.id, v.distance
            FROM VECTOR_SEARCH(TABLE = agent_memory.memories AS m, COLUMN = embedding,
                 SIMILAR_TO = @qv, METRIC = ''cosine'') v
            WHERE m.tenant_id = @tenant_id AND m.user_id = @user_id
                AND m.embedding_model = @embedding_model
                AND (@thread_id IS NULL OR m.thread_id = @thread_id)
                AND (@kind IS NULL OR m.kind = @kind)
                AND (@tag IS NULL OR EXISTS (SELECT 1 FROM OPENJSON(m.tags) WHERE value = @tag))
                AND (m.expires_at IS NULL OR m.expires_at > SYSUTCDATETIME())
            ORDER BY v.distance;',
            N'@qv vector(1536), @candidates int, @tenant_id nvarchar(128), @user_id nvarchar(128),
              @embedding_model nvarchar(128), @thread_id nvarchar(128), @kind varchar(16), @tag nvarchar(128)',
            @qv, @candidates, @tenant_id, @user_id, @embedding_model, @thread_id, @kind, @tag;
    END;
    ;WITH vector_ranks AS (
        SELECT id, ROW_NUMBER() OVER (ORDER BY distance, id) AS vector_rank FROM #vector_candidates
    ), lexical_candidates AS (
        SELECT TOP (@candidates) m.id, ft.[RANK] AS lexical_score
        FROM FREETEXTTABLE(agent_memory.memories, content, @query) ft
        JOIN agent_memory.memories m ON m.id = ft.[KEY]
        WHERE m.tenant_id = @tenant_id AND m.user_id = @user_id
            AND m.embedding_model = @embedding_model
            AND (@thread_id IS NULL OR m.thread_id = @thread_id)
            AND (@kind IS NULL OR m.kind = @kind)
            AND (@tag IS NULL OR EXISTS (SELECT 1 FROM OPENJSON(m.tags) WHERE value = @tag))
            AND (m.expires_at IS NULL OR m.expires_at > SYSUTCDATETIME())
        ORDER BY ft.[RANK] DESC, m.id
    ), lexical_ranks AS (
        SELECT id, ROW_NUMBER() OVER (ORDER BY lexical_score DESC, id) AS lexical_rank
        FROM lexical_candidates
    ), fused AS (
        SELECT COALESCE(v.id, l.id) AS id, v.vector_rank, l.lexical_rank,
            COALESCE(1.0 / (@rrf_k + v.vector_rank), 0) +
            COALESCE(1.0 / (@rrf_k + l.lexical_rank), 0) AS score
        FROM vector_ranks v FULL OUTER JOIN lexical_ranks l ON v.id = l.id
    )
    SELECT TOP (@limit) m.id, m.memory_id, m.thread_id, m.kind, m.content, m.embedding_model,
        m.confidence, m.salience, m.category, m.subject, m.attribute, m.entities,
        m.source_turn_ids, m.tags, m.activation, m.created_at, m.updated_at, m.expires_at,
        f.score, f.vector_rank, f.lexical_rank
    FROM fused f JOIN agent_memory.memories m ON m.id = f.id
    WHERE m.tenant_id = @tenant_id AND m.user_id = @user_id
    ORDER BY f.score DESC, m.id;
END;
GO
CREATE OR ALTER PROCEDURE agent_memory.cleanup_expired
    @tenant_id nvarchar(128), @user_id nvarchar(128), @batch_size int = 1000
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    IF @batch_size NOT BETWEEN 1 AND 10000 THROW 51007, 'Invalid cleanup batch size.', 1;
    DECLARE @now datetime2(7) = SYSUTCDATETIME();
    DECLARE @expired TABLE (memory_id uniqueidentifier PRIMARY KEY);
    BEGIN TRANSACTION;
    INSERT @expired
    SELECT TOP (@batch_size) memory_id FROM agent_memory.memories WITH (UPDLOCK, HOLDLOCK)
    WHERE tenant_id = @tenant_id AND user_id = @user_id AND expires_at <= @now ORDER BY id;
    DELETE c FROM agent_memory.conflicts c
    WHERE c.tenant_id = @tenant_id AND c.user_id = @user_id
      AND (c.memory_id IN (SELECT memory_id FROM @expired) OR c.conflicts_with IN (SELECT memory_id FROM @expired));
    DELETE m FROM agent_memory.memories m JOIN @expired e ON m.memory_id = e.memory_id
    WHERE m.tenant_id = @tenant_id AND m.user_id = @user_id;
    DELETE TOP (@batch_size) FROM agent_memory.turns
    WHERE tenant_id = @tenant_id AND user_id = @user_id AND expires_at <= @now;
    DELETE TOP (@batch_size) FROM agent_memory.summaries
    WHERE tenant_id = @tenant_id AND user_id = @user_id AND expires_at <= @now;
    COMMIT;
END;
GO
CREATE OR ALTER PROCEDURE agent_memory.validate_topology
AS
BEGIN
    SET NOCOUNT ON;
    SELECT
        (SELECT version FROM agent_memory.store_version WHERE singleton = 1) AS schema_version,
        (SELECT dimensions FROM agent_memory.store_version WHERE singleton = 1) AS dimensions,
        (SELECT vector_dimensions FROM sys.columns
         WHERE object_id = OBJECT_ID(N'agent_memory.memories') AND name = N'embedding') AS column_dimensions,
        CONVERT(int, FULLTEXTSERVICEPROPERTY('IsFullTextInstalled')) AS fulltext_installed,
        (SELECT COUNT(*) FROM sys.fulltext_indexes
         WHERE object_id IN (OBJECT_ID(N'agent_memory.memories'), OBJECT_ID(N'agent_memory.turns'),
             OBJECT_ID(N'agent_memory.summaries')) AND is_enabled = 1) AS fulltext_indexes,
        (SELECT COUNT(*) FROM sys.security_policies
         WHERE schema_id = SCHEMA_ID(N'agent_memory') AND name = N'scope_policy' AND is_enabled = 1) AS rls_enabled,
        (SELECT COUNT(*) FROM sys.security_predicates
         WHERE object_id = OBJECT_ID(N'agent_memory.scope_policy')) AS rls_predicates,
        (SELECT COALESCE(MIN(COALESCE(TRY_CONVERT(int, JSON_VALUE(build_parameters, '$.Version')), -1)), 0)
         FROM sys.vector_indexes WHERE object_id = OBJECT_ID(N'agent_memory.memories')) AS vector_index_version,
        CONVERT(int, OBJECTPROPERTYEX(OBJECT_ID(N'agent_memory.memories'), 'TableFulltextPopulateStatus')) AS fulltext_population_status;
END;
GO
IF DATABASE_PRINCIPAL_ID(N'agent_memory_app') IS NULL
    CREATE ROLE agent_memory_app;
GRANT EXECUTE ON SCHEMA::agent_memory TO agent_memory_app;
GRANT SELECT ON SCHEMA::agent_memory TO agent_memory_app;
-- Metadata is required by topology validation and the ANN version check.
GRANT VIEW DEFINITION ON SCHEMA::agent_memory TO agent_memory_app;
GO
