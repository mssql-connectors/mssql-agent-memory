# ADR 0004: Do not store secrets as memory; redact writes

Status: Accepted baseline (design requirement; implementation coverage is limited).
Date: 2026-12-13.
Principle: [P4](../DESIGN-PRINCIPLES.md).

## Context and evidence

[Design sections 2 and 4](../SQL-Agent-Memory-Design.md) require redaction before embedding/storage, including raw turns. Section 9's in-database model-call sketch discusses credentials as a tradeoff, not an implemented memory-secret facility.

[Python `upsert_memory` and `append_turns`](../../python/azure-sql-agent-memory/src/azure_sql_agent_memory/client.py) sanitize content before embedding/storage and redact supported metadata. [.NET write paths](../../dotnet/Azure.Sql.AgentMemory/SqlMemoryClient.cs) do the corresponding work. The [Python scanner](../../python/azure-sql-agent-memory/src/azure_sql_agent_memory/redaction.py) and [.NET scanner](../../dotnet/Azure.Sql.AgentMemory/SecretRedactor.cs) recognize assignments, bearer tokens, selected API-key formats and sensitive structured keys.

## Decision

Memory is not a token/secret store. Do not intentionally persist credentials in memories, turns or metadata. Redaction must precede embedding and persistence on supported writes; new write paths must preserve that order. Use an external secret manager or runtime identity mechanism; memory may contain a nonsecret description/reference only when it reveals no credential.

## Limits and consequences

Current scanners are baseline detectors, not comprehensive DLP: arbitrary secrets, every format in the design sketch, and raw SQL writes are not guaranteed covered. They emit `[REDACTED]`; the design's `[REDACTED-SECRET]` and `sys:secret` behavior is not implemented here. Scope identifiers/model names are identifiers, not secret-bearing payload fields. Keep credentials out of them too. A custom redactor must not weaken the contract.

Scanner misses are bugs/hardening opportunities, not by-design permission to retain tokens. Use synthetic placeholders in reports; never repeat a reported secret into comments, Discord or evidence. Suspected exposure is an owner hard stop and belongs in a private security channel. Proposals to bypass redaction or persist credentials need an explicit security decision and accepted superseding ADR; this record does not authorize such a change.
