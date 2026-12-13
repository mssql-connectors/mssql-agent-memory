# Deliverable 3: quality audit and application-role regression suite

Date: 2026-12-13. Baseline: `199070762049d21278edd67ea5d97ae37ffc8b6e`,
merged PR #1 (head `6856d8b`).

**Risk tier: YELLOW.** Test/documentation-only change, but the new integration
suite has not executed. This is not a claim of passing least-privilege validation
or release readiness. Independent review and authorized live validation are
required before owner approval. Do not merge or publish packages automatically.

## Scope and rationale

The audit/backlog is in `docs/BACKLOG.md`. Six real composite scoped FKs already
exist and have Python engine-level test evidence; adding another storage schema
would not close the most useful remaining gap. Existing integration fixtures
connect as the deployment principal. The selected single fix is a separate
application-role permission regression suite, using the real official driver.

Only three new files are in scope: `python/tests/test_app_role.py`,
`docs/BACKLOG.md` and this evidence packet. No SQL/SDK/driver/grant changes,
workflows, migrations, package publication or deployments are included.
The broker has no issue-creation operation, so the backlog is a document.

## What the new suite checks

| Cases | Assertions |
| --- | --- |
| 1 roundtrip/cleanup | App-role topology visibility; append and identical retry; upsert/replace with relational sources/tags; filtered read and exact hybrid-search result/RRF arithmetic; physical deletion of expired memory and turn plus removal of dependent rows; surviving links preserved. |
| 1 rollback | Missing-source upsert fails with the expected server error and preserves previous content/tags under app credentials. |
| 2 RLS (other user / other tenant) | All six tables have positive same-scope seed data; unfiltered SELECT hides it with another scope or no scope. SDK reads/search also hide it. A mismatched-session append fails specifically on a block predicate and persists no turn. |
| 1 permission matrix | Effective INSERT/UPDATE/DELETE/ALTER/CONTROL permissions are absent on six data tables; schema ALTER/CONTROL and database CREATE TABLE/CREATE PROCEDURE/ALTER ANY SECURITY POLICY permissions are absent. |
| 3 negative DML | Actual INSERT, UPDATE and DELETE are permission-denied. Statements affect zero rows even if a regression accidentally grants permission; absence of the expected error fails the test. |

Eight parameter-expanded cases in total. Every case verifies that the deployment
and app connections resolve to the same server/database but different database
users, with app role membership and without db_owner/database CONTROL.
Missing credentials skip the suite; invalid supplied credentials or grants fail
rather than becoming skips. Diagnostic statements roll back and close their
connections. Existing deployment fixture cleanup removes the unique test scope.
The suite creates no logins/users and never changes permissions.

## Authorized live run procedure (not executed here)

1. Use only an explicitly authorized, disposable VECTOR(1536)/full-text-capable
   database. Do not target production. Prepare the existing v2 store with the
   deployment principal following the repository setup instructions. v1 stores
   are not upgraded. Run serially: existing integration tests include global
   topology/index DDL and are not safe for parallel workers in one database.
2. Have the database owner provision a **separate** application principal in that
   database and add only `agent_memory_app` membership. Do not grant db_owner,
   db_datawriter, schema ALTER, database CONTROL or extra direct write rights to
   make a failing test pass. Account for inherited/public grants; the tests check
   effective permissions, not merely named role membership.
3. In an authorized test environment, install the repository's documented test
   dependencies, retaining **`mssql-python==1.19.0`**. No pymssql/pyodbc substitute.
   Supply `SQL_MEMORY_TEST_CONNECTION_STRING` for the deployment principal and
   `SQL_MEMORY_TEST_APP_CONNECTION_STRING` for the application principal through
   approved secret injection. Never put values in source, command arguments,
   logs, PR comments or this credential-free build runner.
4. Run the focused command below. Require **8 passed, 0 skipped** before claiming
   this gap is validated. Then run the full suite serially and record the exact
   revision, engine build, commands, exit codes, counts and skipped reasons.

```text
python -m pytest -c python/pytest.ini python/tests/test_app_role.py -q --tb=short -rs
python -m pytest -c python/pytest.ini python/tests -q --tb=short -rs
```

RLS here protects database operations according to the application-set session
scope; it does not authenticate an end user. Scope resolution must remain tied
to trusted application identity. The suite deliberately tests changing scope,
not a claim that the shared application principal cannot choose another scope.

## Evidence from this work

| Operation / exact command | Result | Exit |
| --- | --- | --- |
| Broker checkout of `main` into `ws-16fd05c3b117a00aec0b669b` | Succeeded; checkout job `job-846d9a23b9e51daa3c9d77d2` | 0 |
| Broker comparison `1990707...main` | Identical, ahead 0 / behind 0; full baseline SHA above | N/A (API) |
| `python -m pytest -c python/pytest.ini python/tests -q --tb=short` (baseline attempt, before edits) | **Rejected: command executable is not allowed.** No test process/job started. No alternative executable/endpoint was used to bypass the denial. | N/A (authorization rejection, not a test exit) |
| New-suite execution / collection / compilation | **Not run** because command authorization is blocked; live credentials are also unavailable in the isolated runner | N/A |
| Manual source review/readback | Compared SQL grants, client/executor flow, existing fixtures and FK tests; reviewed the new file in the isolated workspace | N/A; not executable validation |
| .NET build/tests and cross-language rerun | Not run in this deliverable; no .NET files changed | N/A |

No dependencies were installed, no database was contacted and no credentials
were requested or transferred. Prior recorded results (60 live Python v2 tests;
34 offline passes/26 skips; historical v1 39 Python/29 .NET) are audit inputs only,
not results of this patch. See `validation/FK_ENFORCEMENT.md` for provenance.

## Unverified items and review handoff

- New-suite collection and live runtime, including permission-error message
  matching and metadata visibility on the target engine/driver.
- Least-privilege ANN dynamic-SQL execution and .NET app-role parity. This suite
  uses exact search, asserts RRF arithmetic, and does not wait for full-text
  population or claim non-null lexical rank/semantic quality.
- Current .NET v2/cross-language validation, concurrency/load, real model calls,
  10k/100k/1M quality/performance, alternate SQL builds, login/token provisioning
  and pool reset semantics across all drivers. See prioritized backlog entries.
- Independent PilotSwarm review and explicit owner approval.

Requested publication state is **READY for review**. The broker exposes only
`github_create_draft_pr`; the coordinator must flip the resulting draft to ready.
That tool limitation is not owner approval to leave it draft indefinitely. No
merge, package publication or workflow changes are authorized by this packet.
