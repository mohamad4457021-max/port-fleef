# Final release gate 3 — test report (2026-11-30)

Actual PostgreSQL rollback-only regressions rerun: 34 original + 28 additional operational assertions passed; separately 12 cutover and 27 backup/recovery assertions passed. The latter recovery tests restore typed scratch tables, not a live service.

Mixed native pressure fixture: 10 business rows per group (three assets, staff, part, pending request, dedicated assignment, crane shift, fuel receipt and oil record). The fixture directly seeds typed rows in an isolated rollback transaction, then enables the test native workspace. It is not a migration of a >2 MiB legacy snapshot.

| Metric | 25,000 business rows | 50,000 business rows |
|---|---:|---:|
| Sum of uncompressed JSONB payload text bytes | 3,583,967 | 7,188,967 |
| Seed (ms) | 1405.61 | 2902.74 |
| Dashboard (ms) | 61.86 | 130.79 |
| 250-row page (ms) | 2.19 | 2.11 |
| Fuel command, 2 affected rows (ms) | 10.90 | 14.03 |
| Same-revision sequential 50 attempts (ms) | 8.02 | 7.73 |
| Rebase remaining 49 sequential attempts (ms) | 33.48 | 35.69 |

Both sizes: one accepted and 49 stale-revision rejections, followed by 49 explicitly rebased successful commands; 51 receipts (50 requests and one fuel issue), 52 changed rows, exact meter, fuel and financial balances; legacy revision unchanged. SQL time is measured within a transaction and excludes API latency, commit durability, browser rendering and device performance.

Actual native-sync module exercised with simulated API and CAS stores: seven scenarios passed (50 overlapping simulated clients, offline before send, lost response and simulated restart, interruption during pull, exact retry, incomplete feed refusal, stale pending preservation). One accepted and 49 preserved conflicts, not 50 simultaneous successful writes. No real multi-session database/network or physical phone test.

Release blockers remain: integrate native commands with all actual UI actions, verify real IndexedDB and authenticated owner/staff sessions, actual multi-session contention/reconnect, owner MFA enrollment, independently saved and verified external backup, and safe cutover. Production V1 stays active; no rollout. Do not treat these assertions as certification or full end-to-end approval.