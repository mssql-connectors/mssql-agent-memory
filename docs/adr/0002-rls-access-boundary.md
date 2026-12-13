# ADR 0002: Enforce tenant and user scope with RLS

Status: Accepted baseline (records the existing implementation).
Date: 2026-12-13.
Principle: [P2](../DESIGN-PRINCIPLES.md).

## Context and evidence

[Design sections 1, 2 and 10](../SQL-Agent-Memory-Design.md) distinguish engine-enforced isolation from application filters. Section 10 lists possible isolation modes; it is not proof that each has shipped.

[`scope_access` and `scope_policy`](../../sql/001_schema.sql) compare both tenant and user with BIN2 and length checks and install filter plus after-insert/update block predicates on six scoped tables. [`SqlExecutor._scope`](../../python/azure-sql-agent-memory/src/azure_sql_agent_memory/database.py) sets `agent_memory_tenant` and `agent_memory_user` on each operation. [`validate_topology`](../../sql/002_operations.sql) reports policy/predicate state, and [the client](../../python/azure-sql-agent-memory/src/azure_sql_agent_memory/client.py) requires RLS enabled.

## Decision

RLS, not SDK `WHERE` clauses alone, is the row-access boundary. Preserve tenant/user isolation on all memory read/write paths; do not add a filter-only bypass to fix performance or convenience requests.

## Trust boundary and alternatives

Session context is supplied by trusted application code; RLS does not authenticate an arbitrary caller-selected identity. Authenticate the caller, authorize its scope, keep database credentials away from untrusted clients, and separate deployment privileges from runtime access. A principal able to change context or policy is not constrained to a single authenticated end user merely by this SDK. The runtime role and its grants are defined at the end of [operations SQL](../../sql/002_operations.sql).

Separate tenant databases may add isolation. Authorized multi-scope workflows should operate through explicitly authorized scopes rather than disabling RLS or accepting arbitrary user-supplied scope values. Topology checks are diagnostics, not a security audit. Changing the boundary requires an accepted superseding ADR and explicit owner review of identity/security impact.
