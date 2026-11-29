# V2 owner delta synchronization — staged release notes

The owner page uses a revision manifest for regular checks, 250-row revision-pinned pages on cache miss, and a durable pending delta stored in the encrypted local vault before upload. Owner full snapshot upload is not exposed by this staged client. Personal workspaces retain their separate existing save path; explicit backup operations still use the compatibility API.

## Verification (2026-11-29)
- Actual owner synchronization code extracted and executed with mock network/vault: 9 checks passed, including unchanged revision polling, paged baseline, durable before send, lost acknowledgement, later local edit, offline/reconnect, V1 write block, conflict retention.
- Staged SQL endpoint definitions created in a rolled-back transaction; anonymous and authenticated grants denied until a supervised activation.
- Isolated temporary row-storage proof: 25,000 rows (4,477,788 payload bytes), 50,000 rows (8,977,788 payload bytes); indexed single-row edit and 250-row page, retry idempotency, revision conflict and changed-payload operation-ID rejection passed.
- Device performance panel records actual timings and delta payload bytes when the staged client is run. No handset benchmark has been performed.

## Release blockers
The production authority is still V1. The proposed delta endpoint currently calls the existing guarded snapshot RPC, so its 2 MiB JSON ceiling remains. The temporary row-storage proof is not a production schema and does not replace the six sections' business guards.

Before eliminating the ceiling, implement per-record authoritative transactions with typed column updates, cross-section validation, immutable operation receipts, consistent revision-pinned read views, and per-record encrypted storage/migration on devices. Replace compatibility-snapshot-dependent reporting, staff requests and archives with native row-based implementations. Verify stock balances, bookings, oil/fuel histories, audit immutability, permission isolation and rollback under independent concurrent database sessions. No automatic split of a business operation or fallback to a full owner upload.

Deploy first to an isolated environment; verify real browser/device login, owner MFA, encrypted migration and reconnect; then authorize owner-only RPC grants, enable V2 and publish the staged client with an independent backup and rollback plan. Do not publish the branch against the current production backend without activation.
