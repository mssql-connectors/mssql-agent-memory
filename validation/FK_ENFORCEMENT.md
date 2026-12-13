# PR #1: engine-enforced relationship revision

Date: 2026-12-13. Branch: `phase0-sdk`. Draft only; do not merge.

Risk tier: **RED / merge-blocked** until current .NET validation, two independent
reviews and explicit owner merge approval are complete. This is a breaking
experimental storage-schema change, not an in-place production migration.

## Implementation

- Single-column surrogate `id` primary keys on turns, memories and summaries;
  tenant/user/public-ID lookup keys are separate unique indexes.
- Six trusted composite foreign keys reference `(id, tenant_id, user_id)`:
  `memory_sources` -> memories and turns; both `conflict_links` endpoints ->
  memories; `memories.superseded_by` -> memories; tags -> memories.
- BIN2 scope keys plus trailing-space CHECKs prevent padded identity aliases.
  New relationship tables have RLS filter and insert/update block predicates.
- Provenance and tags are canonical relational data. SDK JSON-array input/output
  contracts remain; upsert resolves public turn UUIDs to scoped surrogate IDs
  transactionally. Missing sources roll back the whole upsert. Duplicate inputs
  become sets ordered by first occurrence. Reads project JSON from relationships.
- TTL cleanup removes dependent links, clears supersession references, and then
  deletes expired parents in one transaction. Expired source-turn links are
  removed even when the derived memory survives.
- Both SDKs deploy the same canonical SQL scripts. Both topology validators
  require v2, three single-id PKs, six enabled/trusted/noncascading FKs with exact
  endpoint and column mappings, and 18 RLS predicates.
- v1 stores are rejected explicitly. A separately reviewed, all-tenant migration
  is required for existing data; no silent backfill or destructive upgrade.
- Python still uses only `mssql-python==1.19.0` and `?` parameters.

## Current validation (not the earlier v1 evidence)

| Command/check | Result | Exit |
| --- | --- | --- |
| `python -m pytest -c python/pytest.ini python/tests -q --tb=short` against dedicated SQL | **60 passed, 0 skipped** | 0 |
| Isolated runner: same pytest suite, with workspace-local dependencies | **34 passed, 26 skipped** (no live credentials in runner) | 0 |
| `dotnet build dotnet/Azure.Sql.AgentMemory.sln --disable-build-servers -c Release --verbosity quiet` in isolated runner | **Rejected: command executable is not allowed** | No process started |
| Current .NET tests / cross-language verification | **Not run; blocked by runner authorization** | N/A |

Live tests used only `azuresql-memory-test:1433`, database
`agent_memory_fk_433d17b1`, newly created for this revision on the owner's
previously supplied dedicated test container. No production SQL instance was
contacted, and the container itself was not recreated. Credentials were not
sent to the build runner or written to source/evidence.

The live Python suite includes 18 negative FK cases (six relationships times
orphan/other-user/other-tenant), positive same-owner links, rollback on missing
sources, linked TTL cleanup, and disabled/untrusted-FK topology failures.
Existing upsert/read/search, RLS and DiskANN tests also passed. Catalog results:
schema v2; six scoped FKs; three surrogate PKs; VECTOR(1536); three full-text
indexes; RLS enabled with 18 predicates; DiskANN version 3.

The first negative-test run correctly received FK violations, but its assertion
expected SQL error 547 in the Python driver's message. This driver omits the
numeric code from the string. Assertions now require the actual FOREIGN KEY
message and the specific constraint name. The repeated full suite passed.

Historical 39-Python/29-.NET results in LIVE_SQL.md and RESULTS.md describe v1,
not this revision. They must not be presented as current .NET evidence.

## Release gates

- Authorize `dotnet` in the build runner and run the current full .NET suite,
  including the three new live FK/rollback/topology cases and cross-language test.
- Complete two independent reviews and obtain explicit owner approval before merge.
- Real model calls, load/concurrency, least-privilege execution and other SQL
  engine builds remain outside this validation.
- No broker tool is exposed for editing an existing PR body; post this evidence
  in a PR comment and have an authorized maintainer update the body.
