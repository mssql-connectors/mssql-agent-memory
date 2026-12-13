# ADR 0006: Keep vector and full-text retrieval together in SQL

Status: Accepted baseline (exact hybrid path plus optional version-gated DiskANN).
Date: 2026-12-13.
Principle: [P6](../DESIGN-PRINCIPLES.md).

## Context and evidence

[Design sections 6 and 7](../SQL-Agent-Memory-Design.md) combine native vector and full-text ranks with reciprocal rank fusion (RRF). [`search`](../../sql/002_operations.sql) builds vector candidates using exact `VECTOR_DISTANCE` or approximate `VECTOR_SEARCH`, obtains lexical candidates with `FREETEXTTABLE`, and fuses ranks in SQL with scope/model/filter constraints.

[Schema setup](../../sql/001_schema.sql) installs full-text indexes. [DiskANN setup](../../sql/003_diskann.sql) is an optional step requiring at least 100 visible vectors and an index version of at least 3; it removes only a newly created incompatible index and reports an error. Approximate search rejects an unverified index.

## Decision

Preserve SQL-native hybrid retrieval: DiskANN plus full-text where supported, and exact-vector plus full-text for bootstrap or compatible targets without usable ANN. Neither vector-only retrieval nor an external search service silently replaces the core hybrid contract.

## Alternatives and consequences

Use exact hybrid search until compatible DiskANN is available; tune candidates, filters, ranking and indexes with measured recall/latency evidence. Do not enable stale/read-only index behavior as an unnoticed workaround. Full-text population is asynchronous; a vector-only successful result is not proof the lexical side is healthy. See [live validation guidance](../../validation/LIVE_SQL.md).

The current store uses 1536-dimensional vectors and model identity filtering. Additional embedding providers are welcome within that contract; dimension/schema changes require compatibility planning. Changing the hybrid/SQL boundary requires an accepted superseding ADR, while ordinary safe performance tuning does not.
