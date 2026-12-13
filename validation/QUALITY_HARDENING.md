# Deliverable 3: quality audit and application-role regression suite

Date: 2026-12-13. Baseline: `199070762049d21278edd67ea5d97ae37ffc8b6e`,
merged PR #1 (head `6856d8b`). PR: https://github.com/mssql-connectors/mssql-agent-memory/pull/2

**Change-risk tier: YELLOW; acceptance remains blocked.** The independent review
of initial head `cbedce9` returned RED for acceptance, with three test defects,
draft state and missing execution evidence. The three defects are addressed in
this revision; independent re-review and authorized live validation are still
required. Broker readback on 2026-12-13 confirmed PR #2 is now non-draft
(`draft=false`). This is not a claim of passing least-privilege validation or
release readiness. Do not merge or publish packages automatically.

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

## Independent review corrections

| Finding at `cbedce9` | Correction in this revision |
| --- | --- |
| `app_store(store)` reused the deployment fixture, which installs schema/procedures and reapplies grants before identity checks. The original "never changes permissions" statement was incorrect. | Remove the fixture dependency. Require a preprovisioned store; check both identities, role membership and read-only topology before yielding for test writes. Dedicated teardown deletes only the unique test scope. No installer, DDL or GRANT runs in the corrected focused suite. |
| UUID spelling compared SQL uppercase to Python lowercase. | Compare parsed UUID values and use a known turn UUID containing hexadecimal letters. Order and cardinality remain checked. |
| A committing executor could persist the mismatched-scope row when an RLS regression makes the negative operation succeed. | Route that EXEC through the rollback-only query helper with an explicit outer transaction. The procedure's nested COMMIT cannot commit it; `finally` rolls back before `pytest.raises` can fail. Drain non-row result sets so deferred SQL errors surface. |
| PR remained draft. | Fresh broker readback returned `draft=false`; ready-state blocker resolved externally. |
| No executable evidence. | Still unresolved. No authorization bypass or unsupported pass claims. |

The review is preserved by the independent reviewer as
`quality-hardening-review.md`, SHA-256
`6013f6531c970f339cf9f1eaf8171245092014d5cb5fd68f438a48b4d76df633`.
The original review applies to `cbedce9`, not approval of this revision.

## What the new suite checks

| Cases | Assertions |
| --- | --- |
| 1 roundtrip/cleanup | App-role topology visibility; append and identical retry; upsert/replace with relational sources/tags; UUID identity independent of spelling; filtered read and exact hybrid-search result/RRF arithmetic; physical deletion of expired memory and turn plus removal of dependent rows; surviving links preserved. |
| 1 rollback | Missing-source upsert fails with the expected server error and preserves previous content/tags under app credentials. |
| 2 RLS (other user / other tenant) | All six tables have positive same-scope seed data; unfiltered SELECT hides it with another scope or no scope. SDK reads/search also hide it. A mismatched-session append fails specifically on a block predicate; even an unexpectedly successful operation is rolled back. |
| 1 permission matrix | Effective INSERT/UPDATE/DELETE/ALTER/CONTROL permissions are absent on six data tables; schema ALTER/CONTROL and database CREATE TABLE/CREATE PROCEDURE/ALTER ANY SECURITY POLICY permissions are absent. |
| 3 negative DML | Actual INSERT, UPDATE and DELETE are permission-denied. Statements affect zero rows even if a regression accidentally grants permission; absence of the expected error fails the test. |

Eight parameter-expanded cases in total. Every case verifies that the deployment
and app connections resolve to the same server/database but different database
users, with app role membership and without db_owner/database CONTROL. This
happens before test writes, against an already provisioned store. Missing
credentials skip the suite; invalid supplied credentials, missing grants or
invalid topology fail rather than becoming skips or being repaired by setup.
Diagnostic/negative statements use an explicit outer transaction, roll back and
close their connections. Dedicated teardown removes the unique test scope using
the deployment principal. Only this scope is seeded/deleted; the suite creates
no logins/users and makes no schema or permission changes.

## Authorized live run procedure (not executed here)

1. Use only an explicitly authorized, disposable VECTOR(1536)/full-text-capable
   database. Do not target production. Separately prepare the existing v2 store
   with the deployment principal following the repository setup instructions.
   v1 stores are not upgraded. The focused permission suite must not install or
   repair the store. Run serially: other integration tests include global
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
4. Run the focused command first, before the full suite can reapply grants.
   Require **8 passed, 0 skipped** before claiming this gap is validated. Then
   run the full suite serially and record revision, engine build, commands, exit
   codes, counts and skipped reasons. Full-suite setup still changes global
   schema/grants; the no-DDL/no-grant claim is for `test_app_role.py` only.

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
| Original broker checkout of main, job `job-846d9a23b9e51daa3c9d77d2` | Succeeded according to author's tool result; workspace later cleaned. Reviewer subsequently received `job not found`, so handle is not durable independent evidence. | 0 (original result) |
| Broker comparison `1990707...main` before original publication | Identical, ahead 0 / behind 0; baseline confirmed | N/A (API) |
| `python -m pytest -c python/pytest.ini python/tests -q --tb=short` (baseline attempt before initial edits) | **Rejected: command executable is not allowed.** No process/job started; no bypass. | N/A (authorization rejection, not test exit) |
| Independent reviewer: `python -m pytest -c python/pytest.ini python/tests/test_app_role.py --collect-only -q` | Reviewer reports same executable rejection; no process/exit or bypass | N/A |
| Revision checkout of `quality-hardening-app-role`, workspace `ws-718894e2658b7cb7dac0c472`, job `job-08765a1f512248dff72d58e9` | Succeeded | 0 |
| Corrected-suite collection/compilation/execution | **Not run**. Runner authorization remains unresolved; no alternative executable/endpoint tried. No live credentials in runner. | N/A |
| Manual source review/readback | Revised fixture lifecycle, UUID comparison and explicit rollback transaction reviewed in isolated workspace; not executable validation | N/A |
| .NET build/tests and cross-language rerun | Not run in this deliverable; no .NET files changed | N/A |

No dependencies were installed, no database was contacted and no credentials
were requested or transferred. Prior recorded results (60 live Python v2 tests;
34 offline passes/26 skips; historical v1 39 Python/29 .NET) are audit inputs only,
not results of this patch. See `validation/FK_ENFORCEMENT.md` for provenance.

## Unverified items and review handoff

- Corrected-suite collection and live runtime, including outer-transaction
  rollback behavior, permission-error matching and target metadata visibility.
- Least-privilege ANN dynamic-SQL execution and .NET app-role parity. This suite
  uses exact search, asserts RRF arithmetic, and does not wait for full-text
  population or claim non-null lexical rank/semantic quality.
- Current .NET v2/cross-language validation, concurrency/load, real model calls,
  10k/100k/1M quality/performance, alternate SQL builds, login/token provisioning
  and pool reset semantics across all drivers. See prioritized backlog entries.
- Independent re-review of the corrections and explicit owner approval.

Requested publication state is **READY for review**, now confirmed by broker.
The initial PR body describes `cbedce9` and draft creation. The broker cannot edit
that body; a correction comment and this revised packet supersede its stale
head/readiness and fixture statements. Coordinator should refresh the body.
No merge, package publication or workflow changes are authorized by this packet.
