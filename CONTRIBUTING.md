# Contributing

This is an experimental Phase 0 SDK, not a production service. Keep changes
scoped to one deliverable. Read the [README](README.md), canonical `sql/` scripts,
and [current schema evidence](validation/FK_ENFORCEMENT.md) before changing APIs.
Design proposals are not implemented API contracts.

## Local setup and checks

Use Python 3.11+ and .NET SDK 10. Install the platform-native dependencies listed
in the README. The Python driver must remain **mssql-python==1.19.0**; do not
introduce pymssql or pyodbc. From the repository root:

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

Submit ready for review when your work and evidence are prepared. If your tool
can only open a draft, explicitly assign the ready-state transition to the
coordinator. An independent PilotSwarm review and explicit owner approval are
required before integration. Do not merge, create release tags or publish
packages as part of a contribution.

Report bugs/features using the issue templates. Never include credentials,
connection strings, tenant data or private memory content. For a suspected
security vulnerability, use GitHub private vulnerability reporting if enabled;
otherwise contact a known maintainer privately, not a public issue. This project
does not claim a monitored security inbox or response SLA.
