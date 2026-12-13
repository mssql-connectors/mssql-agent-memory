## Summary and scope

What changes, why, and what is explicitly excluded? Link the issue/deliverable.

## Risk tier

- [ ] GREEN: low-risk change with relevant verification complete
- [ ] YELLOW: bounded change; unresolved validation/setup is listed below
- [ ] RED: breaking/unsafe change; required gates remain unmet

Rationale and compatibility/rollback implications:

## Evidence packet

| Exact command / inspection | Exit code | Result, counts and skips |
| --- | --- | --- |
| | | |

Base/head commit, environment, SQL/schema/index versions where relevant:

### Failures and unverified items

List missing credentials, denied commands, skipped live tests, external services
and pending setup explicitly. No process started means no exit code, not success.
Historical evidence must name the revision it covers. Never include secrets.

## Checklist

- [ ] Scope is limited to this deliverable; docs match actual APIs
- [ ] Python uses mssql-python==1.19.0 only; no pymssql/pyodbc
- [ ] Storage/API parity, RLS, redaction and TTL considered, or not applicable explained
- [ ] Focused checks reported with failures/skips, not just passing totals
- [ ] No secrets, generated packages, publication or merge actions
- [ ] Independent PilotSwarm review requested; findings tracked
- [ ] Explicit owner approval pending before integration
- [ ] Ready for review, or coordinator named to flip a tool-created draft

Coordinator / ready-state handoff:
