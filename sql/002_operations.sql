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
    IF ISJSON(@source_turn_ids, ARRAY) <> 1 OR ISJSON(@tags, ARRAY) <> 1
        THROW 51012, 'Source turn IDs and tags must be JSON arrays.', 1;
    IF EXISTS (SELECT 1 FROM OPENJSON(@source_turn_ids)
               WHERE type <> 1 OR DATALENGTH(value) <> 72 OR TRY_CONVERT(uniqueidentifier, value) IS NULL)
        THROW 51012, 'Source turn IDs must be UUID strings.', 1;
    IF EXISTS (SELECT 1 FROM OPENJSON(@tags)
               WHERE type <> 1 OR DATALENGTH(value) NOT BETWEEN 2 AND 256)
        THROW 51012, 'Tags must be nonempty strings of at most 128 UTF-16 code units.', 1;
    BEGIN TRANSACTION;
    UPDATE agent_memory.memories WITH (UPDLOCK, SERIALIZABLE)
    SET thread_id = @thread_id, kind = @kind, content = @content,
        embedding = CAST(@embedding AS vector(1536)), embedding_model = @embedding_model,
        confidence = @confidence, salience = @salience, category = @category,
        subject = @subject, attribute = @attribute, entities = @entities,
        activation = @activation,
        expires_at = @expires_at, updated_at = SYSUTCDATETIME()
    WHERE tenant_id = @tenant_id AND user_id = @user_id AND memory_id = @memory_id;
    IF @@ROWCOUNT = 0
        INSERT agent_memory.memories
            (memory_id, tenant_id, user_id, thread_id, kind, content, embedding,
             embedding_model, confidence, salience, category, subject, attribute,
             entities, activation, expires_at)
        VALUES
            (@memory_id, @tenant_id, @user_id, @thread_id, @kind, @content,
             CAST(@embedding AS vector(1536)), @embedding_model, @confidence, @salience,
             @category, @subject, @attribute, @entities, @activation, @expires_at);
    DECLARE @id int = (SELECT id FROM agent_memory.memories
        WHERE tenant_id = @tenant_id AND user_id = @user_id AND memory_id = @memory_id);
    DECLARE @sources TABLE (turn_id bigint NULL, ordinal int NOT NULL);
    -- HOLDLOCK keeps a referenced turn alive until its FK has been installed.
    INSERT @sources
    SELECT t.id, MIN(CONVERT(int, j.[key]))
    FROM OPENJSON(@source_turn_ids) j
    LEFT JOIN agent_memory.turns t WITH (HOLDLOCK)
        ON t.tenant_id = @tenant_id AND t.user_id = @user_id
        AND t.turn_id = CONVERT(uniqueidentifier, j.value)
    GROUP BY t.id;
    IF EXISTS (SELECT 1 FROM @sources WHERE turn_id IS NULL)
        THROW 51012, 'Every source turn must exist in the same tenant and user scope.', 1;
    DELETE FROM agent_memory.memory_sources WHERE memory_id = @id;
    INSERT agent_memory.memory_sources (memory_id, turn_id, tenant_id, user_id, ordinal)
    SELECT @id, turn_id, @tenant_id, @user_id, ordinal FROM @sources;
    DELETE FROM agent_memory.tags WHERE memory_id = @id;
    INSERT agent_memory.tags (memory_id, tenant_id, user_id, tag, ordinal)
    SELECT @id, @tenant_id, @user_id, value COLLATE Latin1_General_100_BIN2, MIN(CONVERT(int, [key]))
    FROM OPENJSON(@tags) GROUP BY value COLLATE Latin1_General_100_BIN2;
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
        confidence, salience, category, subject, attribute, entities, COALESCE((SELECT N'[' + STRING_AGG(CONVERT(nvarchar(max), N'"' + CONVERT(nvarchar(36), t.turn_id) + N'"'), N',')
            WITHIN GROUP (ORDER BY src.ordinal, src.turn_id) + N']'
            FROM agent_memory.memory_sources src JOIN agent_memory.turns t ON t.id = src.turn_id
            WHERE src.memory_id = m.id), N'[]') AS source_turn_ids,
        COALESCE((SELECT N'[' + STRING_AGG(CONVERT(nvarchar(max), N'"' + STRING_ESCAPE(tg.tag, 'json') + N'"'), N',')
            WITHIN GROUP (ORDER BY tg.ordinal, tg.tag) + N']'
            FROM agent_memory.tags tg WHERE tg.memory_id = m.id), N'[]') AS tags, activation, superseded_by, created_at, updated_at, expires_at
    FROM agent_memory.memories m
    WHERE tenant_id = @tenant_id AND user_id = @user_id AND id > @after_id
        AND (@thread_id IS NULL OR thread_id = @thread_id)
        AND (@kind IS NULL OR kind = @kind)
        AND (@tag IS NULL OR EXISTS (SELECT 1 FROM agent_memory.tags tg WHERE tg.memory_id = m.id AND tg.tag = @tag))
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
            AND (@tag IS NULL OR EXISTS (SELECT 1 FROM agent_memory.tags tg WHERE tg.memory_id = m.id AND tg.tag = @tag))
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
                AND (@tag IS NULL OR EXISTS (SELECT 1 FROM agent_memory.tags tg WHERE tg.memory_id = m.id AND tg.tag = @tag))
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
            AND (@tag IS NULL OR EXISTS (SELECT 1 FROM agent_memory.tags tg WHERE tg.memory_id = m.id AND tg.tag = @tag))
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
        COALESCE((SELECT N'[' + STRING_AGG(CONVERT(nvarchar(max), N'"' + CONVERT(nvarchar(36), t.turn_id) + N'"'), N',')
            WITHIN GROUP (ORDER BY src.ordinal, src.turn_id) + N']'
            FROM agent_memory.memory_sources src JOIN agent_memory.turns t ON t.id = src.turn_id
            WHERE src.memory_id = m.id), N'[]') AS source_turn_ids,
        COALESCE((SELECT N'[' + STRING_AGG(CONVERT(nvarchar(max), N'"' + STRING_ESCAPE(tg.tag, 'json') + N'"'), N',')
            WITHIN GROUP (ORDER BY tg.ordinal, tg.tag) + N']'
            FROM agent_memory.tags tg WHERE tg.memory_id = m.id), N'[]') AS tags, m.activation, m.superseded_by, m.created_at, m.updated_at, m.expires_at,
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
    DECLARE @expired TABLE (id int PRIMARY KEY);
    DECLARE @turns TABLE (id bigint PRIMARY KEY);
    BEGIN TRANSACTION;
    INSERT @expired
    SELECT TOP (@batch_size) id FROM agent_memory.memories WITH (UPDLOCK, HOLDLOCK)
    WHERE tenant_id = @tenant_id AND user_id = @user_id AND expires_at <= @now ORDER BY id;
    INSERT @turns
    SELECT TOP (@batch_size) id FROM agent_memory.turns WITH (UPDLOCK, HOLDLOCK)
    WHERE tenant_id = @tenant_id AND user_id = @user_id AND expires_at <= @now ORDER BY id;
    DELETE FROM agent_memory.conflict_links
    WHERE fact_a IN (SELECT id FROM @expired) OR fact_b IN (SELECT id FROM @expired);
    DELETE FROM agent_memory.memory_sources
    WHERE memory_id IN (SELECT id FROM @expired) OR turn_id IN (SELECT id FROM @turns);
    DELETE FROM agent_memory.tags WHERE memory_id IN (SELECT id FROM @expired);
    UPDATE agent_memory.memories SET superseded_by = NULL
    WHERE superseded_by IN (SELECT id FROM @expired);
    DELETE FROM agent_memory.memories WHERE id IN (SELECT id FROM @expired);
    DELETE FROM agent_memory.turns WHERE id IN (SELECT id FROM @turns);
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
        (SELECT COUNT(*) FROM (VALUES
            (N'FK_source_memory', N'memory_sources', N'memory_id', N'memories'),
            (N'FK_source_turn', N'memory_sources', N'turn_id', N'turns'),
            (N'FK_conflict_left', N'conflict_links', N'fact_a', N'memories'),
            (N'FK_conflict_right', N'conflict_links', N'fact_b', N'memories'),
            (N'FK_memory_superseded', N'memories', N'superseded_by', N'memories'),
            (N'FK_tag_memory', N'tags', N'memory_id', N'memories')
         ) required(name, child_table, child_column, parent_table)
         JOIN sys.foreign_keys fk ON fk.name = required.name
            AND fk.parent_object_id = OBJECT_ID(N'agent_memory.' + required.child_table)
            AND fk.referenced_object_id = OBJECT_ID(N'agent_memory.' + required.parent_table)
         JOIN sys.indexes ix ON ix.object_id = fk.referenced_object_id AND ix.index_id = fk.key_index_id
         WHERE fk.is_disabled = 0 AND fk.is_not_trusted = 0
           AND fk.delete_referential_action = 0 AND fk.update_referential_action = 0
           AND ix.is_unique = 1 AND ix.is_disabled = 0
           AND (SELECT COUNT(*) FROM sys.foreign_key_columns c WHERE c.constraint_object_id = fk.object_id) = 3
           AND (SELECT COUNT(*) FROM sys.foreign_key_columns c
                WHERE c.constraint_object_id = fk.object_id
                  AND COL_NAME(c.parent_object_id, c.parent_column_id) =
                      CASE c.constraint_column_id WHEN 1 THEN required.child_column WHEN 2 THEN N'tenant_id' WHEN 3 THEN N'user_id' END
                  AND COL_NAME(c.referenced_object_id, c.referenced_column_id) =
                      CASE c.constraint_column_id WHEN 1 THEN N'id' WHEN 2 THEN N'tenant_id' WHEN 3 THEN N'user_id' END) = 3
        ) AS scoped_foreign_keys,
        (SELECT COUNT(*) FROM sys.key_constraints pk JOIN sys.indexes ix
            ON ix.object_id = pk.parent_object_id AND ix.index_id = pk.unique_index_id
         WHERE pk.type = 'PK' AND ix.is_disabled = 0
           AND pk.parent_object_id IN (OBJECT_ID(N'agent_memory.turns'), OBJECT_ID(N'agent_memory.memories'), OBJECT_ID(N'agent_memory.summaries'))
           AND (SELECT COUNT(*) FROM sys.index_columns c WHERE c.object_id = pk.parent_object_id
                AND c.index_id = pk.unique_index_id AND c.key_ordinal > 0) = 1
           AND EXISTS (SELECT 1 FROM sys.index_columns c WHERE c.object_id = pk.parent_object_id
                AND c.index_id = pk.unique_index_id AND c.key_ordinal = 1
                AND COL_NAME(c.object_id, c.column_id) = N'id')
        ) AS surrogate_primary_keys,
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
