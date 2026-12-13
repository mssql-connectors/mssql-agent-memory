# Live SQL integration evidence

**Risk tier: YELLOW** - new, large SDK/storage implementation.

## Authorized target

Only `azuresql-memory-test:1433`, the fresh dedicated instance supplied by the
owner, was contacted. The supplied password was used in process memory and
child-process environment variables, never written to source, test configuration,
reports or artifacts. Captured output was redacted before being saved.

Two databases were created on that instance:

| Database | Purpose |
| --- | --- |
| `agent_memory_integration_433d17b1` | Python schema deployment and SQL integration tests |
| `agent_memory_integration_433d17b1_net` | Fresh .NET deployment and Python/.NET cross-client verification |

The instance reports Microsoft SQL Azure `12.0.2000.8`, build date November 27,
2026, engine edition 5. Database compatibility level was 170. No server-wide
configuration or production instance was changed. The database preview/stale
index options were not enabled by the SDK or test controller.

## Final results

| Run | Command | Exit | Result |
| --- | --- | --- | --- |
| Full Python suite | `python -m pytest -c python/pytest.ini python/tests -q --tb=short` | 0 | **39 passed, 0 skipped** |
| Python interop preparation | `python python/tests/cross_language.py prepare` | 0 | Memory and source turn written using `mssql-python==1.19.0` |
| Full .NET suite | `dotnet test dotnet/Azure.Sql.AgentMemory.sln --disable-build-servers -c Release --verbosity quiet` | 0 | **29 passed, 0 skipped** |
| Python interop verification | `python python/tests/cross_language.py verify` | 0 | Read .NET update and appended turn; ANN and lexical rank both 1; RRF equals `2/61` |

The full suites include five Python SQL tests and six .NET SQL/interop tests.
No live tests were skipped in the reported final runs. Database connections
were supplied via `SQL_MEMORY_TEST_CONNECTION_STRING` (Python) and
`SQL_MEMORY_TEST_DOTNET_CONNECTION_STRING` (.NET). The interop phase used both
clients against the `_net` database, with `SQL_MEMORY_TEST_CROSS_SCOPE` naming
the prepared test tenant.

Earlier runs that isolated the original failures and DiskANN checks are
preserved as historical logs. A failed initial log is not a current failure.

## What was actually exercised

- Native `VECTOR(1536)` storage and SDK-provided embeddings.
- Fresh schema deployment from .NET and repeated deployment from both SDKs.
- Idempotent memory upsert, content updates, source-turn provenance, tag filters,
  thread history and keyset pagination.
- Immutable turn IDs: identical retry is a no-op; changed content raises SQL
  error 51011.
- Real RLS filtering across users/tenants and blocking mismatched write scope.
  The .NET test asserts SQL error 33504 for a blocked write.
- Trailing-space user identity cannot alias the real user under the SQL policy.
- Expired rows are hidden; scoped TTL cleanup physically removes them.
- DiskANN creation after loading 120 distinct vectors through each SDK.
- Post-index DML and approximate search recall of the updated memory.
- Other users cannot retrieve the indexed test memories.
- Python writes -> .NET reads/searches/updates/appends -> Python reads/searches.
- Real full-text contribution to hybrid retrieval, not a vector-only fallback:
  vector rank 1 + lexical rank 1 yields `1/61 + 1/61`.

Embeddings use SHA256-derived float vectors, identical across Python and .NET.
They are deterministic test fixtures, not evidence of a real model's semantic
quality.

## Catalog evidence

`sql-topology.json` captures both databases after the suites:

| Property | Python DB | .NET DB |
| --- | --- | --- |
| Schema version | 1 | 1 |
| Vector dimension | 1536 | 1536 |
| Enabled full-text indexes | 3 | 3 |
| Enabled RLS policy | 1 | 1 |
| RLS predicates | 12 | 12 |
| `IX_memory_vector` format | **3** | **3** |
| Full-text population status at capture | 0 (idle) | 0 (idle) |

The temporary test scopes were cleaned up by fixtures and the interop verifier.
The dedicated databases, schema and indexes were retained for inspection.

## Failures found and fixed

| Initial failure | Root cause | Fix / verification |
| --- | --- | --- |
| `DDBC Error: Failed to load the driver` | Missing native `libltdl.so.7` on the worker | Extracted `libltdl7` into the private session runtime; real official-driver connections then succeeded |
| `This store requires the native VECTOR type.` | `TYPE_ID(N'vector')` returned NULL although vector casts and `sys.types` proved support | `sql/001_schema.sql` now checks the native system type in `sys.types`; both SDKs deployed successfully |
| `Cannot find the object "agent_memory.scope_policy" because it does not exist or you do not have permissions.` | Static ALTER resolved the policy before dynamic CREATE in the same batch | Added a GO boundary before ALTER; verified on the fresh .NET database and by reapplication |

The initial Python full run had 34 passes and four setup errors. After both
schema fixes, all four original integration tests passed; the expanded full
suites then passed with DiskANN and interop enabled. A catalog evidence probe
also initially referenced a nonexistent `metric` column; it was corrected to
the supported `name` and `build_parameters` fields. This was a diagnostic-query
correction, not a schema/SDK failure.

## Remaining limitations and publication blocker

- Real Azure OpenAI/Foundry embeddings and LLM processing were not called.
- Concurrent-write stress, application-role least-privilege validation,
  large-scale recall/performance and other engine versions remain unverified.
- Python async remains a documented worker-thread mirror; its cancellation
  cannot guarantee aborting an in-flight write.
- The target repository is still outside this session's active repository
  authorization. No branch or draft PR was created or updated by this session,
  and there is no PR URL to report. No unauthorized GitHub request was attempted.
  The changed source and evidence are supplied as workspace artifacts instead.
- Preserve the target repository's real MIT LICENSE when access is available;
  the workspace's LICENSE remains only the explicitly requested placeholder.
