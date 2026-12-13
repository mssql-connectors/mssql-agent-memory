# ADR 0003: Use mssql-python as the Python SQL driver

Status: Accepted baseline (records the existing design and dependency).
Date: 2026-12-13.
Principle: [P3](../DESIGN-PRINCIPLES.md).

## Context and evidence

[Design sections 3 and 12](../SQL-Agent-Memory-Design.md) name `mssql-python`. The [Python package manifest](../../python/azure-sql-agent-memory/pyproject.toml) pins `mssql-python==1.19.0`; [`SqlExecutor.from_connection_string`](../../python/azure-sql-agent-memory/src/azure_sql_agent_memory/database.py) imports `mssql_python` and creates a non-autocommit connection.

## Decision

Use `mssql-python` only for Python SQL connectivity. Do not add `pymssql`, `pyodbc`, or a silent alternate-driver fallback. This decision does not change .NET's SqlClient implementation.

## Alternatives and consequences

Fix supported-platform setup, connection-string guidance or driver compatibility; provide a minimal sanitized reproduction of driver failures. Test executors remain useful for unit tests but are not production alternate-driver support. Driver version upgrades are open with compatibility evidence; the exact current version is not an immutable architectural principle. A driver replacement/addition requires an accepted superseding ADR, not a convenience PR. No claim of comparative driver superiority is needed to preserve the currently selected dependency contract.
