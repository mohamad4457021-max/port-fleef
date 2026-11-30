# Disaster recovery rehearsal — 2026-11-30

Status: operational data restore rehearsal PASS; full independent disaster recovery and production cutover NOT approved.

## Evidence
- Owner device: V2 readiness page reported exact local/central parity at revision 7; encrypted backup verification reported success without data changes.
- Live database rehearsal used a bounded transaction, activated native workspace only within that transaction, fetched the actual native backup manifest and every page, reconstructed 20 exported sections in isolated temporary tables with original column types, identity definitions, checks and indexes, and compared each entire row set for equality.
- Five additional source tables were copied separately (legacy workspace, projection status, owner mapping, V1 state, archive). A minimal identity-reference table contained only existing auth IDs; credentials were not copied or tested.
- Reconstructed and validated 36 foreign keys against the temporary tables; repaired and tested two temporary identity sequences; verified the archived V1 snapshot at revision 7. The rehearsal was explicitly rolled back and verified that native workspace was absent and V1 snapshot/revision unchanged.
- Current dataset is sparse (no operational asset records in baseline); this does not establish high-volume or real user recovery.

## Remaining mandatory gates
1. Save a full independent encrypted server backup (roles, schema, data, auth and legacy archive), using the official CLI procedure if hosted backups are unavailable. Never commit SQL dumps, password hashes, MFA secrets or credentials to GitHub. The existing phone backup is not a full server backup.
2. Restore the full backup to an isolated local Supabase instance or separately authorized test project, not production. Verify accounts, owner MFA, staff access, RLS and server configuration, sequence continuation and real sign-in; regenerate/reconfigure project-specific secrets as required. See https://supabase.com/docs/guides/platform/migrating-within-supabase/backup-restore .
3. Perform an actual integrated owner/staff pilot with synthetic data, independent sessions, offline/reconnect and old-client retirement. Verify native backup export after activation and central write/read behavior before promoting.
4. Only then merge and deploy the reviewed candidate and activate V2 as the sole central operational writer. No irreversible production activation before the gates pass.

No production deployment, data change or paid branch created.
