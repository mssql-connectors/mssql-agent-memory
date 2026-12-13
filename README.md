# SQL Agent Memory SDK - experimental Phase 0

Python and .NET SDKs over a shared SQL `agent_memory` schema. This is an
experimental prototype, **not an official Microsoft release or a
production-ready memory service**. Both core SDKs work without Agent Framework.
Install from source below; published package availability is not asserted.

## Status and compatibility

PR #1 merged on December 13, 2026. The merged code requires **schema v2**:
six trusted same-tenant/user composite foreign keys, relational provenance and
tags, and public UUID/JSON-array SDK contracts. Source turns must be stored
before a memory references them. Setup rejects v1 stores; there is **no automatic
v1 migration**. Start with a fresh disposable database.

| Area | Implemented | Not implied |
| --- | --- | --- |
| Storage | Turns, memory upsert, paginated reads, tags/kind/thread filters, RLS | Full CRUD/history or production migrations |
| Retrieval | Exact cosine + full-text candidates, SQL reciprocal rank fusion (RRF); opt-in DiskANN | Certified recall, latency or load targets |
| Safety | Redaction before embedding/storage, TTL read filtering and scoped cleanup | Complete DLP, prompt-injection protection or automatic cleanup scheduling |
| Adapters | Python and .NET Agent Framework context providers | LLM fact extraction, summaries, reconciliation or procedural synthesis |
| Validation | Committed v2 evidence reports 60 Python tests passed live | Current .NET v2 or external embedding-service validation |

[Schema v2 evidence](validation/FK_ENFORCEMENT.md) records the current validation
limits. Its draft/merge-gate wording is historical. The 39 Python / 29 .NET
results in [earlier live evidence](validation/LIVE_SQL.md) describe **schema v1**,
not proof of current .NET v2 compatibility. This documentation change does not
claim a fresh live run. The [design document](docs/SQL-Agent-Memory-Design.md)
describes plans as well as implemented behavior; it is not an API guarantee.

## Prerequisites

| Requirement | Details |
| --- | --- |
| Python | Python 3.11+; mandatory **`mssql-python==1.19.0`**, pinned in the core manifest; never substitute `pymssql` or `pyodbc` |
| .NET | .NET SDK 10; core uses `Microsoft.Data.SqlClient` |
| Linux native libraries | Driver/platform dependencies including `libltdl.so.7` (`libltdl7` on Debian/Ubuntu); .NET needs ICU. Importing Python alone does not prove native driver loading works. |
| Database | Azure SQL or SQL Server 2025 build with native `VECTOR(1536)` and full-text search installed/enabled; older SQL Server releases are unsupported |
| Optional DiskANN | Engine supporting writable vector index format v3 and `TOP (...) WITH APPROXIMATE`; not every SQL Server 2025 build supports it |
| Embeddings | External provider returning 1536 finite, nonzero float32-compatible values; samples use an Azure OpenAI deployment supporting 1536 dimensions |
| Identity | Deployment principal for setup; separate application principal assigned to `agent_memory_app`; trusted tenant/user identity supplied by the host |

SQL feature availability depends on the engine/build, not just its product
name. Preview policy is an administrator decision; the SDK does not enable
preview features or `ALLOW_STALE_VECTOR_INDEX`. Full-text indexing is asynchronous
and initially English (1033), so lexical results may lag a successful write.

## Quickstart: run the checked-in examples

Run commands from the repository root. These examples are source-checked
against the merged API; a live run needs your SQL and model resources and may
incur charges. They append a source turn, upsert a vegetarian preference linked
to that turn, then search for a meal suggestion. Repeated runs add new UUIDs.

### Python

```bash
python -m venv .venv
. .venv/bin/activate
python -m pip install ./python/azure-sql-agent-memory
```

On Windows activate with `.venv\Scripts\Activate.ps1` instead. Securely inject
these variables into the process; do not commit credentials or `.env` files:

| Variable | Value |
| --- | --- |
| `SQL_MEMORY_CONNECTION_STRING` | SQL connection string in the selected driver's syntax (below) |
| `SQL_MEMORY_TENANT_ID`, `SQL_MEMORY_USER_ID` | Nonsecret, authenticated application identity; not model/user-controlled scope |
| `SQL_MEMORY_EMBEDDING_MODEL_ID` | Stable identifier for the actual model/version, not just a reusable deployment alias |
| `AZURE_OPENAI_ENDPOINT` | Azure OpenAI resource HTTPS origin |
| `AZURE_OPENAI_API_KEY` | Model credential supplied by your secret manager |
| `AZURE_OPENAI_EMBEDDING_DEPLOYMENT` | Deployment supporting 1536-dimensional output |

Python connection-string shape (placeholders only):

```text
Server=tcp:<server>.database.windows.net,1433;Database=<database>;UID=<user>;PWD={<password>};Encrypt=yes;TrustServerCertificate=no;
```

Use `UID` and `PWD`, not .NET's `User Id`/`Password` aliases. Braces delimit a
password containing semicolons; escape a literal closing brace as `}}`. The SDK
passes the string unchanged to `mssql_python.connect` and uses `?` parameters.

```bash
# Fresh database; use deployment credentials for this first invocation only.
python samples/python/standalone.py --setup
# Switch SQL_MEMORY_CONNECTION_STRING to the application principal, then:
python samples/python/standalone.py
```

[The complete Python example](samples/python/standalone.py) includes its embedding
provider; no undefined `embeddings` object or separately installed model SDK is
needed. To use the API in your own application:

```python
import os
from azure_sql_agent_memory import Memory, Scope, SqlMemoryClient

# Reuse the complete sample's provider, or implement embed(text) yourself.
from samples.python.standalone import AzureOpenAIEmbeddings

embeddings = AzureOpenAIEmbeddings(
    os.environ["AZURE_OPENAI_ENDPOINT"], os.environ["AZURE_OPENAI_API_KEY"],
    os.environ["AZURE_OPENAI_EMBEDDING_DEPLOYMENT"],
)
client = SqlMemoryClient.connect(
    os.environ["SQL_MEMORY_CONNECTION_STRING"], embeddings,
    embedding_model=os.environ["SQL_MEMORY_EMBEDDING_MODEL_ID"],
)
scope = Scope(os.environ["SQL_MEMORY_TENANT_ID"], os.environ["SQL_MEMORY_USER_ID"])
client.validate_topology(scope)  # Run the --setup example first.
client.upsert_memory(scope, Memory("The user prefers vegetarian food.", tags=("diet",)))
for hit in client.search(scope, "What should I cook?"):
    print(hit["content"], hit["score"])
```

Run that snippet from the repository root (for example, `python -`); the sample
module is repository code, not an installed package. Reads return named-column
dictionaries; JSON metadata remains JSON text. Page with `limit` and `after_id`
using the last row's `id`. `thread_id=None` selects all threads for the scoped user.

### .NET

Use the same variable names but change `SQL_MEMORY_CONNECTION_STRING` to
SqlClient syntax; do not reuse Python-specific keyword guidance:

```text
Server=tcp:<server>.database.windows.net,1433;Database=<database>;User ID=<user>;Password=<password>;Encrypt=True;TrustServerCertificate=False;
```

Construct real strings with `SqlConnectionStringBuilder` when values need
escaping. The sample project references the local SDK projects, so no published
NuGet package is required:

```bash
dotnet restore samples/dotnet/SqlMemory.Sample.csproj --locked-mode
# Deployment credentials; omit --setup if Python already initialized this database.
dotnet run --project samples/dotnet/SqlMemory.Sample.csproj -- --setup
# Switch to application credentials, then:
dotnet run --project samples/dotnet/SqlMemory.Sample.csproj
```

[The complete .NET example](samples/dotnet/Program.cs) implements
`IEmbeddingProvider.EmbedAsync`, calls `SqlMemoryClient.Connect`,
`CreateMemoryStoreAsync`, `ValidateTopologyAsync`, `AppendTurnsAsync`,
`UpsertMemoryAsync` and `SearchAsync`. It also constructs an Agent Framework
provider but does not call a chat model. The core SDK itself has no framework
dependency. Results are `MemoryRow` dictionaries with `Content`/`Id` helpers.

### Optional DiskANN

The quickstart uses exact cosine search and works without a vector index. Load
at least 100 real, non-null vectors visible to the deployment scope, then call
`create_vector_index(scope)` / `CreateVectorIndexAsync(scope)` using deployment
credentials. Explicitly select `SearchOptions(approximate=True)` /
`new SearchOptions { Approximate = true }` to use it.

`sql/003_diskann.sql` rejects existing legacy/unknown indexes. If a newly created
index has an older format, only that new index is removed and an error is raised.
Index creation is not silently skipped. See the
[SQL vector index requirements](https://learn.microsoft.com/en-us/sql/t-sql/statements/create-vector-index-transact-sql?view=sql-server-ver17).

## Architecture and security limits

Application -> core SDK -> redactor -> external embedding provider -> SQL
procedures. Canonical `sql/` resources are embedded in Python packages and .NET
assemblies. Each operation opens its own connection and sets both tenant and
user `SESSION_CONTEXT` keys; values are parameterized. Writes use transactions.
Setup runs `001_schema.sql` and `002_operations.sql` in `GO`-delimited batches;
it is not one transaction because full-text DDL cannot run inside one. Failures
propagate. Resolve the cause before reapplying; never treat setup as a v1 upgrade.

Search filters scope, TTL, model, kind, thread and tag before limiting candidates.
The score is the sum of `1 / (rrf_k + rank)` for each matching vector/lexical
candidate; missing candidates contribute zero. Ties break by internal row ID.
Do not compare distances directly to full-text rank magnitudes.

- RLS is defense in depth for a **trusted middle tier**, not authentication for
  untrusted direct SQL clients. Anyone possessing the application credential can
  set another scope. An administrator must create the application database user
  and assign `agent_memory_app`; never run the service as the deployment admin.
- Scope matching is case-sensitive with trailing-space safeguards. Resolve
  identities from authenticated host state, not prompts or restored untrusted data.
- Redaction is heuristic, not complete DLP. Retrieved memory remains untrusted
  input; enforce host policy, provenance checks and tool authorization.
- TTL hides expired rows using UTC server time. `cleanup_expired` /
  `CleanupExpiredAsync` performs bounded scoped deletion, including dependent
  links. There is no automatic cleanup job; a trusted worker must schedule it.
- Python `AsyncSqlMemoryClient` uses `asyncio.to_thread`, not a native async
  driver. Cancellation does not cancel an in-flight SQL call or possible commit.
  Embedding providers must be thread-safe; keep stable UUIDs and reconcile an
  ambiguous write before retrying. Turn IDs are immutable.
- Agent Framework adapters retrieve context and append text turns, but do not
  extract facts or persist multimodal/tool payloads. Serialize concurrent runs
  within one session. Python pins `agent-framework-core==1.27.0`; .NET pins
  `Microsoft.Agents.AI` 1.29.0.

## Contributing and releases

See [CONTRIBUTING.md](CONTRIBUTING.md) for installation, offline/live tests,
interoperability checks and evidence requirements. See
[release readiness](docs/release-readiness.md) for the proposed version scheme,
**inert** CodeQL/publishing drafts and required owner setup. No workflow in this
change publishes on merge. Package publication requires separate approval.

The repository uses the [MIT license](LICENSE), copyright 2026 mssql-connectors.

## Remaining work

| Phase | Deferred |
| --- | --- |
| Phase 1 | Full CRUD/history/tag mutation, local buffering, processor leases, fact extraction, summaries, reconciliation, procedural synthesis, automatic TTL worker |
| Phase 2 | Episodic extraction, remote processing, in-database embeddings, Cosmos migration, production providers |
| Phase 3 | Business-table joins/unit of work, temporal/ledger audit, .NET hardening |

External model calls, concurrency/load, least-privilege execution and other SQL
engine builds remain unverified by the committed current evidence. Query plans
and large-scale ANN recall are not certified.
