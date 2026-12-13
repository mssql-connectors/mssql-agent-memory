# Design principles

External contributors are welcome. These principles explain which requests fit this SQL-native memory SDK, not who may contribute. Decline a request, never the person; explain the reason and the nearest supported path.

## Status and evidence

This is the contribution baseline for the current implementation, verified against `main` commit `199070762049d21278edd67ea5d97ae37ffc8b6e` on 2026-12-13. The [design document](SQL-Agent-Memory-Design.md) contains both implemented decisions and future sketches. The ADRs below record existing choices, not claims that every proposed API or security safeguard has shipped. If implementation falls short of a principle, classify that gap as a bug or hardening work, not as permission to weaken the principle.

## Non-negotiables for ordinary contributions

Changing one of these boundaries requires an ADR proposal issue and an explicitly accepted superseding ADR before implementation. A feature request or code PR alone does not change them.

| Principle | Boundary and rationale | Decision and implementation evidence |
| --- | --- | --- |
| P1: SQL-native memory | Memory remains relational SQL data, joinable with business data under one transaction and security model. Do not replace the authoritative store with a separate vector/document service. | [ADR 0001](adr/0001-sql-native-memory.md); design sections 1 and 2; [`agent_memory` tables](../sql/001_schema.sql) and [transactional operations](../sql/002_operations.sql). |
| P2: Tenant and user isolation | SQL RLS is the access boundary for memory rows; SDK filters alone are not authorization. Every scope is an authenticated tenant/user pair assigned by trusted application code. | [ADR 0002](adr/0002-rls-access-boundary.md); design sections 2 and 10; `scope_access` and `scope_policy` in [schema](../sql/001_schema.sql), [`SqlExecutor._scope`](../python/azure-sql-agent-memory/src/azure_sql_agent_memory/database.py). |
| P3: One Python SQL driver | Python uses `mssql-python` only: no `pymssql` or `pyodbc` alternative/fallback. Driver version upgrades remain possible with compatibility evidence. | [ADR 0003](adr/0003-python-driver.md); design sections 3 and 12; [dependency](../python/azure-sql-agent-memory/pyproject.toml), [`SqlExecutor.from_connection_string`](../python/azure-sql-agent-memory/src/azure_sql_agent_memory/database.py). |
| P4: Memory is not a secret store | Do not persist tokens, passwords or secrets as memories. Redact writes before storage and content before embedding. Keep credentials in an external credential facility, not memory payloads, examples, logs or issue reports. | [ADR 0004](adr/0004-no-secrets-in-memory.md); design sections 2, 4 and 9; [Python write paths](../python/azure-sql-agent-memory/src/azure_sql_agent_memory/client.py), [.NET write paths](../dotnet/Azure.Sql.AgentMemory/SqlMemoryClient.cs). |
| P5: SQL-enforced relationship integrity | Fact/source links, conflict endpoints and superseded-by references must exist in the same tenant/user scope, enforced by composite foreign keys in SQL. SDK checks or JSON conventions cannot replace them. | [ADR 0005](adr/0005-scoped-foreign-keys.md); design sections 1 and 5; [six scoped FKs](../sql/001_schema.sql), [`validate_topology`](../sql/002_operations.sql). |
| P6: SQL hybrid retrieval | Preserve native vector retrieval (DiskANN where supported) plus SQL full-text search, fused in SQL. Exact-vector plus full-text is a supported bootstrap path, not removal of hybrid search. | [ADR 0006](adr/0006-hybrid-retrieval.md); design sections 6 and 7; [`search`](../sql/002_operations.sql), [DiskANN setup](../sql/003_diskann.sql). |

## What is open to change

| Area | Welcome changes within the boundaries |
| --- | --- |
| API ergonomics | Naming, usability, diagnostics, async ergonomics and additive helpers; retain scope safety and cross-language storage compatibility. |
| Additional memory types | New types and processing behavior with evidence, retention and ownership semantics. The current kind constraint is not a promise of arbitrary types today. |
| Embedding providers | Injected providers and model integrations that preserve redaction, model identity and vector compatibility. Current code requires 1536-dimensional vectors. |
| Framework adapters | Additional adapters using the core store, without duplicating or bypassing its security and write contract. |
| Performance | Query plans, indexes, batching, ranking and benchmarks without dropping RLS, relational integrity or hybrid retrieval. |

Routine compatible work follows the normal author/reviewer loop. A change to P1-P6 requires an ADR proposal first. Breaking schema/API changes also require an ADR and explicit owner approval; being in an open area does not waive that stop. Secrets, identity changes and package publishing are other owner stops, not routine startup automation.

## Important limits, not exceptions

- The design's section 10 lists filter-only and database-per-tenant alternatives. The executable store installs RLS and requires it in topology validation; filter-only is not the supported access boundary. Separate databases may complement, not silently replace, scope enforcement.
- The design's section 9 sketches in-database model credentials. That is not implemented credential storage and is not authorization to store secrets in memory. Any such integration needs explicit security/owner review.
- The SDK currently opens a connection per operation. SQL-native placement enables joins and transactional composition in SQL; it does not promise an SDK API for enlisting business writes in a caller-owned transaction.
- The scanners recognize selected patterns and emit `[REDACTED]`, not the design sketch's broader scanner, `[REDACTED-SECRET]` marker or `sys:secret` tagging. Raw SQL is not scanned. Never represent current redaction as complete DLP or store secrets to test it in a public issue.
- DiskANN installation is optional, version-gated and requires at least 100 visible vectors. Exact search still combines vectors and full-text; unsupported ANN must fail explicitly, not pretend to succeed.

See [contribution guidance](../CONTRIBUTING.md), [external issue triage](EXTERNAL-ISSUE-TRIAGE.md), and the ADRs for rationale, alternatives and evidence.
