# Contributing

This is an experimental Phase 0 SDK, not a production service. Keep changes
scoped to one deliverable. Read the [README](README.md), canonical `sql/` scripts,
and [current schema evidence](validation/FK_ENFORCEMENT.md) before changing APIs.
Design proposals are not implemented API contracts.

## Local setup and checks

Use Python 3.11+ and .NET SDK 10. Install the platform-native dependencies listed
in the README. The current supported pin is **mssql-python==1.19.0**; retain it
unless this PR intentionally validates a version upgrade. Python SQL connectivity
must use mssql-python only; do not introduce pymssql or pyodbc. From the repository root:

```bash
python -m venv .venv
. .venv/bin/activate
python -m pip install './python/azure-sql-agent-memory[test]' \
  ./python/agent-framework-azure-sql-memory
python -m pytest -c python/pytest.ini python/tests -q --tb=short
dotnet restore dotnet/Azure.Sql.AgentMemory.sln --locked-mode
dotnet test dotnet/Azure.Sql.AgentMemory.sln -c Release --no-restore --verbosity minimal
dotnet build samples/dotnet/SqlMemory.Sample.csproj -c Release
```

Windows PowerShell activation is `.venv\Scripts\Activate.ps1`. Offline runs
skip SQL/interop tests when their environment variables are absent; skipped tests
are not live evidence. Record actual counts, not a historical expected count.
No formatter/linter command is currently prescribed by this repository.

Build packages without uploading them:

```bash
python -m build python/azure-sql-agent-memory
python -m build python/agent-framework-azure-sql-memory
dotnet pack dotnet/Azure.Sql.AgentMemory/Azure.Sql.AgentMemory.csproj -c Release -o packages
dotnet pack dotnet/Azure.Sql.AgentMemory.AgentFramework/Azure.Sql.AgentMemory.AgentFramework.csproj -c Release -o packages
```

Check SQL resources survive wheel/sdist packaging and .NET embedding. Do not
commit environments, generated packages, logs containing private data, or secrets.

## Live and interoperability tests

Only use a fresh, disposable SQL database with VECTOR and full-text support.
Inject `SQL_MEMORY_TEST_CONNECTION_STRING` (Python driver syntax) and
`SQL_MEMORY_TEST_DOTNET_CONNECTION_STRING` (SqlClient syntax) through a secret
manager. Never put values in an issue, PR, command transcript or evidence packet.
These tests create schema/indexes and mutate/delete their generated scopes.

```bash
python -m pytest -c python/pytest.ini python/tests -m integration -v
dotnet test dotnet/Azure.Sql.AgentMemory.sln -c Release --filter Category=Integration
```

For cross-language validation, both connection variables must target the same
disposable database. Set `SQL_MEMORY_TEST_CROSS_SCOPE` to a unique nonsecret test
scope, then run in order:

```bash
python python/tests/cross_language.py prepare
dotnet test dotnet/Azure.Sql.AgentMemory.sln -c Release
python python/tests/cross_language.py verify
```

Full-text population must finish before the interop read; vector-only success
is not proof of hybrid retrieval. The verify step removes its scope's rows.
Never silently downgrade a live failure into an offline pass. Record engine
build, schema/index version, executed/skipped counts and unverified cases.
Schema v2 rejects v1 stores: migrations require a separate design and review.

## Change and review expectations

Preserve Python/.NET storage-contract parity, tenant/user isolation, parameterized
SQL, redaction-before-embedding, TTL semantics and stable-ID retry behavior.
Add focused tests for changed behavior and update directly affected docs. Explain
public API, storage-schema and dependency compatibility changes. Preserve the
root MIT license and third-party notices; contribute only material you may license.

Use the PR template to report exact commands, exit codes, failures/skips and
unverified work. Never turn an unavailable runner or missing credential into a
passing result. Risk tiers: **GREEN** = low-risk, verified change; **YELLOW** =
bounded change with explicitly unresolved validation/setup; **RED** = unsafe or
breaking change whose gates remain unmet.

Until V1, the user-authorized startup loop is: publish ready for review, obtain
an independent PilotSwarm structured GitHub review comment with tier and head
SHA, address findings, and require green CI on the resulting head. GREEN review
plus green required CI permits the authorized coordinator to auto-merge without
per-PR user approval. YELLOW/RED requires resolution, not automatic merging.
If an author's tool is draft-only, assign the ready-state transition to the
coordinator; never bypass tool restrictions. Empty checks are not green CI.
Include outcomes and pending decisions in the daily digest. Hard stops to the
owner are secrets, identity changes, package publishing and breaking schema/API.
Contributors do not publish packages or create release tags as part of a PR.

Report bugs/features using the issue templates. Never include credentials,
connection strings, tenant data or private memory content. For a suspected
security vulnerability, use GitHub private vulnerability reporting if enabled;
otherwise contact a known maintainer privately, not a public issue. This project
does not claim a monitored security inbox or response SLA.

## Design changes: discuss an ADR proposal first

External contributors are welcome, including when a request challenges the design.
Read [Design principles](docs/DESIGN-PRINCIPLES.md) for the six architectural
boundaries and the API, memory-type, embedding-provider, adapter and performance
areas open to improvement. A bug violating a principle belongs in the normal
fix loop, not a by-design dismissal.

Before a code PR that changes a principle or breaks schema/API, open a
[design / ADR proposal issue](.github/ISSUE_TEMPLATE/design_proposal.md) with:

| Field | What to explain |
| --- | --- |
| Context | The user problem, current behavior and sanitized evidence. |
| Proposal | The desired change and affected principle/ADR. |
| Alternatives | Supported paths considered and their tradeoffs. |
| Impact on principles | Security, scope, SQL transactions, driver, secret handling, integrity and retrieval effects, plus compatibility/migration and validation. |

Discuss first; an accepted new/superseding ADR must record the decision before
implementation. Record context, decision, alternatives, consequences, evidence
and the prior ADR being superseded in `docs/adr/NNNN-short-title.md`; preserve
older records and mark their supersession rather than silently rewriting history.
Routine compatible improvements need no architecture exception. An open-area
change still needs owner approval if it crosses a hard stop.

See [external issue triage](docs/EXTERNAL-ISSUE-TRIAGE.md) for polite, source-backed
responses and escalation. Design conflicts are kept open for discussion, with a
YELLOW owner recommendation; only clear duplicates of ordinary issues and spam
are eligible for automatic closure when the necessary operation is authorized.
