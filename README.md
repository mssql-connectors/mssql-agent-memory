# SQL Agent Memory SDK - experimental Phase 0

An experimental prototype, not an official Microsoft release.
Both core SDKs work without Agent Framework.
This is a client/SQL-contract prototype with offline and live Azure SQL
integration validation, **not a production-ready memory service**.

## Schema v2 revision status

The scoped-FK revision is draft-only. **60 Python tests pass with live SQL;
current .NET validation is blocked** because the isolated runner rejects the
`dotnet` executable. Earlier .NET results below refer to schema v1, not v2.
See [current evidence and merge gates](validation/FK_ENFORCEMENT.md).

Schema v2 requires a fresh store; setup explicitly rejects v1 rather than
silently migrating data. Sources and tags are relational tables, all six
relationships have trusted same-tenant/user composite FKs, and topology checks
validate their mappings. Public UUID and JSON-array SDK contracts remain.
Source turns must be stored before a memory references them.

## What is implemented

| Area | This increment |
| --- | --- |
| SQL | Versioned `agent_memory` schema, turns, fact/episodic/procedural memory records, summary/conflict tables, `VECTOR(1536)`, full-text indexes, scoped RLS filter/block policies |
| Core | Lazy connect, store setup, topology validation, memory upsert, batched turn append, paginated thread/memory reads, tag/kind/thread filtering, hybrid retrieval |
| Retrieval | Exact cosine + `FREETEXTTABLE` candidates; reciprocal rank fusion in SQL; optional explicitly selected DiskANN v3 path |
| Python | `azure-sql-agent-memory`; `mssql-python`; synchronous client and complete thread-offloaded asynchronous mirror |
| .NET | `Azure.Sql.AgentMemory`; `Microsoft.Data.SqlClient`; cancellable async API; .NET 10 |
| Adapters | `agent-framework-azure-sql-memory` / `Azure.Sql.AgentMemory.AgentFramework`, compiled/imported against real pinned framework packages |
| Phase 1 foundation | Secret redaction before embedding/storage, provenance/metadata/tags/activation storage, TTL read filtering and bounded per-scope cleanup |
| Validation | v2: 60 Python tests passed, zero skips; .NET blocked. Historical v1: 39 Python / 29 .NET passed, including interoperability. |

The schema can store procedural and episodic records, but **does not derive
them**. There are no fake LLM extraction results or no-op processing methods.

## Architecture

Application / optional Agent Framework provider -> core SDK -> redactor ->
external embedding provider -> parameterized SQL procedures.

Each operation opens its own connection, sets **both tenant and user**
`SESSION_CONTEXT` keys, and executes under that scope. Writes use a transaction;
memory upsert uses key-range locking rather than an unsafe check-then-insert.
Connections are never shared between concurrent Python worker threads.

The shared `sql/` files are the canonical storage contract. Python wheels embed
them as resources; .NET assemblies embed the same files. Values are parameters,
not SQL string interpolation. Both clients read/write the same tables and IDs.

Search applies scope, TTL, model, kind, thread and tag filters before limiting
each candidate set. It assigns deterministic one-based ranks and returns:

```text
score = (vector match ? 1 / (rrf_k + vector_rank) : 0)
      + (lexical match ? 1 / (rrf_k + lexical_rank) : 0)
```

Missing candidates contribute zero. Equal scores break by internal row ID.
Full-text rank magnitude and cosine distance are not mixed directly. The final
join remains in SQL, under the same RLS policy; business-table helpers and a
caller-controlled multi-operation unit of work are deferred.

### Deployment and DiskANN constraints

Requires native vector support: Azure SQL or SQL Server 2025 with full-text
installed. Older SQL Server releases are unsupported. The initial embedding
dimension is deliberately fixed at **1536**; use a matching deployment.
`embedding_model` must identify the actual model/version, not just a reusable
deployment alias. Search excludes other embedding spaces.

Run `001_schema.sql` and `002_operations.sql` through `create_memory_store` /
`CreateMemoryStoreAsync` with a **deployment principal**, or use a client that
understands `GO`. Fresh deployment and reapplication preserving stored data have
been verified on the test engine. Setup is not one transaction: full-text DDL
cannot run in a user transaction. Failures propagate; fix the failure and rerun.

`003_diskann.sql` is a separate opt-in step, **not silently skipped**:

1. Insert at least 100 real, non-null vectors visible to the deployment scope.
2. Call `create_vector_index` / `CreateVectorIndexAsync`.
3. Select `SearchOptions(approximate=True)` / `Approximate = true` when searching.

SQL Server preview availability and vector index format vary by build. The
script requires format v3 because earlier formats can block DML or return stale
results. If a newly created index is legacy, the script removes only that new
index and raises an error; it never drops an existing index to migrate it.
Topology validation also rejects existing legacy/unknown indexes. Preview
features and stale-index settings are never enabled automatically. The v3 path
uses `TOP (...) WITH APPROXIMATE`, not deprecated `TOP_N`.

An empty store remains writable and searchable using exact cosine search.
DiskANN creation, post-index writes, scoped retrieval and RLS blocking have been
verified on the test engine. Query plans, large-scale recall and other engine
versions remain unverified.
Full-text indexing is asynchronous, even after a successful write; lexical
results may lag. The initial language is English (1033). This prototype does
not promise instant read-after-write lexical recall.

## Install and run offline tests

Python 3.11+ and .NET SDK 10 are required. On Linux, .NET needs ICU and the
`mssql-python` wheel needs its platform-native dependencies, including
`libltdl.so.7` (`libltdl7` on Debian/Ubuntu). Importing the module alone does not
prove its native driver can load; a real connection checks this. The implementation
was exercised with Python 3.13.5 and .NET SDK 10.0.405.

From this directory:

```bash
python -m venv .venv
. .venv/bin/activate
python -m pip install './python/azure-sql-agent-memory[test]' \
  ./python/agent-framework-azure-sql-memory
python -m pytest -c python/pytest.ini python/tests
dotnet test dotnet/Azure.Sql.AgentMemory.sln --verbosity minimal
```

Without SQL environment variables, tests make no network/model/SQL calls after
package restoration: 26 Python SQL tests and nine .NET SQL/interop tests skip.
To run them live, use a **disposable database**, never a production connection
string. Setup creates the SDK schema; tests insert and delete only their own
generated scopes, and leave the schema/indexes available for inspection.

```bash
# Inject SQL_MEMORY_TEST_CONNECTION_STRING securely into the process environment.
python -m pytest -c python/pytest.ini python/tests -m integration -v
# Inject SQL_MEMORY_TEST_DOTNET_CONNECTION_STRING using SqlClient-compatible syntax.
dotnet test dotnet/Azure.Sql.AgentMemory.sln --filter Category=Integration
```

Integration needs SQL Server 2025 with full-text (a container image explicitly
including that component, not an arbitrary base SQL image) or disposable Azure
SQL. Validation used a dedicated Azure SQL container reporting engine edition 5,
version `12.0.2000.8`, compatibility level 170 and DiskANN format 3. Both SDKs
created indexes after loading 120 distinct deterministic embeddings and verified
post-index updates and approximate retrieval. Real model credentials were not
needed and no external embedding service was called.

The live tests also check setup reapplication, upsert/read round trips, paging,
scope isolation, immutable turn retries, RRF arithmetic, TTL deletion, and RLS
rejecting mismatched writes and trailing-space identity aliases. Concurrent
upsert races, large-scale recall/load and other SQL engine versions are not yet
certified.

### Python/.NET interoperability

Point both SQL test connection variables at the **same disposable database**.
Use `UID` / braced `PWD` for Python; use SqlClient syntax for .NET. Configure
`SQL_MEMORY_TEST_CROSS_SCOPE` to a unique, nonsecret test tenant ID:

```bash
python python/tests/cross_language.py prepare
dotnet test dotnet/Azure.Sql.AgentMemory.sln -c Release
python python/tests/cross_language.py verify
```

The .NET interop test is enabled only when the scope variable is set. Python
prepares a memory and source turn; .NET reads and searches it, updates it, and
appends a turn; Python verifies the resulting rows and ANN/full-text RRF result,
then removes only this scope's rows. Both languages use identical SHA256-based
fake embeddings for this test. The observed vector and lexical ranks were both
1, producing `2/61` with the default RRF constant.

Full-text must have populated the prepared row before the interop test runs.
The test fails explicitly if lexical data is not ready; it never silently
accepts vector-only retrieval as proof of hybrid search.

## Standalone Python

The Python SQL Server driver is **Microsoft's official `mssql-python`**, pinned
to **`mssql-python==1.19.0`** in
`python/azure-sql-agent-memory/pyproject.toml`. The core imports `mssql_python`
and calls `mssql_python.connect`; it does not use `pymssql` or `pyodbc`.
All SQL values use DB-API **`?` placeholders**, including session-scope setup.

Supply `SQL_MEMORY_CONNECTION_STRING` with the driver's accepted keywords:

```text
Server=tcp:<server>.database.windows.net,1433;Database=<database>;UID=<user>;PWD={<password>};Encrypt=yes;TrustServerCertificate=no;
```

`PWD={...}` braces delimit the password, including any embedded semicolons;
escape a literal closing brace as `}}`. Do not substitute the .NET-style
`User Id` or `Password` keywords: the `mssql-python` parser rejects them.
The SDK passes the connection string unchanged to the driver; it never logs or
rewrites credentials. Inject the actual string through a secret store or the
process environment, not source code or a checked-in `.env` file.

```python
from azure_sql_agent_memory import Memory, Scope, SearchOptions, SqlMemoryClient

# Your embedding provider implements embed(redacted_text) -> 1536 floats.
client = SqlMemoryClient.connect(
    connection_string, embeddings, embedding_model="text-embedding-3-small:version-1"
)
scope = Scope(authenticated_tenant_id, authenticated_user_id)
client.validate_topology(scope)
memory_id = client.upsert_memory(
    scope, Memory("The user prefers vegetarian food.", tags=("diet",))
)
hits = client.search(scope, "What should I cook?", SearchOptions(tag="diet"))
page = client.get_memories(scope, limit=100)
next_page = client.get_memories(scope, after_id=page[-1]["id"]) if page else []
```

`get_thread` pages turns in insertion order using the same `after_id` pattern.
`thread_id=None` means all threads for the scoped user. Use `thread_id` to narrow
retrieval. Returns are named-column dictionaries; JSON metadata columns remain
JSON strings. `.NET` returns `MemoryRow` dictionaries with `Content`/`Id` helpers.
Read results never include raw embeddings.

`AsyncSqlMemoryClient(client)` mirrors every core method using `asyncio.to_thread`.
This is **not** a native asynchronous driver. Cancellation stops the awaiting
task, not an in-flight SQL call or its possible commit. The injected embedding
provider must be thread-safe. Writes are not automatically retried. Keep stable
memory/turn UUIDs and reconcile an ambiguous outcome before replaying it. A turn
ID is immutable: an identical retry is a no-op, but different content, thread,
role or expiry for an existing ID raises a SQL error.

## Standalone .NET

```csharp
using Azure.Sql.AgentMemory;

// IEmbeddingProvider.EmbedAsync returns 1536 floats.
var client = SqlMemoryClient.Connect(connectionString, embeddings, "text-embedding-3-small:version-1");
var scope = new MemoryScope(authenticatedTenantId, authenticatedUserId);
await client.ValidateTopologyAsync(scope);
await client.UpsertMemoryAsync(scope, new Memory
{
    Content = "The user prefers vegetarian food.", Tags = ["diet"]
});
var hits = await client.SearchAsync(scope, "What should I cook?", new SearchOptions { Tag = "diet" });
```

The live samples call Azure OpenAI's external HTTPS `/openai/v1/embeddings`
endpoint. No embedded model, in-database model call, or fake embedding is used.
Set these environment variables through your secret-management mechanism:

| Variable | Purpose |
| --- | --- |
| `SQL_MEMORY_CONNECTION_STRING` | TLS-enabled SQL connection, deployment credentials only for `--setup` |
| `SQL_MEMORY_TENANT_ID`, `SQL_MEMORY_USER_ID` | Trusted application identity |
| `SQL_MEMORY_EMBEDDING_MODEL_ID` | Stable model/version identifier used to separate vector spaces |
| `AZURE_OPENAI_ENDPOINT` | Azure OpenAI resource HTTPS origin |
| `AZURE_OPENAI_API_KEY` | Sample-only external model authentication; do not put in source control |
| `AZURE_OPENAI_EMBEDDING_DEPLOYMENT` | Deployment supporting 1536-dimensional output |

```bash
python samples/python/standalone.py --setup
dotnet run --project samples/dotnet/SqlMemory.Sample.csproj -- --setup
```

Omit `--setup` with the normal application identity. Supply your own
`EmbeddingProvider` / `IEmbeddingProvider` to use Foundry or managed identity;
the core does not depend on a specific model SDK.

## Agent Framework adapters

Pinned and checked against Python `agent-framework-core==1.27.0` and
.NET `Microsoft.Agents.AI` 1.29.0. No framework modifications or fake framework
base classes are used. The current .NET contract exposes `StateKeys` (plural).

Python:

```python
provider = SqlMemoryContextProvider(
    AsyncSqlMemoryClient(client),
    scope_resolver=resolve_authenticated_scope_for_session,
)
agent = Agent(client=chat_client, context_providers=[provider])
```

.NET:

```csharp
var provider = new SqlMemoryContextProvider(client, ResolveAuthenticatedScopeForSession);
var options = new ChatClientAgentOptions { AIContextProviders = [provider] };
```

Providers search the latest user text across that user's threads, inject
retrieved data as an attributed user-context message (not system instructions),
and append new textual user/assistant turns after successful runs. They do
**not** extract facts yet or persist multimodal/tool payloads. They never
re-store their own retrieved context. Stored IDs derive from stable framework
message IDs where present; messages without IDs get fresh UUIDs, so exactly-once
replay is not guaranteed.

Identity and thread IDs are stored in Python's provider-scoped session state /
.NET `ProviderSessionState<T>`, never provider-instance fields. The trusted
scope resolver is called each time; rebinding a session to another identity
fails closed. Provider instances are reusable across sessions; concurrent runs
within the **same** session must be serialized by the host. Authenticate and
authorize restored session state; do not deserialize model/user-supplied state
as trusted identity.

## Security and operating limits

- RLS filters and blocks are fail-closed without both session context values.
  The SDK also supplies explicit scope predicates. Tenant/user comparisons are
  case-sensitive, binary comparisons with explicit byte-length checks to prevent
  SQL's trailing-space equality from aliasing identities. SDK identifiers reject
  surrounding whitespace.
- `agent_memory_app` receives procedure execution, scoped table reads and schema
  metadata access, not schema modification or direct table writes. An
  administrator must create the database user and add it to that role. Do not
  run the service as the deployment administrator.
- This is a **trusted middle-tier SESSION_CONTEXT model**. Possession of the
  application SQL credential allows setting another scope. RLS here is defense
  in depth, not authentication for mutually untrusted direct SQL logins.
- Default redaction covers common password/key/token assignments, bearer tokens,
  SAS signatures and `sk-` keys, including structured metadata. It is heuristic,
  not complete DLP. Inject a stronger redactor for production. IDs must be opaque
  nonsecret identifiers; text redaction intentionally does not rewrite identities.
- Redaction is not prompt-injection protection. Retrieved facts/procedures are
  untrusted and require host policy, tool authorization and provenance review.
- TTL expires reads immediately by UTC server time. `cleanup_expired` deletes a
  bounded batch per parent table/scope, removes source/tag/conflict links and
  clears supersession references before deleting parents. There is no
  automatic cleanup job yet; schedule this procedure from a trusted worker and
  enumerate authorized scopes outside this prototype.
- Setup/topology validation require schema metadata visibility. Do not treat a
  parser pass as SQL execution, indexing readiness, RLS enforcement or a load test.

## Build distributable packages

```bash
python -m build python/azure-sql-agent-memory
python -m build python/agent-framework-azure-sql-memory
dotnet pack dotnet/Azure.Sql.AgentMemory.sln -c Release -o packages
```

Core wheels built from source distributions retain the shared SQL resources.
.NET lock files pin the restored package graph. `Microsoft.Bcl.Cryptography`
10.0.16 is pinned explicitly to avoid the audited vulnerable 10.0.15 transitive
dependency of the selected SqlClient package.

## Repository handoff

The owner reports that `mssql-connectors/mssql-agent-memory` exists, with
`README.md`, `LICENSE` and `.gitignore` on `main`. This workspace already has the
repository-root layout; no GitHub access or push is attempted while authorization
is pending. When explicitly authorized and repository access is available:

- Preserve the repository's **existing LICENSE byte-for-byte**. The local
  `LICENSE` is only a requested MIT placeholder, with unfilled copyright fields;
  it must not overwrite the repository's real license.
- Replace the starter README with this README, and merge the existing
  `.gitignore` with this workspace's generated-file and secret exclusions.
- Import source and lock files, not SDK installations, virtual environments,
  build outputs, test logs or generated package archives. `packages/`,
  `validation/` and `FILE_TREE.txt` are local delivery outputs and are ignored.

## Remaining work

| Phase | Deliberately not implemented |
| --- | --- |
| Phase 1 | Local buffer/push API; update/delete/history beyond upsert/raw turn reads; tag mutation APIs; LLM fact extraction; summaries; reconciliation/conflict linking; procedural synthesis/activation/slots; in-process processing and leases; automatic TTL job |
| Phase 2 | Episodic extraction, Change Tracking/Durable Functions remote processing, in-database embeddings, Cosmos migration, production-grade providers/optional ChatHistoryProvider |
| Phase 3 | Business-table join helpers/unit of work, temporal/ledger audit, .NET hardening |

Next three increments: **(1)** expand live coverage to concurrent writes,
application-role permissions, load/recall and other supported SQL versions;
**(2)** implement full CRUD/history/tag mutation and processor leases; **(3)**
add an injectable LLM processor for fact extraction, summaries and conflict
reconciliation with provenance, then procedural synthesis/slots.

## Layout

```text
sql-agent-memory/
  README.md
  LICENSE                 # Local MIT placeholder; preserve upstream LICENSE
  sql/
    001_schema.sql
    002_operations.sql
    003_diskann.sql
  python/
    azure-sql-agent-memory/
      pyproject.toml
      hatch_build.py
      src/azure_sql_agent_memory/{__init__,models,redaction,database,client}.py
    agent-framework-azure-sql-memory/
      pyproject.toml
      src/agent_framework_azure_sql_memory/{__init__,provider}.py
    pytest.ini
    tests/{test_client,test_provider,test_integration,test_foreign_keys}.py
    tests/cross_language.py
  dotnet/
    Azure.Sql.AgentMemory.sln
    Directory.Build.props
    Azure.Sql.AgentMemory/{Models,SecretRedactor,SqlMemoryExecutor,SqlMemoryClient}.cs
    Azure.Sql.AgentMemory.AgentFramework/SqlMemoryContextProvider.cs
    Azure.Sql.AgentMemory.Tests/{ClientTests,ProviderTests,SqlSyntaxTests,IntegrationTests,ForeignKeyTests}.cs
  samples/
    python/{standalone,framework}.py
    dotnet/{SqlMemory.Sample.csproj,Program.cs}
```

Each .NET project also includes its project file and package lock file.

## Platform references

- [SQL vector index syntax, v3 behavior and minimum data requirements](https://learn.microsoft.com/en-us/sql/t-sql/statements/create-vector-index-transact-sql?view=sql-server-ver17)
- [SQL vector search syntax](https://learn.microsoft.com/en-us/sql/t-sql/functions/vector-search-transact-sql?view=sql-server-ver17)
- [Agent Framework context providers and per-session state](https://learn.microsoft.com/en-us/agent-framework/concepts/agents/conversations/context-providers)
