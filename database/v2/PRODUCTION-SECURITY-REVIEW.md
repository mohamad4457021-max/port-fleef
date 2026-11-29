# Production security review — 2026-11-29

## Verified baseline and changes
- Reviewed 35 application tables: RLS enabled; anonymous direct access denied; authenticated direct writes denied. Three public tables have explicitly scoped SELECT policies, remaining 32 deny direct access.
- 19 callable public SECURITY DEFINER RPCs reduced to 15 by revoking four legacy staff routes not referenced by either current PWA client. 12 dormant experimental V2 API RPCs and their schema access revoked; independent workspace count was zero. These functions remain available only for separately reviewed future deployments by administrators.
- Added current account eligibility (confirmed email, non-anonymous, not deleted or currently banned) to owner/personal RPCs, the three SELECT policies and staff permission helper. Authorization uses the database account state, not client-editable metadata. Owner remains eligible.
- Staff permission history and operation receipts are append-only at statement level. Client-supplied display audit is distinct.
- Owner and user PWA shared-data view clears previously shown details on explicit revocation before attempting navigation; partial permission call failure and offline events hide shared data. Old pending overview responses invalidated on offline. Current CSP script hashes verified; no service-role secret pattern was found in the two current HTML clients.

## Rehearsal
041 and 042 installed atomically after correcting two test assertions (identity column update and actual SQLSTATE for append-only guard). No-identity negative tests passed for direct scoped tables and owner/staff RPCs. Empty audit mutation statements denied. Client mock verified revocation, partial permission failure, allowed overview, offline response invalidation. Both PWA caches updated. Live source and projection stayed at revision 7, all twelve sections equal, original snapshot digest unchanged. No actual employee or device login performed in this review.

## Remaining gates (not waived)
- 15 public security-definer RPC warnings remain; each is an intentional authenticated API with scoped checks, but requires real-session integration tests. 32 RLS/no policy INFO notices are intentional deny-by-default tables. Leaked-password protection still disabled; no paid change made.
- Owner MFA/TOTP enrollment and server-side AAL enforcement need a recovery and real-device rehearsal; do not lock out the sole owner. No MFA activation claimed.
- Remembered refresh tokens and operational local snapshots remain in browser storage. CSP reduces script risk, but does not encrypt the local workspace or protect a compromised device. Do not use persistent login on shared devices. A future encrypted local storage design must preserve offline changes and prevent silent loss.
- Server-side session revocation / JWT lifetime, authenticated account lifecycle, dependency/browser tests and concurrency/abuse resistance remain to be validated. No external penetration-test certification.
- Independent production backup and isolated restore not yet performed. V1 remains active write authority until gates are verified.
- A cached old PWA calling retired administrative endpoints may need refresh. Closing a shared staff form when offline or revoked can discard an unsent draft; confirm whether a prior request was committed before re-entering it.
