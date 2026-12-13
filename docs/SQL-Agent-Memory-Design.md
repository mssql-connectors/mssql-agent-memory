# SQL Agent Memory — Design Document

**A SQL Server / Azure SQL equivalent of Azure Cosmos DB Agent Memory Toolkit**

Status: Proposal / design sketch
Date: December 12, 2026
Reference: [AzureCosmosDB/AgentMemoryToolkit](https://github.com/AzureCosmosDB/AgentMemoryToolkit) (public preview)

---

## 1. Motivation

Agent Memory Toolkit gives agents durable memory on Azure Cosmos DB: raw
conversation turns, plus LLM-derived memory — thread summaries, extracted
facts with confidence, episodic memories, procedural memories learned from
user instructions and corrections, and cross-thread user profiles — all
searchable with vector + full-text hybrid search. Processing runs in-process
or in an Azure Durable Function app watching the Cosmos change feed. The LLM
work itself is done by Microsoft Foundry / Azure OpenAI deployments
(e.g. `gpt-4o-mini` for extraction, `text-embedding-3-large` for embeddings);
Cosmos is the storage/search layer, not the model.

That architecture is not Cosmos-specific. The pipeline — extraction,
summarization, reconciliation, procedural synthesis — is application logic.
What a database must provide is: durable storage of turns and derived
memories, vector search, full-text search, filtering, change notification,
tenant isolation, and expiry.

Azure SQL Database / SQL Server now provides all of those primitives:

- Native `VECTOR` type, DiskANN vector indexes (`CREATE VECTOR INDEX`),
  `VECTOR_SEARCH` for approximate nearest-neighbor search, and
  `VECTOR_DISTANCE` for exact comparison.
- Full-text search with BM25 ranking (`FREETEXTTABLE`, `CONTAINSTABLE`).
- Hybrid search by combining vector and full-text ranks with Reciprocal
  Rank Fusion (RRF) in a single query.
- `AI_GENERATE_EMBEDDINGS` with external model objects, plus
  `sp_invoke_external_rest_endpoint` for model calls from T-SQL.
- JSON columns/functions, temporal tables, row-level security (RLS),
  Change Tracking and Change Data Capture (CDC).

### Why SQL is a compelling home for agent memory

1. **Memory next to operational data.** Most enterprise agents act on data
   that already lives in SQL: customers, orders, tickets, entitlements,
   claims. Memory in the same database can be joined to that data in one
   query, under one transaction, one security model, one backup/restore
   story. "Facts about this customer" joined to open tickets and recent
   orders is a single `SELECT`, not an application-level merge across two
   databases.
2. **Relational integrity.** A fact's `source_turn_ids` can be real foreign
   keys. Conflict links are a join table. Supersede chains are enforced
   references, not conventions in JSON documents.
3. **Stronger tenant isolation.** RLS predicates enforced by the engine,
   versus Cosmos partition-key separation, which the toolkit itself notes
   is not an access-control boundary.
4. **Runs anywhere SQL runs.** Azure SQL Database, Azure SQL Managed
   Instance, SQL Server 2025 on-premises, SQL database in Fabric, or a
   local container for development. No separate vector database to
   provision and keep in sync.
5. **Familiar operations.** Existing DBA tooling, auditing, point-in-time
   restore, geo-replication, Always Encrypted, dynamic data masking.

### Non-goals

- Replacing Cosmos DB for globally distributed, multi-region-write,
  document-native workloads. Cosmos remains better there (see §11).
- Shipping a model. Like the Cosmos toolkit, this SDK calls Foundry /
  Azure OpenAI (or any chat/embedding client the caller injects).
- A general-purpose RAG framework. This is agent memory: turns in,
  derived memory out, recall at prompt time.

---

## 2. Design principles

1. **API parity with CosmosMemoryClient where it makes sense.** Same method
   names and semantics, so developers can migrate, compare, and so an
   Agent Framework context provider can target either backend. Diverge
   only where SQL idioms are clearly better (e.g. `search` instead of
   `search_cosmos`, with `search_cosmos` kept as an alias during preview
   if parity is valued).
2. **The pipeline is database-agnostic; the store is pluggable.** Extraction
   prompts, reconciliation rules, procedural evidence rules, and secret
   redaction should be shared logic, not forked per backend.
3. **Everything derived is traceable.** Every fact/episode/procedure cites
   the turns it came from; every superseded record points at its
   replacement; conflicts are linked, never silently overwritten.
4. **Search is one query.** Hybrid ranking, filters, slots, and conflict
   annotation happen in T-SQL, not N round trips.
5. **Safe by default.** Secret redaction before embedding/storage, RLS on
   tenant, candidate procedures hidden from search/prompt injection until
   evidence activates them.

---

## 3. API surface

Package sketch: `azure-sql-agent-memory`, module `azure.sql.agent_memory`,
sync client `SqlMemoryClient`, async mirror `AsyncSqlMemoryClient`
(local-buffer methods synchronous; database/retrieval/processing methods
awaited), driver `mssql-python`.

```python
pip install azure-sql-agent-memory

from azure.sql.agent_memory import SqlMemoryClient

memory = SqlMemoryClient(
    connection_string=...,              # or server/database/credential args
    ai_foundry_endpoint=...,
    embedding_deployment_name="text-embedding-3-large",
    chat_deployment_name="gpt-4o-mini",
    tenant_id="default",
)

memory.create_memory_store()            # idempotent DDL: schema, tables, indexes

memory.upsert_memory(user_id=USER, thread_id=THREAD, role="user",
                     content="I prefer window seats.")
memory.upsert_memory(user_id=USER, thread_id=THREAD, role="agent",
                     content="Noted — window seat it is.")

memory.process_now(user_id=USER, thread_id=THREAD)

hits = memory.search("seat preference", user_id=USER, top_k=5,
                     preference_slot=True, procedure_slot=True)
print(memory.get_user_summary(USER))
print(memory.build_procedural_context(USER, task="Book a flight"))
```

### 3.1 Connection / setup

| Method | Purpose |
|---|---|
| `SqlMemoryClient(...)` | Configure connection, model clients, tenant, processor. Optional auto-connect. |
| `connect()` | Connect to an existing store; validate schema version and required indexes. |
| `create_memory_store()` | Create schema/tables/indexes if missing (idempotent); validate if present. |
| `validate_topology()` | Diagnostic: tables, vector/full-text indexes, RLS policy, CDC/CT state. |
| `close()` | Close connections and owned credentials. |

Constructor options mirror the Cosmos client where applicable:
`embedding_deployment_name`, `embedding_dimensions`, `chat_deployment_name`,
`use_default_credential`, `enable_turn_embeddings`, `embeddings_client`,
`chat_client`, `processor`, `cadence_thresholds`, `tenant_id`. SQL-specific
additions: `connection_string` / `server` + `database`, `schema_name`
(default `agent_memory`), `embedding_mode` (`"foundry"` | `"in_database"`),
`isolation` (`"rls"` | `"filter"` | `"database_per_tenant"`).

### 3.2 Memory CRUD

| Method | Notes |
|---|---|
| `add_local()`, `get_local()`, `update_local()`, `delete_local()` | In-memory buffer, same as Cosmos toolkit. |
| `upsert_memory(user_id, role, content, memory_type='turn', thread_id=None, metadata=None, tags=None, ttl=None, salience=None, embedding=None, created_at=None) -> str` | Insert/update one turn or memory; returns id. Secret redaction before store/embed. |
| `push_to_cosmos()` → `push()` | Flush local buffer in one transaction (batch insert). |
| `get_memories(...)` | Filter by id/user/thread/role/type/tags/salience/confidence/date; `include_superseded`. |
| `get_memory_history(memory_id, user_id)` | Supersede chain, most recent first. |
| `update_memory(memory_id, *, user_id, memory_type, content=None, ...)` | Point update; re-embed if text changed. |
| `delete_memory(memory_id, *, user_id, memory_type)` | Cascades to records folded into it (duplicate/combined/procedure). |
| `delete_turn(turn_id, *, user_id)` | |
| `delete_thread(user_id, thread_id, include_summary=True)` | Turns + summary; derived facts/episodes/procedures kept. |
| `delete_thread_summary()`, `delete_user_summary()` | |
| `get_thread(thread_id, user_id=None, recent_k=None, ...)` | Turns oldest-first. |
| `get_thread_summary(user_id, thread_id)` | |
| `get_episodes(user_id, thread_id=None, recent_k=None)` | Active episodes, newest first. |
| `get_user_summary(user_id)` | Cross-thread profile. |

### 3.3 Retrieval / search

| Method | Notes |
|---|---|
| `search(search_terms, user_id=None, top_k=5, memory_types=None, thread_id=None, tags_all=None, tags_any=None, min_salience=None, min_confidence=None, created_after=None, created_before=None, include_episodes=False, include_turns=False, include_summaries=False, preference_slot=False, procedure_slot=False)` | Hybrid vector + full-text (RRF). Facts by default. Conflict annotation via `conflicts_with`. Slots reserve results for best preference fact / active situational procedure. |
| `search_turns(search_terms, user_id, ...)` | Hybrid search over raw turns (requires turn embeddings). |
| `search_summaries(search_terms, user_id, ...)` | Hybrid search over thread/user summaries. |
| `search_episodic_memories(user_id, search_terms, top_k=5, ...)` | |
| `retrieve_procedures(user_id, search_terms, top_k=5, procedure_kind=None, status='active')` | Rank procedures by relevance to a task. |
| `get_procedural_memories(user_id, ...)` | Including candidates. |
| `get_procedural_history(user_id, limit=10)` | |
| `get_procedural_prompt(user_id)` | Standing instructions or `None`. |
| `build_procedural_context(user_id, task=None) -> str` | Prompt block: active `applies='always'` rules (≤10, ≤2 KB) plus nearest situational rule for `task`. |
| `build_episodic_context(user_id, query, top_k=3) -> str` | Formatted episodic context for prompt injection. |

### 3.4 Processing pipeline

| Method | Notes |
|---|---|
| `extract_memories(user_id, thread_id, recent_k=None)` | Extract facts from unextracted turns. |
| `extract_episodes(user_id, thread_id, flush=False)` | Segment turn stream into episodes. |
| `synthesize_procedural(user_id)` | Learn instructions/habits/skills from behavioral facts + episode lessons. |
| `generate_thread_summary(user_id, thread_id)` | |
| `generate_user_summary(user_id)` | |
| `reconcile(user_id, n=None)` | Fold duplicates, combine related facts, link conflicts. |
| `process_now(*, user_id, thread_id)` | Run configured processor immediately. |
| `process_now_and_wait(*, user_id, thread_id, timeout=30)` | For remote-processor tests/demos. |

### 3.5 Tagging

`add_tags(memory_id, user_id, memory_type, tags)`,
`remove_tags(...)`, `list_tags(user_id, thread_id=None, prefix=None,
include_sys=False)`.

### 3.6 Extension points

- `InProcessProcessor` / `AsyncInProcessProcessor` — default, zero infra.
- `RemoteProcessor` / `AsyncRemoteProcessor` — marker; work happens in an
  Azure Function / worker watching Change Tracking or CDC (§8).
- `MemoryProcessor` protocol for custom backends.
- `MemoryRecord`, `MemoryType`, `MemoryRole` models/enums.
- Injectable `chat_client` / `embeddings_client` (must be thread-safe for
  the sync pipeline, which parallelizes combine calls).

---

## 4. Memory model

Same taxonomy as the Cosmos toolkit:

| Type | Meaning | Written by | TTL |
|---|---|---|---|
| Turn | Raw message (`user` / `agent` / `tool` / `system`) | `upsert_memory` | none |
| Fact | Declarative knowledge ("user prefers window seats") | `extract_memories` | none |
| Episodic | Bounded experience: situation → action → outcome, with lessons | `extract_episodes` | 90 days |
| Procedural | How the assistant should act (`instruction` / `habit` / `skill`) | `synthesize_procedural` | none, optional `valid_until` |
| Thread summary | Incrementally updated rollup of one thread | `generate_thread_summary` | none |
| User summary | Cross-thread profile | `generate_user_summary` | none |

Facts carry `confidence` (0.0–1.0: 0.9–1.0 directly stated; 0.7–0.9 clearly
implied; 0.5–0.7 inferred; <0.5 speculative, normally not extracted),
`salience`, `assertion` (`stated` / `decided` / `suggested` / `observed` /
`directive` / `correction` — only user turns can ground `directive` or
`correction`), `subject`, `attribute`, `entities`, `category`
(`preference` / `requirement` / `biographical` / `other`), and
`source_turn_ids`.

Procedures carry `procedure_kind`, `status` (`candidate` / `active`),
`applies` (`always` / `when`), activation `conditions`, `valid_until`, and
evidence counters. Activation rules mirror the Cosmos toolkit: an
instruction activates when taught/corrected; a habit when corrected or
supported on two different dates; a skill when it succeeds in episodes on
two different dates or is endorsed. Candidates are hidden from search and
prompt injection.

Reconciliation mirrors the Cosmos toolkit: duplicates (cosine ≥ 0.85,
model-verified, numbers/names/negation check) are retired into a survivor
with `supersede_reason='duplicate'`; facts about one thing are combined
into a verified fact (`'combined'`); conflicting facts (`update` /
`inconsistent`) both stay active and are linked, surfaced in search as
`conflicts_with` so the agent can ask the user which is right.

Secret redaction: every write (raw turns included) is scanned for
fixed-format credentials (private keys, account keys, connection strings,
SAS signatures, JWTs, bearer/basic auth, known API-key formats, passwords
in URLs), replaced with `[REDACTED-SECRET]` before embedding or storage,
and tagged `sys:secret`. Unformatted secrets are left to extraction
prompts, which forbid storing them.

---

## 5. Schema

One schema, default `agent_memory`. All tables carry `tenant_id` and
`user_id`; `thread_id` is a filter, not the row identity — everything
one owner knows is queryable together, and cross-thread recall is a filter,
not a fan-out.

```sql
CREATE SCHEMA agent_memory;
GO

CREATE TABLE agent_memory.turns (
    id            UNIQUEIDENTIFIER NOT NULL DEFAULT NEWSEQUENTIALID(),
    tenant_id     NVARCHAR(128)    NOT NULL,
    user_id       NVARCHAR(128)    NOT NULL,
    thread_id     NVARCHAR(128)    NOT NULL,
    role          NVARCHAR(16)     NOT NULL
                  CHECK (role IN ('user','agent','tool','system')),
    content       NVARCHAR(MAX)    NOT NULL,
    content_hash  BINARY(32)       NOT NULL,  -- SHA-256 of normalized content
    metadata      NVARCHAR(MAX)    NULL CHECK (ISJSON(metadata) = 1),
    salience      FLOAT            NULL,
    embedding     VECTOR(3072)     NULL,      -- dimension set at store creation
    expires_at    DATETIME2(3)     NULL,
    created_at    DATETIME2(3)     NOT NULL DEFAULT SYSUTCDATETIME(),
    CONSTRAINT PK_turns PRIMARY KEY (id),
    CONSTRAINT UQ_turn_scope UNIQUE (id, tenant_id, user_id)
);
```

Facts, episodes, and procedures share one `memories` table (the Cosmos
toolkit likewise co-locates them in one container), discriminated by
`memory_type`, so hybrid search is one index and one query:

```sql
CREATE TABLE agent_memory.memories (
    id               UNIQUEIDENTIFIER NOT NULL DEFAULT NEWSEQUENTIALID(),
    tenant_id        NVARCHAR(128)    NOT NULL,
    user_id          NVARCHAR(128)    NOT NULL,
    thread_id        NVARCHAR(128)    NULL,   -- origin thread, if any
    memory_type      NVARCHAR(16)     NOT NULL
                     CHECK (memory_type IN ('fact','episodic','procedural')),
    content          NVARCHAR(MAX)    NOT NULL,
    content_hash     BINARY(32)       NOT NULL,

    -- fact fields
    confidence       FLOAT            NULL CHECK (confidence BETWEEN 0 AND 1),
    salience         FLOAT            NULL,
    assertion        NVARCHAR(16)     NULL,   -- stated/decided/suggested/observed/directive/correction
    category         NVARCHAR(32)     NULL,   -- preference/requirement/biographical/other
    subject          NVARCHAR(512)    NULL,
    attribute        NVARCHAR(512)    NULL,
    entities         NVARCHAR(MAX)    NULL CHECK (ISJSON(entities) = 1),

    -- procedural fields
    procedure_kind   NVARCHAR(16)     NULL,   -- instruction/habit/skill
    status           NVARCHAR(16)     NOT NULL DEFAULT 'active', -- candidate/active
    applies          NVARCHAR(16)     NULL,   -- always/when
    conditions       NVARCHAR(MAX)    NULL,
    valid_until      DATE             NULL,
    version          INT              NOT NULL DEFAULT 1,

    -- lifecycle / reconciliation
    superseded_by    UNIQUEIDENTIFIER NULL,
    superseded_at    DATETIME2(3)     NULL,
    supersede_reason NVARCHAR(16)     NULL,   -- duplicate/combined/procedure
    merged_from      NVARCHAR(MAX)    NULL CHECK (ISJSON(merged_from) = 1),

    metadata         NVARCHAR(MAX)    NULL CHECK (ISJSON(metadata) = 1),
    embedding        VECTOR(3072)     NOT NULL,
    expires_at       DATETIME2(3)     NULL,   -- episodes: created_at + 90 days
    created_at       DATETIME2(3)     NOT NULL DEFAULT SYSUTCDATETIME(),
    updated_at       DATETIME2(3)     NOT NULL DEFAULT SYSUTCDATETIME(),
    CONSTRAINT PK_memories PRIMARY KEY (id),
    CONSTRAINT UQ_memory_scope UNIQUE (id, tenant_id, user_id),
    CONSTRAINT FK_memory_superseded FOREIGN KEY (superseded_by, tenant_id, user_id)
        REFERENCES agent_memory.memories (id, tenant_id, user_id)
);
```

Provenance as a real join table instead of an id array:

```sql
CREATE TABLE agent_memory.memory_sources (
    memory_id  UNIQUEIDENTIFIER NOT NULL,
    turn_id    UNIQUEIDENTIFIER NOT NULL,
    tenant_id  NVARCHAR(128)    NOT NULL,
    user_id    NVARCHAR(128)    NOT NULL,
    CONSTRAINT PK_memory_sources PRIMARY KEY (memory_id, turn_id),
    CONSTRAINT FK_source_memory FOREIGN KEY (memory_id, tenant_id, user_id)
        REFERENCES agent_memory.memories (id, tenant_id, user_id),
    CONSTRAINT FK_source_turn FOREIGN KEY (turn_id, tenant_id, user_id)
        REFERENCES agent_memory.turns (id, tenant_id, user_id)
);
CREATE UNIQUE INDEX UQ_turn_owner ON agent_memory.turns (tenant_id, user_id, created_at, id);
CREATE UNIQUE INDEX UQ_memory_owner ON agent_memory.memories (tenant_id, user_id, id);
```

Summaries, conflicts, cursors, tags:

```sql
CREATE TABLE agent_memory.summaries (
    id           UNIQUEIDENTIFIER NOT NULL DEFAULT NEWSEQUENTIALID(),
    tenant_id    NVARCHAR(128)    NOT NULL,
    user_id      NVARCHAR(128)    NOT NULL,
    summary_type NVARCHAR(16)     NOT NULL CHECK (summary_type IN ('thread','user')),
    thread_id    NVARCHAR(128)    NULL,       -- NULL for user summary
    content      NVARCHAR(MAX)    NOT NULL,
    embedding    VECTOR(3072)     NULL,
    covers_until DATETIME2(3)     NULL,       -- watermark of turns folded in
    created_at   DATETIME2(3)     NOT NULL DEFAULT SYSUTCDATETIME(),
    CONSTRAINT PK_summaries PRIMARY KEY (id),
    CONSTRAINT UQ_summary_scope UNIQUE (id, tenant_id, user_id)
);
CREATE UNIQUE INDEX UQ_summary_owner ON agent_memory.summaries (tenant_id, user_id, id);
-- Latest summary per (tenant, user, type, thread) via filtered unique index
-- on a computed is_current flag, or simply MAX(created_at) point reads.

CREATE TABLE agent_memory.conflict_links (
    tenant_id  NVARCHAR(128)    NOT NULL,
    user_id    NVARCHAR(128)    NOT NULL,
    fact_a     UNIQUEIDENTIFIER NOT NULL,
    fact_b     UNIQUEIDENTIFIER NOT NULL,
    kind       NVARCHAR(16)     NOT NULL CHECK (kind IN ('update','inconsistent')),
    created_at DATETIME2(3)     NOT NULL DEFAULT SYSUTCDATETIME(),
    CONSTRAINT PK_conflict_links PRIMARY KEY (tenant_id, user_id, fact_a, fact_b),
    CONSTRAINT CK_conflict_order CHECK (fact_a < fact_b),
    CONSTRAINT FK_conflict_left FOREIGN KEY (fact_a, tenant_id, user_id)
        REFERENCES agent_memory.memories (id, tenant_id, user_id),
    CONSTRAINT FK_conflict_right FOREIGN KEY (fact_b, tenant_id, user_id)
        REFERENCES agent_memory.memories (id, tenant_id, user_id)
);

CREATE TABLE agent_memory.cursors (
    tenant_id   NVARCHAR(128) NOT NULL,
    user_id     NVARCHAR(128) NOT NULL,
    thread_id   NVARCHAR(128) NOT NULL DEFAULT '',  -- '' = user-scoped cursor
    step        NVARCHAR(32)  NOT NULL,  -- extract/episodes/summary/dedup/procedural
    turn_count  BIGINT        NOT NULL DEFAULT 0,
    last_turn_at DATETIME2(3) NULL,
    last_run_at  DATETIME2(3) NULL,
    owner       NVARCHAR(32)  NULL,      -- last processor backend that wrote
    CONSTRAINT PK_cursors PRIMARY KEY (tenant_id, user_id, thread_id, step)
);

CREATE TABLE agent_memory.tags (
    tenant_id   NVARCHAR(128)    NOT NULL,
    user_id     NVARCHAR(128)    NOT NULL,
    memory_id   UNIQUEIDENTIFIER NOT NULL,
    memory_type NVARCHAR(16)     NOT NULL,
    tag         NVARCHAR(128)    NOT NULL,
    CONSTRAINT PK_tags PRIMARY KEY (tenant_id, user_id, memory_id, tag),
    CONSTRAINT FK_tag_memory FOREIGN KEY (memory_id, tenant_id, user_id)
        REFERENCES agent_memory.memories (id, tenant_id, user_id)
);
```

Notes:

- **Engine-enforced ownership:** all six relationships use real composite FKs
  to `(id, tenant_id, user_id)` candidate keys. No SDK-only FK fallback.
  Single-column surrogate PKs remain suitable for full-text/DiskANN indexes;
  tenant/user lookup shapes are separate unique indexes. All FKs use NO ACTION.
- **Executable Phase 0 schema v2:** `sql/001_schema.sql` is canonical, bundled
  into Python and embedded in .NET. It uses integer identity PKs (turns: bigint;
  memories/summaries: int), scoped public UUIDs, 128-code-unit BIN2 scope keys,
  and VECTOR(1536); this sketch retains future-phase fields and UUID examples.
  CHECK constraints reject trailing-space scope aliases in the executable DDL.
  `memory_sources` and `tags` are canonical relational storage; SDK source UUID
  and tag arrays are projected on reads, not separately persisted copies.
- **Deployment:** v2 is fresh-store-only; v1 deployment fails explicitly without
  altering v1 tables. Migration/backfill must validate every tenant's references
  under a separately reviewed migration; never drop production data to upgrade.
- **Writes and TTL:** sources must exist in the same scope before upsert; missing
  sources roll back the entire write. Duplicate source/tag inputs become sets
  ordered by first occurrence. TTL cleanup explicitly removes dependent links,
  clears supersession references, then deletes expired parents atomically.
  Expiring a source turn removes its provenance link from surviving memories.
- **Topology:** both SDKs require schema v2, three single-id PKs, six enabled,
  trusted, noncascading FKs with exact endpoint/column mappings, and 18 RLS
  predicates. Missing/disabled/untrusted/wrong-key FKs fail validation.

- **Embedding dimension** is fixed at store creation (e.g. 3072 for
  `text-embedding-3-large`, 1536 for `text-embedding-3-small`, 384 for a
  local model). Changing models means a new column/table and backfill;
  `create_memory_store(embedding_dimensions=...)` records it in a
  `store_config` table and `connect()` validates it.
- **Temporal tables** are an alternative to hand-rolled supersede chains
  for `memories` history. The supersede model above is kept for parity
  with the Cosmos toolkit's semantics (merged_from, reasons, conflict
  following); temporal history can be layered underneath for audit.
- **Identifiers** (`tenant_id`, `user_id`, `thread_id`): non-empty strings,
  ≤128 UTF-16 code units, no leading/trailing whitespace; validated client-side,
  matching Cosmos toolkit rules so ids are portable across backends.

---

## 6. Indexes

```sql
-- Point reads / owner scans
CREATE INDEX IX_memories_owner_type
    ON agent_memory.memories (tenant_id, user_id, memory_type, created_at DESC)
    INCLUDE (status, confidence, salience, superseded_by);

-- Active-only retrieval (the common case)
CREATE INDEX IX_memories_active
    ON agent_memory.memories (tenant_id, user_id, memory_type)
    WHERE superseded_by IS NULL AND status = 'active';

-- Standing instructions for prompt injection
CREATE INDEX IX_memories_standing
    ON agent_memory.memories (tenant_id, user_id)
    WHERE memory_type = 'procedural' AND status = 'active' AND applies = 'always';

-- Exact-duplicate skip at write time
CREATE UNIQUE INDEX UX_memories_content_hash
    ON agent_memory.memories (tenant_id, user_id, thread_id, content_hash)
    WHERE superseded_by IS NULL;

-- Thread replay
CREATE INDEX IX_turns_thread
    ON agent_memory.turns (tenant_id, user_id, thread_id, created_at);

-- Vector ANN (DiskANN)
CREATE VECTOR INDEX IX_memories_embedding
    ON agent_memory.memories (embedding)
    WITH (METRIC = 'cosine', TYPE = 'DISKANN');

CREATE VECTOR INDEX IX_summaries_embedding
    ON agent_memory.summaries (embedding)
    WITH (METRIC = 'cosine', TYPE = 'DISKANN');
-- turns vector index only if enable_turn_embeddings

-- Full-text (BM25)
CREATE FULLTEXT CATALOG agent_memory_ft AS DEFAULT;
CREATE FULLTEXT INDEX ON agent_memory.memories (content)
    KEY INDEX PK_memories;   -- single-column surrogate key
CREATE FULLTEXT INDEX ON agent_memory.turns (content)
    KEY INDEX PK_turns;
CREATE FULLTEXT INDEX ON agent_memory.summaries (content)
    KEY INDEX PK_summaries;
```

Implementation notes:

- Full-text indexes need a unique, single-column, non-nullable key index.
  The surrogate PKs in §5 provide that key directly. Separate scoped
  unique indexes support owner lookups and composite foreign keys.
- DiskANN vector indexes support insert/update/delete with asynchronous
  maintenance; queries can combine ANN retrieval with ordinary filters,
  joins, and security predicates. For small per-user memory sets, exact
  `VECTOR_DISTANCE` kNN over the owner's partition may be cheaper and
  perfectly accurate — the SDK should choose exact vs. ANN by row count /
  selectivity, the same "two hybrid searches" behavior SQL itself applies.
- Filtered indexes keep candidate/superseded/expired rows out of the hot
  paths. Expired episodes are excluded by `expires_at` predicate even
  before cleanup deletes them (§10).

---

## 7. Hybrid search

One parameterized query implements `search()`:

1. **Vector leg:** `VECTOR_SEARCH` ANN (or exact `VECTOR_DISTANCE` for
   small owner sets) over active memories of the requested types.
2. **Keyword leg:** `FREETEXTTABLE` BM25 over `content`.
3. **Fusion:** Reciprocal Rank Fusion, `score = Σ 1 / (60 + rank)`.
4. **Filters:** tenant/user (plus RLS), type, thread, tags (`EXISTS` over
   `tags`), confidence/salience floors, date range, `valid_until`,
   not superseded, not expired, procedures active-only.
5. **Slots:** `preference_slot` / `procedure_slot` reserve one `top_k`
   place each for the best-matching preference fact / active situational
   procedure, ranked by vector similarity; empty slots backfill from the
   ranked list; results carry `retrieval = {rank, slot}`.
6. **Conflicts:** left-join `conflict_links` and return up to two newest
   conflicting active facts per result as `conflicts_with`.
7. **Blending:** `include_summaries` / `include_turns` append summary/turn
   hits after memory hits, deduped by content hash.

Sketch:

```sql
DECLARE @q VECTOR(3072) = @query_embedding;  -- from Foundry or AI_GENERATE_EMBEDDINGS
DECLARE @k INT = 5;

WITH vec AS (
    SELECT m.id,
           ROW_NUMBER() OVER (ORDER BY v.distance) AS rnk
    FROM VECTOR_SEARCH(
             TABLE = agent_memory.memories AS m,
             COLUMN = embedding,
             SIMILAR_TO = @q,
             METRIC = 'cosine',
             TOP_N = 50) AS v
    JOIN agent_memory.memories m2 ON m2.id = v.id  -- shape depends on engine version
    WHERE m2.tenant_id = @tenant AND m2.user_id = @user
      AND m2.superseded_by IS NULL AND m2.status = 'active'
      AND m2.memory_type IN ('fact')              -- + caller filters
      AND (m2.expires_at IS NULL OR m2.expires_at > SYSUTCDATETIME())
),
kw AS (
    SELECT ft.[KEY] AS id,
           ROW_NUMBER() OVER (ORDER BY ft.RANK DESC) AS rnk
    FROM FREETEXTTABLE(agent_memory.memories, content, @search_terms, 50) ft
    JOIN agent_memory.memories m ON m.id = ft.[KEY]
    WHERE m.tenant_id = @tenant AND m.user_id = @user
      AND m.superseded_by IS NULL AND m.status = 'active'
      AND m.memory_type IN ('fact')
),
fused AS (
    SELECT COALESCE(vec.id, kw.id) AS id,
           COALESCE(1.0 / (60 + vec.rnk), 0) + COALESCE(1.0 / (60 + kw.rnk), 0) AS score
    FROM vec FULL OUTER JOIN kw ON kw.id = vec.id
)
SELECT TOP (@k) m.*, f.score
FROM fused f
JOIN agent_memory.memories m ON m.id = f.id
ORDER BY f.score DESC;
```

(All-stopword queries skip the keyword leg and run vector-only, matching
Cosmos toolkit behavior. Slot and conflict logic wrap this core query;
both are straightforward `UNION`/join additions in T-SQL.)

The differentiator query Cosmos cannot do — memory joined to business data:

```sql
SELECT f.content, f.confidence, t.ticket_id, t.status, o.order_total
FROM agent_memory.memories f
JOIN dbo.customers c  ON c.customer_id = @customer_id
LEFT JOIN dbo.tickets t ON t.customer_id = c.customer_id AND t.status = 'open'
LEFT JOIN dbo.orders  o ON o.customer_id = c.customer_id
WHERE f.tenant_id = @tenant AND f.user_id = c.agent_user_id
  AND f.memory_type = 'fact' AND f.superseded_by IS NULL;
```

---

## 8. Processing pipeline

Same steps, thresholds, and cost controls as the Cosmos toolkit:

| Step | Default cadence | Fires |
|---|---|---|
| Fact extraction | every 2 turns | `extract_memories` |
| Reconcile | every 5th extraction | `reconcile` (pool cap 50, hard cap 500) |
| Procedural synthesis | after each reconcile | `synthesize_procedural` |
| Thread summary | every 10 turns | `generate_thread_summary` |
| User summary | every 20 turns | `generate_user_summary` |
| Episode extraction | every 4 turns | `extract_episodes` |

Each `*_EVERY_N = 0` disables its step. Extraction reads context (recent
turns, thread summary, nearest stored facts) so replies like "yes, do
that" are written out in full and known facts are not restated.

### 8.1 In-process processor (default)

Thresholds trip inside `upsert_memory` / `push()`; steps run as background
tasks so writes return after commit. Zero infrastructure — `pip install`
and a connection string. Best for prototypes, low TPS, single-agent apps.

Advantage over Cosmos: cursor increments, memory writes, and conflict
links commit in **one transaction**. No counter documents drifting from
the data they count.

### 8.2 Remote processor (fleet / multi-agent / high TPS)

The SDK only writes turns. A sibling Azure Function app (or any worker)
watches for new turns and runs the pipeline:

- **Change Tracking** on `turns` (lightweight; "which rows changed since
  version N") polled by a timer-triggered Function, or the Azure
  Functions SQL trigger binding where available.
- **CDC** where before/after images or strict ordering/audit are needed;
  heavier, and availability varies by tier — Change Tracking is the
  default recommendation.
- Durable Functions orchestrator chains activities (extract → reconcile →
  procedural → summaries) with an activity time budget; cursors make
  every step resumable and idempotent.

Backend exclusivity (`MEMORY_PROCESSOR_OWNER = inprocess | remote`) works
as in the Cosmos toolkit: set it on both sides so SDK auto-trigger and
the Function app never double-process; cursor rows stamp `owner` as a
misconfiguration audit signal. In SQL this can be strengthened from
advisory to enforced with an application lock (`sp_getapplock`) per
(tenant, user) during pipeline steps.

### 8.3 Consistency rules

- A pipeline step reads turns after its cursor, writes derived memories,
  and advances the cursor atomically.
- Reconcile applies folds/links it found even if it hits its deadline;
  the next pass continues from the cursor.
- Deleting a fact/procedure deletes records folded into it, in one
  transaction (Cosmos does this one document at a time with resume logic;
  SQL does not need to).

---

## 9. Embeddings and model calls

Two supported modes, selectable per store:

1. **Foundry from the SDK (default, parity with Cosmos toolkit).** The
   client calls Azure OpenAI / Foundry chat + embedding deployments
   (`gpt-4o-mini`, `text-embedding-3-large` by default), or injected
   custom clients. Works against any SQL target, including on-premises
   and local containers.
2. **In-database embeddings (Azure SQL).** External model objects +
   `AI_GENERATE_EMBEDDINGS(content USE MODEL ...)` let T-SQL embed on
   write — including writes that bypass the SDK (stored procedures,
   triggers, bulk loads). Chat/extraction still runs in the SDK/Function
   (or via `sp_invoke_external_rest_endpoint` for fully in-database
   pipelines, at the cost of holding model credentials in the database
   and doing LLM orchestration in T-SQL — not recommended as default).

Either way, redaction happens before embedding, and a failed embedding on
update keeps the previous vector (logged), matching Cosmos behavior;
the vector is dropped only if the old text held a credential.

---

## 10. Tenant isolation, security, TTL

**Tenancy.** `tenant_id` = app/customer/environment; client binds to one
tenant at construction; every read/write stays inside it. `user_id` =
memory owner (a user or an agent). Isolation options, weakest to
strongest:

1. `filter` — SDK adds `tenant_id` predicates (parity with Cosmos).
2. `rls` (recommended) — row-level security policy with a predicate on
   `SESSION_CONTEXT(N'tenant_id')`; the SDK sets session context on each
   connection. Engine-enforced even if application code forgets a filter.
3. `database_per_tenant` — separate database (or schema) per tenant for
   hard isolation, regulated data, or per-tenant backup/restore.

```sql
CREATE FUNCTION agent_memory.tenant_predicate(@tenant_id NVARCHAR(256))
RETURNS TABLE WITH SCHEMABINDING AS
RETURN SELECT 1 AS ok
WHERE @tenant_id = CAST(SESSION_CONTEXT(N'tenant_id') AS NVARCHAR(256));

CREATE SECURITY POLICY agent_memory.tenant_policy
ADD FILTER PREDICATE agent_memory.tenant_predicate(tenant_id)
    ON agent_memory.turns,
ADD FILTER PREDICATE agent_memory.tenant_predicate(tenant_id)
    ON agent_memory.memories,
ADD FILTER PREDICATE agent_memory.tenant_predicate(tenant_id)
    ON agent_memory.summaries
WITH (STATE = ON);
```

**TTL / expiry.** Cosmos has per-item TTL; SQL does not. Episodes get
`expires_at = created_at + 90 days` (configurable); all read paths filter
expired rows immediately, and a cleanup job deletes them in batches:

```sql
EXEC agent_memory.cleanup_expired
    @tenant_id = @tenant, @user_id = @user, @batch_size = 1000;
```

The procedure removes dependent links before parents in one transaction;
raw parent deletes are rejected while references remain.

Run from the remote processor Function on a timer, SQL Agent (Managed
Instance / on-premises), or an elastic job. Same mechanism can enforce
retention policies for turns/summaries where required. This is a real,
if small, operational addition versus Cosmos.

**Other security.** TLS + Entra ID authentication preferred over SQL
logins; least-privilege database role for the SDK (DML on `agent_memory`
schema only); auditing via Azure SQL auditing / ledger where required;
Always Encrypted is generally incompatible with vector/full-text search
over the same columns — encrypt at rest (TDE) and rely on RLS + redaction.

---

## 11. Comparison with the Cosmos toolkit

| Capability | Cosmos toolkit | SQL design |
|---|---|---|
| Raw turns, facts, episodes, procedures, summaries | ✅ containers | ✅ tables |
| Vector search | ✅ DiskANN / quantizedFlat / flat | ✅ DiskANN + exact kNN |
| Full-text / BM25 | ✅ | ✅ |
| Hybrid search (RRF) | ✅ | ✅ one T-SQL query |
| Preference / procedure slots | ✅ | ✅ |
| Conflict linking + `conflicts_with` | ✅ | ✅ join table |
| Reconciliation (dedupe/combine) | ✅ LLM pipeline | ✅ same pipeline |
| Procedural evidence rules | ✅ | ✅ same rules |
| Secret redaction | ✅ | ✅ same scanner |
| In-process processing | ✅ | ✅ |
| Change-driven processing | ✅ change feed + Durable Functions | ✅ Change Tracking/CDC + Functions (more plumbing) |
| Per-item TTL | ✅ built in | ⚠️ `expires_at` + cleanup job |
| Tenant isolation | Partition key (not an access boundary) | ✅ RLS / DB-per-tenant, engine-enforced |
| Transactions across memory writes | ⚠️ multi-document, careful resume logic | ✅ native |
| Joins to operational data | ❌ application-level merge | ✅ same query |
| Referential integrity / provenance FKs | ❌ conventions | ✅ |
| Temporal history / audit | Hand-rolled supersede chains | ✅ supersede chains + optional temporal tables |
| Global multi-region writes | ✅ Cosmos strength | ❌ single-writer primary (geo-replication is async) |
| Elastic per-partition throughput | ✅ RU model | ⚠️ instance/DTU/vCore scaling; Hyperscale helps |
| Document shape flexibility | ✅ native JSON documents | ⚠️ JSON columns for metadata/entities |
| Runs on-premises / local container | ❌ Azure only (emulator aside) | ✅ SQL Server 2025 / container |
| In-database embeddings | ❌ | ✅ `AI_GENERATE_EMBEDDINGS` (Azure SQL) |
| Packaged SDK today | ✅ public preview, ~20k PyPI downloads/month | ❌ this proposal |

**Summary:** SQL can support the same architecture, and for the large
class of agents whose business data already lives in SQL it is arguably
the better home: one transaction, one security model, memory joinable to
operational data. Cosmos keeps the edge on global distribution, elastic
throughput, built-in TTL/change feed, and — decisively today — having
the packaged toolkit. The gap is product, not capability.

---

## 12. MVP scope and phasing

### Phase 0 — POC (validate the store)
- Schema + indexes (§5–6) on Azure SQL / local container.
- `upsert_memory`, `get_thread`, `search` (hybrid RRF), `get_memories`.
- Foundry embeddings from SDK; exact kNN vs. DiskANN comparison at
  10k/100k/1M memories.
- Success: parity search quality vs. Cosmos toolkit on a shared sample.

### Phase 1 — MVP SDK
- Full CRUD + tags + history (§3.2, §3.5).
- Fact extraction, thread/user summaries, reconcile with conflict links.
- Procedural memory: synthesis, activation rules, `build_procedural_context`,
  preference/procedure slots.
- In-process processor with cadence thresholds; secret redaction.
- RLS tenant isolation; TTL cleanup job.
- Sync + async clients; `mssql-python` driver.
- Samples: chat memory, customer-support agent joining memory to tickets.

### Phase 2 — Production hardening
- Episodic memory + habit/skill evidence rules; `build_episodic_context`.
- Remote processor: Change Tracking + Durable Functions template (`azd up`
  provisioning SQL + Foundry + Function app, mirroring Cosmos quickstart).
- In-database embedding mode (`AI_GENERATE_EMBEDDINGS`).
- Microsoft Agent Framework context provider (`SqlMemoryContextProvider`)
  beside the Cosmos one.
- Migration tool: Cosmos toolkit → SQL (export containers, import tables,
  re-embed or carry vectors if dimensions match).

### Phase 3 — Differentiation
- Memory-aware query helpers over business tables (typed joins, e.g.
  "facts for customer X" as a view/function).
- Temporal-table audit mode; ledger for tamper-evident memory.
- Multi-model embedding columns; re-embedding backfill tooling.
- .NET SDK (the Cosmos toolkit is Python-only today; SQL's enterprise
  base is heavily .NET — a first-class `Azure.Sql.AgentMemory` NuGet
  would be a genuine differentiator).

---

## 13. Open questions

1. **Naming / ownership.** `azure-sql-agent-memory` under the Azure SQL
   org, or a shared "agent memory" abstraction with Cosmos and SQL
   backends under one package? Shared pipeline code argues for one repo,
   two stores.
2. **API parity vs. SQL idiom.** Keep `search_cosmos`-style names for
   drop-in parity, or clean names (`search`, `push`) with aliases?
3. **Vector index maturity per target.** DiskANN GA status and syntax
   differ across Azure SQL Database, Managed Instance, SQL Server 2025,
   and Fabric; the SDK needs capability detection and exact-kNN fallback.
4. **Full-text tuning.** The single-id PK and scoped unique-key shape
   is settled (§5–6); validate plans and full-text language/stopword
   defaults per tenant.
5. **Change Tracking vs. CDC vs. SQL trigger binding** for the remote
   processor across tiers; retention windows vs. processor downtime.
6. **Embedding dimension lock-in.** Store creation fixes `VECTOR(n)`;
   model migration story (dual columns, backfill, cutover) needs design
   before GA.
7. **Cost model.** Reconcile is the LLM-cost driver (one duplicate check
   per new fact with close neighbors). Same knobs as Cosmos
   (`DEDUP_EVERY_N`, pool size); validate defaults against SQL-side
   neighbor queries, which are cheaper than Cosmos cross-partition reads.
8. **Scale envelope.** Per-user memory is small; fleet-wide memory
   (millions of users) stresses indexes and RLS predicates differently
   than Cosmos partitions. Needs a load test and a Hyperscale story.
9. **Compliance.** Right-to-erasure (`delete_thread`, user purge),
   retention, data residency, and whether derived memories inherit the
   classification of source turns.
10. **.NET-first or Python-first?** Cosmos toolkit is Python; SQL's
    audience may reward .NET parity at launch rather than Phase 3.

---

## Appendix A. Where this SDK fits — application patterns

- **Customer-support / CRM agents:** memory joined to accounts, tickets,
  and entitlements in one query; procedures encode "always verify before
  refunding" per tenant.
- **Internal copilots over line-of-business data:** preferences and
  corrections remembered beside the ERP/CRM tables they concern.
- **Regulated industries:** on-premises SQL Server, RLS, auditing,
  retention jobs, no data leaving the boundary for storage (model calls
  remain a separate decision).
- **Multi-tenant SaaS agents:** RLS or database-per-tenant isolation with
  per-tenant procedures and profiles.
- **Personal / team agents on a home or dev SQL instance:** the whole
  stack runs in one container; embeddings can be local-model sized
  (`VECTOR(384)`) with no cloud dependency for storage/search.

## Appendix B. References

- AzureCosmosDB/AgentMemoryToolkit — README, `Docs/public_api.md`,
  `Docs/concepts.md` (public preview, accessed Dec 2026).
- Microsoft Learn: Agent Memory Toolkit (Preview) — Azure Cosmos DB for NoSQL.
- Azure SQL Dev Corner: DiskANN vector indexes and vector search GA;
  `AI_GENERATE_EMBEDDINGS` and external models; hybrid search
  (BM25 + vector) in Microsoft SQL.
- Microsoft Agent Framework: `CosmosMemoryContextProvider`
  (`agent-framework-azure-cosmos-memory`) — the integration pattern a SQL
  provider would mirror.
