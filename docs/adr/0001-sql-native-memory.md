# ADR 0001: Keep memory SQL-native

Status: Accepted baseline (records the existing design and implementation).
Date: 2026-12-13.
Principle: [P1](../DESIGN-PRINCIPLES.md).

## Context and evidence

[Design sections 1 and 2](../SQL-Agent-Memory-Design.md) place memory next to customers, orders and entitlements so they can be joined under one transaction, security and backup model. Pipeline portability does not require moving this SDK's authoritative store outside SQL.

[`sql/001_schema.sql`](../../sql/001_schema.sql) defines relational memory, turns, sources, conflicts and tags. [`sql/002_operations.sql`](../../sql/002_operations.sql) implements `upsert_memory`, `append_turns` and `cleanup_expired` using SQL transactions; a memory upsert replaces sources and tags atomically with the memory row.

## Decision

Keep the authoritative memory store in SQL and preserve its ability to join business data and use SQL transactions and authorization. A separate vector/document service is not a drop-in replacement for this store's contract.

## Alternatives and consequences

Injected model clients, framework adapters and shared processing logic are welcome. A workload needing a different authoritative database can use a separate backend/project; the design's non-goals explicitly do not replace Cosmos for every workload. This SDK does not yet expose a caller-owned transaction API: [`SqlExecutor.execute`](../../python/azure-sql-agent-memory/src/azure_sql_agent_memory/database.py) commits one connection per operation. Improving composition is open work, not evidence that cross-database consistency already exists.

A proposal to move authoritative storage or split its transaction/security model requires an accepted superseding ADR before code.
