---
name: Design / ADR proposal
about: Discuss a change to an architectural boundary before a code PR
title: '[Design] '
---

Thank you for helping shape SQL agent memory. Please read [Design principles](https://github.com/mssql-connectors/mssql-agent-memory/blob/main/docs/DESIGN-PRINCIPLES.md) and [external issue triage](https://github.com/mssql-connectors/mssql-agent-memory/blob/main/docs/EXTERNAL-ISSUE-TRIAGE.md). Design-conflict issues remain open for discussion; a proposal is not approval to change a boundary.

Do not include credentials, connection strings, access tokens, private tenant data or memory content. Use synthetic examples. Report suspected exposure privately to a known maintainer rather than in this issue.

## Context

What problem or use case are you trying to solve? Describe the current behavior and affected users with sanitized examples.

## Proposal

What should change? Identify the principle(s) and ADR(s) this proposal would supersede, or explain why it stays within them. Discuss the proposal before opening an implementation PR.

## Alternatives

Which supported approaches or workarounds have you considered? What are their tradeoffs? If none works, explain the gap.

## Impact on principles

Explain SQL-native placement/transactions, tenant/user RLS, the Python driver, secret handling, scoped foreign-key integrity, and hybrid retrieval impacts as applicable. State explicitly when there is no impact.

## Compatibility and evidence

Describe API/schema changes, migration/rollback, cross-language compatibility, security/privacy and expected performance effects. Suggest validation and acceptance criteria. Breaking schema/API, secrets, identity changes and publishing require an explicit owner decision.

## Requested decision

Accept via a new/superseding ADR, decline by-design with a supported alternative, or defer pending specific evidence? The maintainer records the decision; please do not assume acceptance from a label or an automated response.
