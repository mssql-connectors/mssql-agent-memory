# Quality hardening backlog

Audit date: 2026-12-13. Baseline: merged PR #1, commit
`199070762049d21278edd67ea5d97ae37ffc8b6e` (PR head `6856d8b`).
Scope: design section 12 and open questions supplied for Deliverable 3, compared
with the merged SQL, both SDK clients/providers, samples, tests and evidence.
No issue-creation operation is exposed by the broker, so this file is the
requested issue backlog. Priorities are proposed; these are not created issues.

## Finding: schema v2 FKs are implemented, not merely documented

`sql/001_schema.sql` creates six composite FKs on `(id, tenant_id, user_id)`:
source -> memory, source -> turn, both conflict endpoints -> memory,
supersession -> memory and tag -> memory. BIN2 scope checks, three surrogate
PKs and RLS on all six data tables accompany them. `sql/002_operations.sql`
validates exact FK endpoint/column mappings, trust, enablement and NO ACTION;
upsert resolves source UUIDs transactionally; TTL detaches dependent links.
Both SDK topology validators require v2, six scoped FKs and 18 RLS predicates.

`python/tests/test_foreign_keys.py` covers all six relationships against orphan,
other-user and other-tenant endpoints, positive same-owner links, rollback,
linked TTL cleanup and disabled/untrusted-FK rejection.
`dotnet/Azure.Sql.AgentMemory.Tests/ForeignKeyTests.cs` contains FK, rollback and
topology cases, but lacks the Python suite's cross-tenant/linked-TTL parity.

`validation/FK_ENFORCEMENT.md` records **60 Python tests passed on live v2 SQL**
and **34 passed / 26 skipped in the credential-free runner**. Those are prior
recorded results, not reruns in this audit. It explicitly says current .NET
validation is blocked. The **39 Python / 29 .NET** live results in
`validation/LIVE_SQL.md` are **v1**, not evidence for merged v2 .NET correctness.
Merge status does not turn missing validation into a pass.

Fresh-store enforcement is implemented. v1 migration is intentionally rejected,
not implemented. `summaries.source_turn_ids` remains JSON without relational
FKs; summary writes have no SDK API yet. Do not extend the six-FK claim to that
future summary provenance contract.

## Prioritized work

| ID | Priority / phase | Gap and evidence | Acceptance criteria |
| --- | --- | --- | --- |
| QH-01 | P0 / v2 release gate | Current .NET and cross-language v2 execution lacks evidence (`validation/FK_ENFORCEMENT.md`). | Authorized runner builds/tests current .NET; fresh-v2 Python -> .NET -> Python roundtrip, topology, six FK failures and rollback pass. Record commit, exact commands, engine, counts and skips. Add cross-tenant and linked-TTL .NET parity. Never reuse v1 results as v2 evidence. |
| QH-02 | P0 / security validation | Existing SQL tests use deployment credentials, not the documented `agent_memory_app` role. **This PR adds eight opt-in Python regression cases; execution is still pending.** | Run `test_app_role.py` using distinct admin/app principals in one disposable DB; all eight cases pass without extra grants. Verify topology/metadata, procedure writes, exact search, cleanup, rollback, all-six-table RLS, denied direct DML and denied deployment permissions. Separately validate ANN dynamic-SQL permissions and .NET application-role execution. |
| QH-03 | P1 / Phase 0-1 | No concurrency/load suite; `UPDLOCK`/`SERIALIZABLE`/`HOLDLOCK` in operations are not concurrency evidence. | Barrier-start independent connections for same-ID upsert/append retries, conflicting immutable turns, linked upsert vs TTL and mixed tenants. Assert unique records, atomic content/tags/sources, no dangling FKs or scope leaks. Report deadlocks, timeouts, retry policy and ambiguous-write reconciliation without hiding failures. |
| QH-04 | P1 / Phase 0 exit | 120-vector deterministic DiskANN smoke tests are not the design's 10k/100k/1M benchmark or Cosmos parity. | Reproducible shared corpus and relevance labels; compare exact/ANN/hybrid recall@k, Cosmos quality, p50/p95 latency and throughput at each scale, skew and concurrency level. Record engine/index versions, tenant filtering and resource limits. Define success thresholds before measurement. |
| QH-05 | P1 / Phase 0 exit | `samples/python/standalone.py` uses Azure OpenAI HTTP; test vectors are synthetic. Foundry SDK embeddings and external-model evidence remain missing. | Opt-in real Foundry SDK provider test plus SQL roundtrip, model identity/dimensions and pre-provider redaction assertions; explicit timeout/rate-limit/auth failure behavior. Record deployment/model version and semantic retrieval quality without credentials or sensitive prompts. Keep driver `mssql-python==1.19.0`. |
| QH-06 | P1 / portability | Live evidence names one Azure SQL engine edition/build. `sql/003_diskann.sql` gates v3 explicitly; it is not a tested multi-engine capability/fallback matrix. | Test fresh/repeated deployment, vector/full-text, six FKs/RLS, exact search and ANN opt-in failure on supported Azure SQL, MI and SQL Server 2025 builds. Assess Fabric separately rather than promise support. Exact search must remain usable when ANN is unsupported; no silent fallback from requested ANN. Document supported builds and unsupported combinations. |
| QH-07 | P1 / Phase 1 + compliance | Upsert/read and turn append exist; memory/thread deletion, user purge and revision history APIs do not (`client.py`, `SqlMemoryClient.cs`). | Specify and implement scoped delete/update/history contracts with relational dependencies and cross-language parity; erasure covers derived data and source provenance. Test tenant isolation, retention and rollback. Decide classification inheritance before extraction launches. |
| QH-08 | P1 / Phase 1 | Summary table and conflict/supersession storage exist, but no summary/extraction/reconcile APIs or processor. Providers only recall and append. | Add separately reviewed extraction, thread/user summary and reconcile contracts with durable provenance/conflict links, bounded cadence, deduplication and LLM-cost controls. Normalize/validate summary provenance before exposing writes. Test retries, redaction, scope isolation and source deletion/expiry policy. |
| QH-09 | P1 / Phase 1 | Procedural kind/activation JSON are storage fields, not synthesis/activation rules/context building/slots. | Define and test synthesis, activation semantics, preference/procedure slots and `build_procedural_context`, including conflicts and untrusted-memory handling. Do not label generic search as procedural context. |
| QH-10 | P1 / Phase 1 operations | `cleanup_expired` is callable and scoped; no scheduled TTL job exists. Async Python is a thread wrapper. | Add a separately authorized TTL scheduler with scoped identity enumeration, bounded retries and lag metrics. Exercise concurrent cleanup and cancellation/ambiguous commits; retain documented Python cancellation limits. No scheduling or deployment changes in this PR. |
| QH-11 | P2 / Phase 1 samples | Standalone/framework examples exist, but no customer-support memory-to-ticket join sample or complete processing-backed chat sample. | Runnable, documented samples using authenticated scopes, least-privilege identities and deterministic fixtures; no hardcoded credentials. Exercise joined business data without cross-tenant leakage. |
| QH-12 | P2 / migration and GA | v2 rejects v1; dimension 1536 is fixed, no migration/re-embedding path. | Separately review all-tenant v1 migration with orphan detection, rollback/restart and post-migration FK trust checks. Design dual-column/backfill/cutover for model changes; do not silently rebuild existing stores. |
| QH-13 | P2 / evidence hygiene | Historical validation files and README retain pre-merge/draft/blocker wording. | Keep historical counts, but clearly label commit/schema version and superseded lifecycle status. Publish fresh evidence per revision; link CI separately. Repository hygiene/CI work belongs to the parallel deliverables, not this patch. |

## Phase 1 completeness (both SDKs unless noted)

| Design requirement | Merged implementation | Assessment |
| --- | --- | --- |
| Full CRUD + tags + history | Memory upsert/list/search; relational tag replace/filter; immutable turn append and thread paging. | Partial. No delete/purge or memory revision history; thread history is not memory revision history. |
| Extraction, thread/user summaries, reconcile/conflict links | Schema has summaries, conflicts and supersession; client APIs do not produce/manage them. | Storage scaffolding only. |
| Procedural synthesis, activation, context, slots | `kind='procedural'`, activation JSON, generic search. | Processing/context APIs missing. |
| In-process processor and secret redaction | Redaction precedes embeddings/storage; providers append turns and recall memories. | Redaction implemented; processor/cadence absent. |
| RLS and TTL cleanup job | Six-table RLS and scoped cleanup procedure/client method. | RLS implemented; least-privilege evidence pending; scheduler absent. |
| Sync + async, official Python driver | Python sync + worker-thread async; .NET task-based client. Python dependency pins `mssql-python==1.19.0`. | Core transports present; not native asynchronous Python SQL I/O. |
| Chat and customer-support join samples | Standalone and Agent Framework recall/append samples. | Partial; processing-backed chat/ticket join not delivered. |

The .NET SDK and Agent Framework adapters were brought forward from later
phases, but that does not complete the missing Phase 0 quality gates or Phase 1
processing APIs. Phase 2 remote processing, episodic evidence rules,
in-database embeddings and migration tooling remain out of this deliverable.
