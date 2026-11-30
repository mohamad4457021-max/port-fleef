# Native V2: staged transaction engine

The existing typed V2 tables become the candidate authoritative data store. The staged native workspace keeps an independent revision and migration checkpoint; operational commands write affected typed rows and immutable receipts atomically, with no whole-snapshot upload, validation or mirror update. Legacy snapshot writes and compatibility projection reads are rejected while native mode is enabled. No production activation is included.

## Implemented
- Fuel receipt/issue, stock receipt/issue, oil change, crane shift, dedicated assignment start/end, service request create/approve/dispatch/return/reject.
- Explicit argument allowlists, server-derived inventory cost, cumulative historical fuel balance, stock balance, meter monotonicity, crane shift and booking checks, owner-only public wrapper, stable operation ID and payload, revision lock, immutable activity receipts.
- Native revision manifest, cursor pagination (250), activity journal, cost report, oil schedule and dashboard report independent of the legacy revision.

## Verification
Executed the two staged SQL files and the regression body inside a single rollback transaction on the existing database (baseline revision 7; empty business tables). 34 checks passed, including 12 successful operations, exact retry after 11 later commits, invalid commands, stale revisions/pages, blocked legacy write/read, owner core check, and report totals (fuel balance 80, stock quantity 7 / value 70, direct recorded costs 90). Receipt mutation initially returned SQLSTATE 42501; the test expectation was corrected and the full suite passed. Both new tables have RLS and no direct anon/authenticated privileges. Test uses administrative SQL, not real client authentication. Verified rollback: revision 7, V1 authority, V2 projection ready, 0 mismatches, no new native objects persisted.

## Release blockers
- Complete master-data CRUD (assets/staff/parts), maintenance/plans, deletion and accounting reversal semantics, import and recovery, request rejection and further edge cases.
- Port employee permissions, request rate limit and operation attribution from the existing staff flow. Test authenticated owner/staff sessions and access revocation; never expose private core functions. Staff writes remain disabled in this candidate.
- Complete native activation guard (verified checkpoint and old clients stopped), prevent administrative legacy rebuilds and direct stale mirror reads, and migrate every reader before enabling. A rollback after native commits must reconstruct and validate a new compatibility checkpoint; toggling a flag is not sufficient.
- Replace snapshot-based backup and archive with consistent native export and validated restore, and migrate encrypted device storage from the whole-vault format to per-record storage and a durable command outbox. Existing 2 MiB compatibility ceiling remains in production; the new commands have a 64 KiB per-command bound, not an aggregate snapshot ceiling.
- Integrate UI and test independent concurrent sessions, offline retry, full six-section regression and actual phone performance. No claim of production capacity or release approval based on these tests.
