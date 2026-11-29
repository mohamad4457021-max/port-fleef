# V2 primary-write pilot and rollback

The deployed default remains **v1**. The owner PWA already reads the reconciled V2 snapshot; the existing public save RPC selects the private write mode under the central row lock. No client-supplied mode is trusted.

- v1: write legacy snapshot, project V2 and run central validators atomically.
- v2 pilot: reconstruct and verify the previous V2 snapshot, prepare the next relational revision first, then mirror it into V1 inside the same transaction. The V1 projection trigger verifies the prepared revision instead of applying it twice. A legacy direct V1 update without the prepared revision fails. Independent V2 ledgers remain fenced.
- A rejected transaction rolls back both stores, archive changes and commit log. Exact immediate retries return the same committed revision.
- The private authority switch locks the source, requires an exact expected revision and a reconciled snapshot, checkpoints the current snapshot in the protected archive, and records the transition. Returning to v1 uses the latest mirrored V2 revision, never an older snapshot. Both modes still depend on the compatibility row for locking and metadata.

## Release gates
Do not activate v2 on the live workspace until employee writers have been migrated and tested with real sessions, independent backup/restore has been verified, a representative workload and mobile PWA have passed, and the auth/security review is complete. No direct client access to the authority switch, private delta writer or relational tables. The current private switch refuses v2 if enabled staff or independent API workspaces exist; future staff activation during a v2 pilot needs a dedicated guard or migrated path.

## Rollback-only rehearsals
036 installs the pilot and 037 exercises both modes, rejects direct V1 writes, retries and stale revisions, verifies full-rebuild fallback, rejects a regressed meter, checks reconciliation and transitions back to v1 at the latest committed revision. 029 and 031 also passed with a temporary v2 authority switch inside their rollback subtransactions. No synthetic business records or mode changes persist.

This is not an independent offsite backup, complete staff migration, or final retirement of V1.
