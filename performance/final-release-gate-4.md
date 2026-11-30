# Final release gate 4 — performance/UI stabilization

Scope frozen; no new business features. Updated the existing owner and personal/guest pages on the same draft release branch. No main-branch merge or production deployment.

## Changes
- 40 rows or cards per visible list, with first/previous/next/last navigation and full matching counts. 25 table call sites in each HTML use lazy row mappers. Two reference card lists also use bounded rendering.
- Search still evaluates the entire filtered source, and explicit printing expands the selected report/list to all matching records; CSV export is unchanged.
- Replace nested membership scans for dedicated-car readiness, stock compatibility and asset-detail work/part linkage with sets.
- Avoid unchanged central report text writes; improve pager controls, focus, mobile wrapping and reduced-motion handling. Preserve existing routes and design language.
- All five scripts in each HTML parse, CSP SHA-256 hashes matched, staged offline cache versions 59/54.

## Evidence
Actual paging module: eight JS assertions on 50,000 synthetic records (first/last, search, empty, full print, clamp, fallback and bounded mapper). Actual table code extracted from each updated HTML: five assertions per page (40 rows mapped on first page, count/pager, last page, search, all rows on explicit print). For an unfiltered lazy table, 40 row mappings instead of 50,000 (99.92% fewer row mappings); this is a render workload metric, not measured RAM or a device speedup.

## Still blocks stable release
The phone/browser and IndexedDB integration have not been measured here. Full local snapshots are still materialized in memory and search may map every row; printing huge reports intentionally builds a full document. The native transport and vault bridge are staged but existing UI mutations are not completely wired to them, and owner MFA, real staff authorization/concurrency tests, independently stored verified backup and cutover remain pending. Do not merge or activate production V2 until these gates pass. No additional design rebuild is required before field testing.