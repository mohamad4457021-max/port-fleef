# Final-release gate 1 — native V2, migration and synchronization

**Staged, not deployed.** Do not publish the draft branch as the final release.

- Native cutover locks the current legacy revision, verifies all 12 ordered arrays against V2 and a SHA-256 digest, verifies no outstanding independent V2 prototype data, stores a checkpoint and freezes legacy writes/rebuilds. The checkpoint is not an independent external backup.
- Native change feed emits affected records at the same transaction revision, with immutable rows and paginated reads. Owner RPC grants remain disabled.
- Native sync module persists a command before transport, retries the exact operation after ambiguous failure, applies the full incremental pull atomically, checks manifest counts, and rejects stale heads. No automatic rebase/overwrite.
- The vault bridge verifies local hash, revision and exact records before migration, preserves the prior local backup, rejects pending V1 operations, and persists native pending commands. It is an adapter for the row vault, not a complete integration of the existing owner forms.

Verification: 12 real SQL assertions in a rolled-back populated checkpoint test, 10 JS native sync assertions and 8 JS bridge assertions with mocked HTTP/vault/digest. Previous operational SQL regression suite: 62 checks. No real handset or authenticated client test in this round.

Release blockers for this gate: wire all existing owner actions (including bulk imports) to explicit native commands; use the native transport and vault bridge in actual owner login and synchronization lifecycle; ensure old client data is fully synchronized or exported before cutover; integrate existing archives and recovery; run actual owner/staff authentication and independent concurrent session tests. Do not activate against currently published V1 clients. Old V1 checkpoint is retained for recovery; never flip the mode back after native writes without a reconciled restore. No additional features are requested.
