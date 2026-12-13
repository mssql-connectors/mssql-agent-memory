# How the memory APIs work

> **Implemented behavior, not a promise of the whole roadmap.** Verified against
> repository commit `199070762049d21278edd67ea5d97ae37ffc8b6e` (December 13, 2026).
> This is an experimental SDK, not an official Microsoft release or a
> production-ready memory service. The [original design](SQL-Agent-Memory-Design.md)
> contains proposed APIs and future behavior; use this guide for what callers can
> actually do today. [Source map](#source-map) identifies the implementation.

## The picture in one minute

```mermaid
flowchart LR
    App["Your app or agent"] --> SDK["Python or .NET core SDK"]
    App --> AF["Optional Agent Framework context provider"]
    AF --> SDK
    SDK --> Redact["Validate and redact text"]
    Redact --> Embed["Your embedding provider: 1536 numbers"]
    Embed --> SQL["Parameterized SQL procedures"]
    Redact -->|"turns: no embedding call"| SQL
    subgraph DB["SQL database / agent_memory schema"]
        SQL --> RLS["Tenant AND user RLS"]
        RLS --> Turns["turns: conversation messages"]
        RLS --> Memories["memories: facts, episodes, procedures"]
        RLS --> Links["memory_sources and tags"]
        RLS --> Reserved["summaries and conflict_links: schema foundation"]
        Memories --> Exact["Default: exact cosine search"]
        Memories --> ANN["Optional: DiskANN v3"]
        Memories --> FTS["Full-text search"]
        Exact --> RRF["Merge ranks with RRF"]
        ANN --> RRF
        FTS --> RRF
    end
    RRF -->|"rows, not an answer"| App
```

**The SDK remembers what you give it; it does not yet decide what to remember.**
A turn is the original message. A memory is a separately supplied statement,
experience, or instruction. Appending a turn does **not** extract a fact, call a
chat model, or make that turn searchable through `search`.

| Capability | Status today | What this means for your app |
| --- | --- | --- |
| Create/validate store, append turns, upsert memories, read pages | **Implemented** in Python sync/async and .NET async | Use the core methods below without Agent Framework. |
| Hybrid search over `memories` | **Implemented** | Exact cosine plus full-text by default; explicitly opt into DiskANN. |
| Fact, episodic, procedural records | **Implemented storage** | You supply the content and kind; these are not automatically learned. |
| Redaction, source links, tags, TTL filtering/cleanup, tenant+user RLS | **Implemented foundations** | Still require trusted identity, operational scheduling, and host security policy. |
| Agent Framework recall and textual turn capture | **Implemented POC** in both languages | Framework hooks search before a run and store turns afterward; no automatic extraction. |
| Summaries, conflict links, `superseded_by` | **Schema only / partial foundation** | No public summary/conflict/supersede API. Search does not annotate conflicts or hide superseded records. |
| Automatic extraction, reconciliation, activation, processing cadence | **Planned, not implemented** | Your application must do any derivation and review itself. |
| In-database embeddings, model migration, automatic cleanup worker | **Planned, not implemented** | Supply an embedding provider and schedule explicit cleanup yourself. |

## Who is responsible for what?

| Caller | Responsibility | Timing |
| --- | --- | --- |
| Deployment operator | Provision a supported SQL database and users; run schema setup with deployment permissions; optionally create DiskANN | Before traffic; DiskANN only after enough real vectors exist |
| Trusted app service | Authenticate the person/agent; derive tenant and user IDs; supply connection and embedding provider | At startup and on every scoped call |
| Conversation handler or framework provider | Store textual turns, recall relevant memories, pass reference data to the model | Around each conversation run |
| Your derivation code or human curator | Decide whether a turn warrants a fact/episode/procedure; supply content, provenance, confidence and expiry | After recording the source turn; no SDK extraction pipeline exists yet |
| Trusted maintenance worker | Enumerate authorized scopes and call bounded cleanup | On an application-owned schedule |
| SQL engine | Store rows atomically per operation, enforce RLS/FKs, rank retrieval candidates | During each database call |

### What you must provide

| Input | Exact current expectation |
| --- | --- |
| Connection | Python uses **`mssql-python`** (`mssql_python` import); .NET uses `Microsoft.Data.SqlClient`. Inject a connection string securely, never in source or a committed `.env`. Python and .NET connection-string syntaxes are not interchangeable. |
| Identity | Python `Scope(tenant_id, user_id)` / .NET `MemoryScope(tenantId, userId)`, passed on every operation. IDs come from authenticated application state, not a prompt. Identifiers are 1-128 UTF-16 code units without surrounding whitespace. |
| Thread | A nonsecret identifier for the conversation. Required for turns; optional for memories. A missing search thread filter means recall across this user's threads, not across users. |
| Embedding provider | Python object with `embed(text) -> Sequence[float]`; .NET `IEmbeddingProvider.EmbedAsync(text, cancellationToken) -> ValueTask<ReadOnlyMemory<float>>`. Return **1536 finite float32-compatible values**, with at least one nonzero value. Python's provider must be thread-safe for async use. |
| Model identity | `embedding_model` / `embeddingModel`: a stable identifier for the actual model/version/vector space. Both search legs exclude other model IDs. Do not silently repoint an existing ID at a different model. |
| Content and metadata | Nonblank text, a valid kind or role, and any provenance/tags/expiry you want. The SDK does not infer confidence or importance. |
| SQL platform | Native `VECTOR(1536)` plus full-text support, on a compatible Azure SQL / SQL Server 2025 build. Setup uses schema v2; it rejects v1 instead of migrating it. |

`connect` / `Connect` configures lazy connections. It is **not** a connectivity
or topology check. Each database operation opens and closes its own connection;
there is no core client `close()` method or caller-controlled transaction spanning
multiple SDK calls.

## The implemented API menu

Python names below apply to `SqlMemoryClient`; `AsyncSqlMemoryClient` has the
same method names and arguments, but calls are awaited. The .NET client is
`Azure.Sql.AgentMemory.SqlMemoryClient`. Optional .NET cancellation tokens are
omitted from the compact table. Examples assume `client`, `scope`, and an
embedding provider have already been configured.

### Connection and setup APIs

| API (Python / .NET) | Who calls it | When | Inputs | Returns | Side effects | Example |
| --- | --- | --- | --- | --- | --- | --- |
| `SqlMemoryClient(...)` / `new SqlMemoryClient(...)` | App or test host | Composition | Executor, embedding provider, model ID; optional redactor | Client | Stores dependencies; no SQL call | `SqlMemoryClient(executor, embeddings, embedding_model=model_id)` |
| `SqlMemoryClient.connect(...)` / `SqlMemoryClient.Connect(...)` | App host | Startup | Connection string, provider, model ID | Client (awaitable in Python async class) | Configures executor; does not open SQL yet | `SqlMemoryClient.connect(connection_string, embeddings, embedding_model=model_id)` |
| `create_memory_store(scope, *, schema_directory=None)` / `CreateMemoryStoreAsync(scope)` | Deployment operator | Initial deployment or reapply compatible scripts | Scope, deployment-privileged SQL executor; optional Python SQL resource directory | `None` / completed `Task` | Installs schema/tables/RLS/full-text/procedures/role, then validates; no DiskANN | `client.create_memory_store(scope)` |
| `validate_topology(scope)` / `ValidateTopologyAsync(scope)` | Operator/app startup check | Before relying on an existing store | Scope | One diagnostic row / `MemoryRow` | Opens SQL, reads metadata; raises on mismatch | `client.validate_topology(scope)` |
| `create_vector_index(scope, *, schema_directory=None)` / `CreateVectorIndexAsync(scope)` | Deployment operator | Optional, after at least 100 visible real vectors | Scope, deployment credentials | `None` / completed `Task` | Creates/verifies DiskANN v3; does not change preview policy | `client.create_vector_index(scope)` |

### Write, read, and lifecycle APIs

| API (Python / .NET) | Who calls it | When | Inputs | Returns | Side effects | Example |
| --- | --- | --- | --- | --- | --- | --- |
| `append_turns(scope, thread_id, turns)` / `AppendTurnsAsync(scope, threadId, turns)` | App/framework provider | After messages are available | Sequence of `Turn` objects with role, content, UUID and optional expiry | `None` / completed `Task` | Redacts text; atomically inserts missing turn IDs; **no embedding or extraction** | `client.append_turns(scope, "trip-1", [turn])` |
| `upsert_memory(scope, memory)` / `UpsertMemoryAsync(scope, memory)` | App/curator/your own derivation code | Once a derived memory is ready | `Memory`, including content and optional source-turn UUIDs | Python `UUID` / .NET `Guid` | Redacts, embeds, inserts or replaces supplied fields by scoped memory UUID; replaces source/tag sets transactionally | `client.upsert_memory(scope, Memory("Prefers window seats."))` |
| `get_thread(scope, thread_id, *, limit=100, after_id=0)` / `GetThreadAsync(scope, threadId, limit=100, afterId=0)` | App | Display or process stored messages | Scope, thread, paging values | List of turn rows | Read only; hides expired turns; insertion-ID order | `client.get_thread(scope, "trip-1", limit=20)` |
| `get_memories(scope, *, thread_id=None, kind=None, tag=None, limit=100, after_id=0)` / `GetMemoriesAsync(scope, threadId=null, kind=null, tag=null, limit=100, afterId=0)` | App/curator | Browse stored records | Optional single thread/kind/tag and paging values | List of memory rows | Read only; hides expired rows; no model filter and no active/superseded filter | `client.get_memories(scope, kind="fact", tag="travel")` |
| `search(scope, query, options=None)` / `SearchAsync(scope, query, options=null)` | App/framework provider | Before generating an answer | Query text and `SearchOptions` | Ranked list of memory rows with score/ranks | Redacts and embeds query; SQL hybrid retrieval; does not generate an answer | `client.search(scope, "seat preference", SearchOptions(kind="fact"))` |
| `cleanup_expired(scope, *, batch_size=1000)` / `CleanupExpiredAsync(scope, batchSize=1000)` | Maintenance worker | Scheduled by your app | Scope, batch size 1-10000 | `None` / completed `Task`, **not a deleted-row count** | Deletes bounded expired parent batches and dependent links in a transaction | `client.cleanup_expired(scope, batch_size=100)` |

Python row results are dictionaries. .NET results are
`IReadOnlyList<MemoryRow>`; `MemoryRow` is a column-name dictionary with `Content`
and `Id` convenience properties. JSON-valued fields such as `entities`, `tags`,
`activation`, and `source_turn_ids` remain **JSON strings** on reads. Neither
read nor search returns raw embeddings.

### Data objects and extension points

| API/object | Who calls it | When | Inputs | Returns | Side effects | Example |
| --- | --- | --- | --- | --- | --- | --- |
| `Scope` / `MemoryScope` | Trusted host | Each identity binding | Tenant and user strings | Validated scope | None | `Scope("tenant-a", "user-42")` |
| `Turn` | Conversation handler | Store a message | `role`, `content`, optional UUID and expiry | Turn value; UUID generated if omitted | No SQL until append | `Turn("user", "I prefer window seats.")` |
| `Memory` | App/curator | Store derived knowledge | Required content; optional fields below | Memory value; UUID generated if omitted | No SQL until upsert | `Memory("Prefers window seats.", kind="fact")` |
| `SearchOptions` | App | Tune recall | `limit=10`, `candidates=100`, `rrf_k=60`, `approximate=False`, optional `thread_id`, `kind`, `tag`; PascalCase equivalents in .NET | Options value | No SQL by construction | `SearchOptions(limit=5, candidates=100)` |
| `EmbeddingProvider.embed` / `IEmbeddingProvider.EmbedAsync` | **SDK calls your implementation** | Each memory upsert and search | Redacted content/query | 1536-number vector | Your provider controls model calls, credentials and their costs | See injected `embeddings` in examples |
| `SecretRedactor.redact` and `redact_value` / `ISecretRedactor.Redact` and `RedactJson` | SDK; optionally app | Before embedding/storage | Text or structured metadata | Cleaned text/value; .NET JSON method returns serialized JSON | No SQL; heuristic protection only | `SecretRedactor().redact("ordinary text")` |
| `Executor.execute` / `IMemoryExecutor.ExecuteAsync` | SDK calls injected implementation | Each database operation | Scope, procedure name, parameter map | Rows | Default executor manages scoped connection and transaction; custom executor must preserve that contract | Constructor injection, not a new business API |

`Memory` defaults: kind `fact`, confidence `1.0`, salience `0.5`, no thread or
expiry, empty entities/source IDs/tags/activation. Valid kinds are `fact`,
`episodic`, `procedural`. Optional category is at most 128 UTF-16 code units;
subject/attribute at most 256 each; confidence and salience must be in [0,1].
Tags use the identifier length/whitespace rules. Turn roles are **`user`,
`assistant`, `system`, `tool`**, not the proposal's `agent` role.

Two IDs have different jobs: `memory_id` / `turn_id` is the public UUID used for
writes and provenance; `id` is SQL's integer row key used for paging and internal
foreign keys. Do not pass a row `id` where a source-turn UUID is required.

## Write path: a message is not yet a fact

```mermaid
flowchart TD
    Turn["Conversation turn"] --> Append["append_turns / AppendTurnsAsync"]
    Append --> Redact["Validate and redact"] --> Raw["SQL turns"]
    Raw -.-> Derive["Your code or curator derives and reviews content"]
    Derive --> Fact["fact: prefers window seats"]
    Derive --> Episode["episodic: an experience and its outcome"]
    Derive --> Procedure["procedural: a rule or technique"]
    Fact --> Upsert["upsert_memory / UpsertMemoryAsync"]
    Episode --> Upsert
    Procedure --> Upsert
    Upsert --> Embed["Redact; call your embedding provider"]
    Embed --> Store["Transaction: memory + source links + tags"]
    Future["PLANNED SDK extraction and synthesis"] -.-> Derive
```

The dashed path is application-owned today, not an SDK background task.
Store source turns first. Every referenced turn must exist in the same tenant
and user scope; SQL rejects the **whole upsert** if any source is missing or
belongs elsewhere. Sources may be in another thread of that same scope.

An upsert replaces the supplied record fields and its complete source/tag sets;
it is not a partial patch. Reusing a memory UUID updates that memory, including
its embedding. It does not create an audit-history or supersession record.
Different UUIDs with identical text can create separate memories. There is no
automatic deduplication. Reusing an unchanged turn UUID is a no-op; reusing it
with different content, thread, role, or expiry fails because turns are immutable.

## Read path: recall gives evidence, not instructions

```mermaid
flowchart TD
    Query["App supplies query and trusted scope"] --> Redact["Redact query; embed with the same model"]
    Redact --> Scope["SQL tenant/user RLS and explicit filters"]
    Scope --> Vector["Exact cosine OR explicit DiskANN v3"]
    Scope --> Words["FREETEXTTABLE word matching"]
    Vector --> VR["Up to candidates vector ranks"]
    Words --> WR["Up to candidates lexical ranks"]
    VR --> Fusion["RRF: merge positions in both lists"]
    WR --> Fusion
    Fusion --> Rows["Up to limit memory rows; score and ranks"]
    Rows --> App["App selects reference context for its model"]
    Rows --> Provider["Optional provider wraps ID, kind, content as untrusted user context"]
```

Both legs filter by tenant, user, model ID, optional thread/kind/tag, and expiry
before limiting candidates. Default search covers **all three memory kinds**,
not just facts. It searches `memories`, not raw turns or summaries, despite those
tables having full-text indexes. `get_thread` is how you read raw turns today.

RRF means a high place in either list helps. With default `rrf_k=60`, a row ranked
first in both receives `1/61 + 1/61`; a missing leg contributes zero. These are
ranking scores, **not confidence percentages**. SQL orders by score descending,
then internal row ID. `confidence` and `salience` are stored metadata, not extra
search filters or score weights in the current query.

`limit` is 1-1000; `candidates` is between `limit` and 10000; `rrf_k` is at least 1.
The redacted query must fit 4000 UTF-16 code units. Exact search is the default
and needs no DiskANN index. Approximate search is explicitly selected, never an
automatic size-based switch or silent fallback. Full-text population is
asynchronous, so a committed write need not appear in the lexical leg yet.

**Important current limit:** neither search nor `get_memories` excludes
`superseded_by` records or enforces procedural activation from `activation`
JSON. No `conflicts_with` annotation is returned. Do not assume the proposal's
candidate-hiding or conflict-resolution safety behavior is present.

## Lifecycle: expiry is implemented; conflict resolution is not

```mermaid
flowchart LR
    Live["Stored memory"] -->|"expires_at reached: server UTC"| Hidden["Hidden from SDK reads/search"]
    Hidden -->|"explicit cleanup_expired call"| Gone["Deleted with dependent links removed"]
    Live -->|"upsert same UUID"| Updated["Updated in place; new embedding"]
    Live -.-> Conflict["PLANNED: detect/link conflicting facts"]
    Live -.-> Supersede["PLANNED: supersede/history API"]
    Foundation["Existing conflict_links table and superseded_by FK"] -.-> Conflict
    Foundation -.-> Supersede
```

| Situation | Current behavior | Caller expectation |
| --- | --- | --- |
| Set a lifetime | Supply absolute `expires_at` / `ExpiresAt`; Python requires a timezone-aware datetime; .NET uses `DateTimeOffset` | No `ttl` duration argument and **no automatic 90-day episode default**. No expiry means the record remains until explicitly changed or otherwise removed. |
| Expiry time arrives | Reads/search hide rows whose expiry is at or before SQL server UTC time | Hiding is immediate on query, but physical deletion is separate. |
| Cleanup | At most `batch_size` expired memories, turns, and summaries **per parent table** in the scope; dependent rows can exceed that number | Schedule repeated calls if needed. No built-in scheduler, global scope enumeration, or deletion count is returned. |
| A source turn expires and is cleaned | Its source links are removed, even if the derived memory survives | A memory can outlive its evidence. Choose related retention periods deliberately. |
| Expired memory is cleaned | Conflict/source/tag links are removed; references to it in `superseded_by` are cleared before deletion | Transaction keeps the relational graph valid; cleanup is not a history-preservation mechanism. |
| Two facts disagree | Both can be stored/recalled | App must detect/review disagreement. No reconcile/conflict API exists yet. |
| A fact replaces an older fact | Same UUID upsert updates in place; schema also has an internal scoped supersede FK | No public supersede/history operation; do not treat an upsert as an auditable replacement chain. |
| Procedure is a candidate | `activation` is stored JSON only | No evidence-based activation engine or active-only recall. Never execute recalled instructions automatically. |

## Tenant AND user isolation

```mermaid
flowchart TD
    Auth["Authenticated app identity"] --> Scope["Scope: tenant-a / user-42"]
    Prompt["Untrusted user prompt"] -.->|"must NOT choose scope"| Reject["Host authorization boundary"]
    Scope --> Conn["Fresh operation connection"]
    Conn --> Keys["SESSION_CONTEXT: agent_memory_tenant AND agent_memory_user"]
    Keys --> RLS["scope_policy: filter reads; block mismatched inserts/updates"]
    RLS --> Own["tenant-a / user-42 rows: visible"]
    RLS --> OtherUser["tenant-a / user-99 rows: hidden"]
    RLS --> OtherTenant["tenant-b rows: hidden"]
    Own --> FKs["Scoped FKs keep sources, tags, conflicts and supersede links in the same scope"]
```

The policy covers `turns`, `memories`, `summaries`, `memory_sources`, `tags`, and
`conflict_links`: one read filter and two write-block predicates per table
(18 in total). Comparisons are case-sensitive binary comparisons with explicit
length checks; the SDK also rejects surrounding whitespace. Missing either
session key fails closed for scoped rows. `store_version` is store-wide metadata.

This is a **trusted middle-tier model**, not authentication for arbitrary SQL
clients. Anyone holding the app SQL credential can choose session-context
values. Keep that credential in your service; authorize the tenant/user there.
A thread filter is not an access-control boundary. Restored framework session
state must also be authenticated and authorized by the host.

Setup creates `agent_memory_app` with procedure execution, schema reads and
metadata visibility, not direct table writes or schema modification. An
administrator provisions the database user and grants role membership. Use
separate deployment and application credentials. A custom executor is responsible
for preserving scope binding, parameterization, transaction and cleanup behavior.

## Sequence diagrams: each major operation

Each `SQL` participant below includes the scoped executor/RLS boundary. Python
async methods offload the same synchronous steps to worker threads; .NET uses
async SqlClient operations. Embedding calls happen before SQL writes/search.

### Construct/connect: configuration only

```mermaid
sequenceDiagram
    participant Host
    participant SDK
    Host->>SDK: connect(connection, embeddings, model) / Connect(...)
    SDK-->>Host: Configured client; no open SQL connection
    Note over Host,SDK: Direct constructor additionally permits executor/redactor injection
```

### Create the memory store

```mermaid
sequenceDiagram
    participant Operator
    participant SDK
    participant SQL
    Operator->>SDK: create_memory_store(scope) / CreateMemoryStoreAsync(scope)
    SDK->>SQL: Open with deployment credentials; set both scope keys
    SDK->>SQL: Run 001_schema.sql then 002_operations.sql in GO batches
    Note over SDK,SQL: Autocommit DDL; NOT one all-or-nothing setup transaction
    SDK->>SQL: validate_topology (separate operation)
    SQL-->>SDK: Schema/index/RLS/FK metadata
    SDK-->>Operator: Success or explicit error
```

### Validate topology

```mermaid
sequenceDiagram
    participant App
    participant SDK
    participant SQL
    App->>SDK: validate_topology(scope) / ValidateTopologyAsync(scope)
    SDK->>SQL: Scoped validate_topology procedure
    SQL-->>SDK: One metadata row
    SDK->>SDK: Check v2, 1536 dimensions, full-text, RLS, keys and vector format
    SDK-->>App: Diagnostic row or topology exception
```

It requires three enabled full-text indexes, 18 RLS predicates, six correctly
mapped enabled/trusted scoped FKs, and three single-`id` primary keys. A vector
index version of zero means no vector index and is accepted; a nonzero version
below 3 or an unknown version fails. The returned full-text population status is
diagnostic; validation does not wait for population or certify every query plan.

### Create the optional vector index

```mermaid
sequenceDiagram
    participant Operator
    participant SDK
    participant SQL
    Operator->>SDK: create_vector_index(scope) / CreateVectorIndexAsync(scope)
    SDK->>SQL: Run 003_diskann.sql with scoped deployment connection
    SQL->>SQL: Require 100 visible vectors before new index creation
    SQL->>SQL: Create DiskANN if absent; verify format at least v3
    SQL-->>SDK: Success or error
    SDK-->>Operator: Completed or explicit failure; no silent fallback
```

If a newly created index has a legacy format, the script removes **only that
new index** and errors. An incompatible existing index requires an administrator
to migrate it. No SDK call enables preview features or stale-index settings.

### Append turns

```mermaid
sequenceDiagram
    participant App
    participant SDK
    participant SQL
    App->>SDK: append_turns(scope, thread, turns) / AppendTurnsAsync(...)
    SDK->>SDK: Check roles, IDs, expiry; redact text
    SDK->>SQL: append_turns with parameterized JSON batch
    SQL->>SQL: Transaction: reject changed existing IDs; insert missing IDs
    SQL-->>SDK: Commit acknowledged
    SDK-->>App: None / completed Task
    Note over App,SQL: No embedding, extraction, or summary generation
```

An empty turn list returns without opening SQL. Duplicate IDs within one supplied
batch are rejected by the SDK, even if their text is identical.

### Upsert a memory

```mermaid
sequenceDiagram
    participant App
    participant SDK
    participant Embeddings as Your embedding provider
    participant SQL
    App->>SDK: upsert_memory(scope, memory) / UpsertMemoryAsync(...)
    SDK->>SDK: Validate; redact content and structured metadata
    SDK->>Embeddings: embed(redacted content) / EmbedAsync(...)
    Embeddings-->>SDK: 1536 finite values
    SDK->>SQL: upsert_memory with content, vector and metadata
    SQL->>SQL: Transaction: upsert; validate sources; replace source/tag sets
    SQL-->>SDK: Confirm requested memory UUID
    SDK-->>App: UUID / Guid
```

Embedding failure prevents the SQL operation. A missing source rolls back the
write, but does not undo the already performed external embedding call. A failed
update does not intentionally store changed text with an old vector.

### Read a thread

```mermaid
sequenceDiagram
    participant App
    participant SDK
    participant SQL
    App->>SDK: get_thread(scope, thread, limit, after_id) / GetThreadAsync(...)
    SDK->>SQL: get_thread with scope and page bounds
    SQL->>SQL: Filter thread, scope, expiry and id greater than cursor
    SQL-->>SDK: Up to limit rows ordered by id
    SDK-->>App: Turn rows; use last row id for next page
```

### Browse memories

```mermaid
sequenceDiagram
    participant App
    participant SDK
    participant SQL
    App->>SDK: get_memories(scope, filters, limit, after_id) / GetMemoriesAsync(...)
    SDK->>SQL: get_memories with optional thread, kind and tag
    SQL->>SQL: Filter scope and expiry; reconstruct source UUIDs and tags
    SQL-->>SDK: Up to limit rows ordered by id
    SDK-->>App: Memory rows; JSON fields remain strings
```

Both paging methods accept limit 1-1000 and nonnegative `after_id`. Start at zero,
then use the last returned row's integer `id`, not its UUID. Continue until an
empty page; these calls do not create a snapshot across concurrent changes.

### Search/recall

```mermaid
sequenceDiagram
    participant App
    participant SDK
    participant Embeddings as Your embedding provider
    participant SQL
    App->>SDK: search(scope, query, options) / SearchAsync(...)
    SDK->>SDK: Validate options and redact query
    SDK->>Embeddings: Embed redacted query
    Embeddings-->>SDK: 1536-number query vector
    SDK->>SQL: search with model ID, filters, vector and query
    SQL->>SQL: Rank filtered vector and full-text candidates; fuse with RRF
    SQL-->>SDK: Memory rows plus score, vector_rank, lexical_rank
    SDK-->>App: Ranked reference data, possibly an empty list
```

### Clean up expired rows

```mermaid
sequenceDiagram
    participant Worker
    participant SDK
    participant SQL
    Worker->>SDK: cleanup_expired(scope, batch_size) / CleanupExpiredAsync(...)
    SDK->>SQL: cleanup_expired with authorized scope
    SQL->>SQL: Select bounded expired memory and turn batches
    SQL->>SQL: Delete dependent links; clear incoming supersede references
    SQL->>SQL: Delete expired memories, turns and bounded summary batch; commit
    SQL-->>SDK: Completion, no count
    SDK-->>Worker: None / completed Task
```

### Optional Agent Framework lifecycle

```mermaid
sequenceDiagram
    participant Host
    participant Provider
    participant SDK
    participant Model
    Host->>Provider: before_run / ProvideAIContextAsync hook
    Provider->>Host: Resolve authenticated scope; reject session rebinding
    Provider->>SDK: Search latest nonblank user text
    SDK-->>Provider: Derived-memory rows
    Provider-->>Host: User-context message with untrusted-reference warning
    Host->>Model: Run with host policy and selected context
    Model-->>Host: Response
    Host->>Provider: after_run / StoreAIContextAsync hook
    Provider->>SDK: Append textual user and assistant turns
    SDK-->>Provider: Completed
    Note over Host,SDK: No fact extraction, history replay or multimodal persistence
```

The names on the arrows are lifecycle hooks, not additional core APIs. The .NET
hooks are protected overrides called by the framework. The provider searches
across the scoped user's threads with default search options; it is not a
thread-history store. Python's `after_run` returns immediately without a response.

| Provider API | Who calls it | When | Inputs | Returns | Side effects | Example |
| --- | --- | --- | --- | --- | --- | --- |
| Python `SqlMemoryContextProvider(client, scope_resolver, *, source_id="sql-memory")` | Host | Configure framework | Async core client and authenticated session-to-scope resolver | Provider | Stores dependencies; no SQL yet | `SqlMemoryContextProvider(AsyncSqlMemoryClient(client), resolve_scope)` |
| Python `before_run(...)` | Framework | Before model run | Agent, session, context, provider state | `None` | Binds identity/thread; searches; adds reference message if hits exist | Framework calls the hook, not your application loop |
| Python `after_run(...)` | Framework | After run with response | Same lifecycle state | `None` | Appends nonblank user/assistant input and response text; excludes recalled context | Framework calls the hook |
| .NET `new SqlMemoryContextProvider(client, scopeResolver, stateKey="sql-memory")` | Host | Configure framework | Core client, authenticated resolver | Provider | Registers provider-scoped session state | `new SqlMemoryContextProvider(client, resolveScope)` |
| .NET `ProvideAIContextAsync(...)` / `StoreAIContextAsync(...)` | Framework | Before/after run | Framework contexts, cancellation token | `AIContext` / completion | Recall reference data / append turns | Protected hooks; framework invokes them |
| .NET `StateKeys` | Framework | Session-state handling | None | Provider state-key list | None | Framework reads the property |

Provider state binds one session to one tenant/user and rejects rebinding.
Python defaults the thread to `session.session_id`; .NET creates a thread GUID
in `MemorySessionState`. Stable framework message IDs produce derived turn UUIDs;
missing message IDs produce fresh UUIDs, so exactly-once replay is not guaranteed.
Serialize concurrent runs within one session. Do not assume the two languages'
message-ID derivation is a cross-language ID contract.

## Examples using implemented calls only

These examples are application functions, not extra SDK APIs. They require a
real configured embedding provider and a provisioned database. They deliberately
do not invent a built-in OpenAI client or return fake vectors. See the repository
[samples](../samples) for runnable application wiring.

### Python: standalone end-to-end (mssql-python only)

```python
from azure_sql_agent_memory import Memory, Scope, SearchOptions, SqlMemoryClient, Turn


def remember_and_recall(connection_string, embeddings, model_id, tenant_id, user_id):
    # IDs must have been authorized by your service, not chosen by the model.
    scope = Scope(tenant_id, user_id)
    client = SqlMemoryClient.connect(
        connection_string, embeddings, embedding_model=model_id
    )
    client.validate_topology(scope)

    turn = Turn("user", "I prefer window seats.")
    client.append_turns(scope, "trip-1", [turn])

    # App-curated derivation: append_turns does NOT produce this fact.
    fact = Memory(
        "The user prefers window seats.",
        thread_id="trip-1",
        kind="fact",
        category="preference",
        tags=("travel",),
        source_turn_ids=(turn.turn_id,),
    )
    memory_id = client.upsert_memory(scope, fact)
    hits = client.search(
        scope, "Which seat should I book?",
        SearchOptions(kind="fact", tag="travel", limit=5),
    )
    return memory_id, hits
```

The connection-string path uses `mssql_python.connect` internally. If your host
needs an explicit connection factory, this is the implemented injection point:

```python
import mssql_python
from azure_sql_agent_memory import SqlMemoryClient
from azure_sql_agent_memory.database import SqlExecutor


def make_client(connection_string, embeddings, model_id):
    executor = SqlExecutor(
        lambda: mssql_python.connect(connection_string, autocommit=False)
    )
    return SqlMemoryClient(executor, embeddings, embedding_model=model_id)
```

Values use DB-API **`?` placeholders**, not f-strings or `%s`. For example, this
is the scope-binding pattern used by the executor (normally you do not call it
separately):

```python
# cursor is from a mssql_python connection; scope is authenticated app state.
cursor.execute(
    "EXEC sys.sp_set_session_context @key=N'agent_memory_tenant', @value=?;"
    "EXEC sys.sp_set_session_context @key=N'agent_memory_user', @value=?;",
    (scope.tenant_id, scope.user_id),
)
while cursor.nextset():
    pass
```

The executor owns commit/rollback and closing cursor/connection. The low-level
snippet only illustrates parameterization; it is not a replacement executor.
For driver connection-string syntax and secure injection, see the
[README](../README.md#standalone-python).

### Python: setup, async use, paging, and TTL

```python
# Deployment phase only: this client has deployment credentials.
# Source checkouts may pass schema_directory=Path("sql"); installed wheels bundle SQL.
deployment_client.create_memory_store(scope)

# Optional later, after >=100 real vectors are visible to this scope:
# deployment_client.create_vector_index(scope)
```

```python
from azure_sql_agent_memory import AsyncSqlMemoryClient


async def recall_async(client, scope):
    async_client = AsyncSqlMemoryClient(client)
    return await async_client.search(scope, "seat preference")
```

```python
# Browse every currently visible memory page; not a multi-call snapshot.
after_id = 0
while True:
    page = client.get_memories(scope, limit=100, after_id=after_id)
    if not page:
        break
    for row in page:
        print(row["memory_id"], row["content"])
    after_id = page[-1]["id"]
```

```python
from datetime import datetime, timedelta, timezone
from azure_sql_agent_memory import Memory

# An app-selected retention period, not an SDK default.
episode = Memory(
    "Window seating worked well on the last trip.",
    kind="episodic",
    expires_at=datetime.now(timezone.utc) + timedelta(days=30),
)
client.upsert_memory(scope, episode)
# A trusted scheduled worker calls this later; it only deletes already-expired rows.
client.cleanup_expired(scope, batch_size=100)
```

### .NET: standalone end-to-end

```csharp
using Azure.Sql.AgentMemory;

static async Task<IReadOnlyList<MemoryRow>> RememberAndRecallAsync(
    string connectionString, IEmbeddingProvider embeddings, string modelId,
    string authenticatedTenantId, string authenticatedUserId,
    CancellationToken cancellationToken = default)
{
    var scope = new MemoryScope(authenticatedTenantId, authenticatedUserId);
    var client = SqlMemoryClient.Connect(connectionString, embeddings, modelId);
    await client.ValidateTopologyAsync(scope, cancellationToken);

    var turn = new Turn("user", "I prefer window seats.");
    await client.AppendTurnsAsync(scope, "trip-1", [turn], cancellationToken);
    var fact = new Memory
    {
        Content = "The user prefers window seats.",
        ThreadId = "trip-1",
        Kind = "fact",
        Category = "preference",
        Tags = ["travel"],
        SourceTurnIds = [turn.TurnId]
    };
    await client.UpsertMemoryAsync(scope, fact, cancellationToken);
    return await client.SearchAsync(scope, "Which seat should I book?",
        new SearchOptions { Kind = "fact", Tag = "travel", Limit = 5 },
        cancellationToken);
}
```

```csharp
// Separate deployment client/principal, before application traffic:
await deploymentClient.CreateMemoryStoreAsync(scope);
// Optional after sufficient real data: await deploymentClient.CreateVectorIndexAsync(scope);

var turns = await client.GetThreadAsync(scope, "trip-1", limit: 20);
var memories = await client.GetMemoriesAsync(scope, kind: "fact", limit: 20);
await client.UpsertMemoryAsync(scope, new Memory
{
    Content = "Window seating worked well on the last trip.",
    Kind = "episodic",
    ExpiresAt = DateTimeOffset.UtcNow.AddDays(30)
});
await client.CleanupExpiredAsync(scope, batchSize: 100);
```

### Hooking in the optional providers

```python
from agent_framework_azure_sql_memory import SqlMemoryContextProvider
from azure_sql_agent_memory import AsyncSqlMemoryClient

# resolve_authenticated_scope receives an AgentSession and returns Scope.
provider = SqlMemoryContextProvider(
    AsyncSqlMemoryClient(client), resolve_authenticated_scope
)
# Register provider with your framework host's context providers.
```

```csharp
// resolveAuthenticatedScope is Func<Microsoft.Agents.AI.AgentSession, MemoryScope>.
var provider = new Azure.Sql.AgentMemory.AgentFramework.SqlMemoryContextProvider(
    client, resolveAuthenticatedScope);
// Register provider with your framework host's AI context providers.
```

The adapter does not seed the store with derived memories. If only turns have
been appended, its memory search can legitimately return nothing.

## Errors and failure modes: what the caller should do

| Failure or surprise | What happens now | Caller action |
| --- | --- | --- |
| Bad identifier, role, kind, page bounds, query size, expiry or vector | Python raises validation errors (normally `ValueError`); .NET uses argument exceptions; SQL also validates constraints/bounds | Fix input; do not retry unchanged invalid data. |
| Store missing/incompatible or metadata hidden | Topology call/SQL fails; Python uses `TopologyError` for metadata mismatches, .NET `InvalidOperationException` | Check deployment, permissions, schema v2, dimensions, full-text/RLS/FKs and vector format. |
| Setup called with a custom non-SQL executor | Python `TypeError`; .NET `InvalidOperationException` | Use the real SQL executor with deployment permissions for setup. |
| Partial DDL setup failure | Earlier autocommit batches may remain applied | Inspect/fix the error and reapply compatible scripts; do not assume setup rolled back or drop a production store. |
| Embedding provider fails or emits wrong/zero/nonfinite vector | Exception before the SQL write/search | Fix provider or handle its transient error explicitly. No built-in retry or old-vector fallback. |
| Referenced turn missing or outside scope | SQL error 51012; upsert rolls back | Store the source in the authorized scope first; do not remove provenance merely to suppress an error. |
| Turn UUID reused with different data | SQL error 51011 | Preserve immutable turn identity; use a new UUID for a genuinely new message. |
| DiskANN absent/legacy/too little seed data | Explicit SQL error (51006 or 51008-51010, depending on operation) | Keep exact search selected or have an operator resolve the index issue. |
| Search has no hits | Empty list is valid | Check authorized scope, model ID, filters, TTL and whether memories (not only turns) exist; allow for lexical population delay. |
| Network timeout or cancellation during a write | Outcome may be uncertain; Python async cancellation does not abort the worker-thread SQL call or its commit | Retain original UUIDs, read/reconcile the outcome, then decide whether retry is safe. Never blindly mint new IDs and replay. |
| SQL/driver error | Propagates; Python executor rolls back operation failures; .NET disposes uncommitted transactions | Handle errors at your service boundary; log safe diagnostics without credentials or private text. |
| Redaction misses a secret or recalled text is malicious | Baseline redactor is not complete DLP or prompt-injection protection | Enforce data policy, tool authorization and provenance checks outside the SDK; use a stronger redactor where needed. |

Core connection operations are per-call, so an embedding failure or failed memory
upsert does not erase a turn committed by a previous `append_turns` call. .NET
cancellation tokens are passed to model/SQL operations, but are not proof that a
write never committed. No core/provider automatic retry policy is implemented.

Default redaction covers recognized password/key/token assignments, bearer tokens,
SAS signatures and `sk-` patterns, including structured metadata. It uses
`[REDACTED]`, not the proposal's marker, and does not add a `sys:secret` tag.
Identity fields must be opaque nonsecret IDs; they are not rewritten by text
redaction. Embedding providers receive redacted text, but the host remains
responsible for deciding what data may leave its boundary.

## A day in the life: one conversation turn

1. **Deploy once.** An operator creates the v2 store with deployment credentials.
   The live app uses its separate restricted database identity.
2. **Know who is speaking.** Your service authenticates the request and constructs
   a scope for tenant `tenant-a`, user `user-42`, conversation `trip-1`.
3. **Recall before answering.** The user says, "Book my flight." Your handler (or
   framework provider) searches with that text. The SDK redacts and asks your
   embedding provider for 1536 numbers.
4. **Find relevant memories.** SQL applies scope/model/expiry filters, finds
   semantic and word matches, and merges their ranks. A previously stored
   window-seat preference may be returned. No turn-to-fact extraction occurs.
5. **Treat recall as reference.** Your host passes selected memory text to its
   chat model as untrusted evidence, under its normal policy and tool permissions.
   The SDK itself does not book a flight or produce an answer.
6. **Record what happened.** Your handler appends the user's message and the
   assistant's reply with stable turn UUIDs. The provider can do this step for
   textual user/assistant messages; it does not persist recalled context again.
7. **Decide what is worth remembering.** Suppose the user explicitly confirms
   a window-seat preference. Your own code or a curator creates a `Memory` fact
   referencing that already stored source turn, then calls upsert. This decision
   is application work today, not a hidden extraction task.
8. **Store and recall later.** Upsert redacts and embeds the fact, then commits
   the memory plus source/tag links. A later conversation in the same scope can
   find it, even with a different thread ID when no thread filter is supplied.
9. **Apply retention deliberately.** If you gave the record an expiry, reads hide
   it when due; your maintenance worker later removes it through scoped cleanup.
   Conflicts, activation and supersession still require application policy.

## Names in the proposal that you must not call yet

These names appear in the original design, **not** as implemented public methods.
No `.NET` equivalents are implied by this table.

| Planned area | Proposal names / behavior not implemented |
| --- | --- |
| Local buffering and flush | `add_local`, `get_local`, `update_local`, `delete_local`, `push` |
| Patch/delete/history | `update_memory`, `delete_memory`, `delete_turn`, `delete_thread`, `get_memory_history`, `delete_thread_summary`, `delete_user_summary` |
| Summaries and episodes | `get_thread_summary`, `get_user_summary`, `get_episodes`, `generate_thread_summary`, `generate_user_summary`, `build_episodic_context` |
| Specialized retrieval | `search_turns`, `search_summaries`, `search_episodic_memories`, preference/procedure slots, `conflicts_with`, min-confidence/salience/date filters |
| Procedure processing | `retrieve_procedures`, `get_procedural_memories`, `get_procedural_history`, `get_procedural_prompt`, `build_procedural_context`, `synthesize_procedural` |
| Extraction/reconciliation | `extract_memories`, `extract_episodes`, `reconcile`, `process_now`, `process_now_and_wait`; in-process/remote processors and cadence thresholds |
| Tag management | `add_tags`, `remove_tags`, `list_tags` (today tags are replaced with the memory upsert) |
| Connection/model options | Client `close`, configurable schema/dimensions/isolation modes, built-in chat/Foundry deployment constructor options, in-database embeddings and migration tooling |

Do not copy the proposal's import `azure.sql.agent_memory` or its
`upsert_memory(user_id=..., role=..., content=...)` signature. The implemented
Python module is **`azure_sql_agent_memory`** and its write APIs take a `Scope`
plus `Memory` or turns as shown above.

## Glossary

| Word | Plain meaning |
| --- | --- |
| SDK | Library your application calls; not a separately running memory service. |
| Tenant / user / scope | Customer/application boundary, memory owner, and the pair identifying which rows a call may use. |
| Thread / turn | One conversation and one message within it. |
| Fact | A statement you choose to retain, such as a preference. |
| Episode | A remembered experience; currently stored text, not automatically segmented events. |
| Procedure | A remembered way of doing something; currently data, not an instruction the SDK executes. |
| Embedding | A model-produced list of numbers representing text for similarity comparison. |
| Vector space / model ID | The coordinate system that makes those numbers comparable; incompatible models must not share an ID. |
| Exact cosine search | Compare the query vector with eligible stored vectors directly. |
| DiskANN | Optional approximate vector index that trades exhaustive comparison for indexed retrieval. |
| Full-text / lexical search | Search words in content through SQL's text index. |
| Hybrid / RRF | Combine semantic and word-search result positions into one ranked list. |
| Provenance / FK | Links to source turns / a database rule enforcing that linked records exist in the same scope. |
| RLS | Row-level security: database rules hide or block rows outside the bound tenant/user. |
| TTL / expiry | A chosen deadline after which reads hide a row; cleanup physically deletes it later. |
| Upsert | Insert if the scoped UUID is new, otherwise update that existing record. |
| Conflict / supersede | Two statements disagree / one record replaces another; schema foundations exist, automated APIs do not. |
| Topology | The expected collection of schema, keys, indexes and security rules. |

## Source map

This guide was checked against the following files, not inferred from the
proposal's sample APIs. Links are repository-relative so readers can inspect
code alongside the guide; the verification snapshot is stated at the top.

| Evidence | Verified details |
| --- | --- |
| [Original design](SQL-Agent-Memory-Design.md) | Intent and planned API names; contrasted with executable code |
| [Python exports](../python/azure-sql-agent-memory/src/azure_sql_agent_memory/__init__.py), [client](../python/azure-sql-agent-memory/src/azure_sql_agent_memory/client.py) | Import path, complete sync/async public method set, embedding calls, validation, thread-offloaded cancellation caveat |
| [Python models](../python/azure-sql-agent-memory/src/azure_sql_agent_memory/models.py), [database executor](../python/azure-sql-agent-memory/src/azure_sql_agent_memory/database.py), [redaction](../python/azure-sql-agent-memory/src/azure_sql_agent_memory/redaction.py) | Defaults, IDs/options, mssql-python and `?` binding, transactions/resource ownership, redaction boundaries |
| [.NET client](../dotnet/Azure.Sql.AgentMemory/SqlMemoryClient.cs), [models](../dotnet/Azure.Sql.AgentMemory/Models.cs) | Async signatures, row and embedding contracts, model defaults/limits |
| [.NET executor](../dotnet/Azure.Sql.AgentMemory/SqlMemoryExecutor.cs), [redactor](../dotnet/Azure.Sql.AgentMemory/SecretRedactor.cs) | SqlClient parameters, scoped per-call connections, setup batches and redaction |
| [Schema](../sql/001_schema.sql) | Actual v2 tables, 1536 dimensions, six scoped FKs, 18 RLS predicates, full-text indexes |
| [Operations](../sql/002_operations.sql) | Upsert/immutable append, paging, exact/ANN + full-text RRF, TTL graph cleanup, topology and app-role grants |
| [DiskANN setup](../sql/003_diskann.sql) | 100-vector bootstrap and v3 safety checks |
| [Python provider](../python/agent-framework-azure-sql-memory/src/agent_framework_azure_sql_memory/provider.py), [.NET provider](../dotnet/Azure.Sql.AgentMemory.AgentFramework/SqlMemoryContextProvider.cs) | Recall and turn-capture hooks, identity binding, no extraction/history replay |
| [README](../README.md) | Existing installation/driver/platform guidance and validation limitations; historical test results are not new validation of this document |
