# ADR 0005: Enforce relationships and ownership with SQL foreign keys

Status: Accepted baseline (records executable schema v2).
Date: 2026-12-13.
Principle: [P5](../DESIGN-PRINCIPLES.md).

## Context and evidence

[Design sections 1 and 5](../SQL-Agent-Memory-Design.md) require real references rather than JSON conventions. The section 5 notes identify the executable schema as canonical and explicitly reject an SDK-only FK fallback.

[`sql/001_schema.sql`](../../sql/001_schema.sql) declares six composite FKs to `(id, tenant_id, user_id)` candidate keys:

| Relationship | Constraint |
| --- | --- |
| Memory source to memory and turn | `FK_source_memory`, `FK_source_turn` |
| Conflict endpoints | `FK_conflict_left`, `FK_conflict_right` |
| Superseded-by memory | `FK_memory_superseded` |
| Tag to memory | `FK_tag_memory` |

[`validate_topology`](../../sql/002_operations.sql) verifies enabled, trusted FKs, column order, unique referenced indexes and NO ACTION behavior. [`upsert_memory` and `cleanup_expired`](../../sql/002_operations.sql) maintain dependent rows in transactions.

## Decision

SQL must reject missing or cross-tenant/cross-user endpoints, including writes that bypass SDK checks. Do not replace FKs with application-only existence checks, JSON lists or best-effort background repair. Keep surrogate primary keys for index compatibility and separate scoped candidate keys for relational ownership.

## Alternatives and consequences

Insert referenced turns first within the authorized scope; use the supported cleanup path to remove dependent links before parents. API source UUID arrays are projections of relational storage, not a second authoritative link representation. FKs enforce endpoint existence/ownership; they do not prove a conflict is semantically valid, restrict both endpoints to kind `fact`, or detect arbitrary supersession cycles. Do not overstate those guarantees.

Schema or cleanup changes must preserve integrity and demonstrate transaction behavior. Changing this invariant requires an accepted superseding ADR; breaking migrations additionally require owner approval.
