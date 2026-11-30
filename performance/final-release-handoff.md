# Consolidated stable-release handoff — 2026-11-30

**Status: integrated development candidate, not production deployment or final acceptance.** Preserve the published V1 app until the remaining safety and field gates pass. No new operational features.

## Delivered
- Existing owner forms (20 UI routes) and direct approval/rejection/deletion/plan actions route through native commands, a durable encrypted outbox, revision-pinned incremental pull and verified local migration. Owner snapshot mutation helper now rejects legacy writes. Existing separate personal/guest and staff permission routes remain scoped.
- Atomic registry CSV import for assets/staff, up to 3,000 records and 3 MiB server command, with a smaller client-side request threshold. One native revision/receipt; invalid rows roll back the entire batch.
- Owner-only pending resolution: immutable cancellation receipt prevents a delayed write; if operation already committed it is preserved. No automatic cancellation.
- Native portable encrypted backup export/verification via existing settings, owner identity checked on verification. Old full-snapshot restore is disabled for owner; native disaster recovery requires a controlled administrative procedure. Historic archive UI hidden until native history/recovery is connected.
- Owner cache 60. All five scripts parse; CSP hashes checked.

## Verification
27 command-mapping checks; 62 prior operational SQL checks rerun successfully after import change; actual rollback-only 3,000 staff import, atomic invalid batch rejection, exact retry, two-asset import; four cancellation invariants (cancel, retry, delayed submit blocked, committed record preserved); eight actual inline module tests with mocked transport/CAS (3,000-row paginated import, lost response, cancellation retry, preserve committed). Corrected an SQL generation error and test evaluation-order error during development. No physical-phone or authenticated end-to-end test.

## One release gate, no endless feature work
1. Owner must enroll verified TOTP through a safe enrollment build (not by sharing secrets in chat). Latest live check: zero verified TOTP factors, zero AAL2 sessions; production remains V1 revision 7, no mismatch, native objects absent.
2. Build an isolated pilot or safe maintenance cutover with independent encrypted V1 export saved and verified by owner, all local pending edits reconciled, old clients stopped. Native backup verification does not substitute for restoration of the actual service: rehearse recovery including foreign keys, permissions, sequences, auth accounts separately and legacy archives. Current backup file/page and batch limits require large-data validation.
3. Apply staged scripts in reviewed order (native engine, reads, staff, cutover, backup, release gate, pending resolution), run ACL/advisors, verify TOTP and explicit cutover checkpoint; grant only reviewed public RPCs, do not grant private core. Test actual owner and staff sign-in, concurrent independent sessions, offline/reconnect, local IndexedDB, installation/cache, all six sections and accounting on handset. A field pilot may only use synthetic data until these pass. Existing native mode retains legacy checkpoint, not a reversible toggle. 
4. Promote only after verification. Do not merge PR 4 merely because syntax and mocked tests passed. The user's required MFA enrollment, external copy and actual pilot cannot be done by an administrative test in this chat.

No changes to production; no paid service introduced.