# A1 legacy backfill, reconciliation, shadow comparison and read switch

Implementation: `apps/host/lib/src/references/content_ref_backfill.dart` (+ `ReferenceUpgradeModule` wired
into the default host after `moments`). Tests: `apps/host/test/content_ref_backfill_test.dart` (`BF`),
`apps/host/test/content_references_test.dart` (`CR`).

## Upgrade registrations (B1 `StorageUpgrader`, append-only, per-source)

| Upgrade name | Source table / key | Ref kind | Notes |
|---|---|---|---|
| `content_refs.message` | `messages.message_id` | `message` (`slot=attachment`) | Decrypts body; excludes recalled (row or body), flash, messages without `attachmentId`, and rows whose attachment is missing or no longer owned by the sender in the same conversation. Cursor = message id. |
| `content_refs.group_file` | `group_files.id` | `group_file` (`slot=content`) | Requires attachment owned by uploader, bound to the group, permitted file kind. |
| `content_refs.group_album` | `group_album_items.id` | `group_album` (`slot=content`) | Requires attachment owned by uploader, bound to the group, raster image ≤ 8 MiB. |
| `content_refs.moment` | `moments.id` | `moment` (`slot=content`) | Only rows with `attachment_id`; requires AI-author-owned raster copy. `sourceSeq = moments.seq`. |
| `content_refs.generated_image` | `image_generations.id` | `generated_image` (`slot=content`) | Only `status='completed'` with an owner raster attachment; in-flight/failed generations excluded. |
| `content_refs.agent_artifact` | `attachments.id` | `agent_artifact` (`slot=content`) | `owner_files` has a composite PK, so the batch walks attachments and indexes every `owner_files` row bound to that attachment (`sourceId = attachment_id`, `scopeId = owner_id`). |

All use `fromVersion: 1`, `toVersion: 2`, `batchSize: 100`. Each batch inserts missing references only
(`ON CONFLICT(source_kind, source_id, slot) DO NOTHING`; existing rows are checked first), so:

- re-running a batch/backfill is idempotent (no duplicates, no cursor regression);
- newer revisions (slot replacement), `revoked`, `deleted` and `superseded` rows are never overwritten or
  resurrected;
- rows with dangling/orphaned attachments or unreadable evidence are excluded rather than indexed active.

## Reconciliation (`inventory` / `reconcile`)

Per source kind: `scanned`, `eligible`, `excluded = scanned - eligible - unverified`, `unverified`
(undecryptable message bodies), `activeRefs`, `missing` (eligible without matching active ref), `danglingRefs`
(active refs whose source/attachment/scope/seq no longer match live evidence). `reconciled` requires
`missing == 0 && danglingRefs == 0 && activeRefs == eligible`.

Verification (`BackfillEvidence`, required to pass before cutover) sets:
`effectiveRows = activeRefs - danglingRefs`, `observedRows = eligible`,
`orphanCount = missing + danglingRefs`, `referencesOk = missing == 0 && danglingRefs == 0`,
`queryPlan` from `EXPLAIN QUERY PLAN SELECT ... FROM content_refs WHERE attachment_id = ? AND state = ?`,
and a SHA-256 `sampleDigest` over all reference rows of that source (stable order).

Measured in `BF legacy rows backfill, reconcile, shadow compare and cut over`: six eligible references
(`message` 2 incl. B–C direct, `group_file` 1, `group_album` 1, `moment` 1, `generated_image` 1,
`agent_artifact` 1), three excluded message rows (recalled, flash, dangling attachment), one excluded
`generating` generation; `reconciled=true`; all six upgrade states verified then cut over (`readVersion=2`,
`writerEnabled=true`).

## Shadow comparison

`shadowCompare({principals, maxRefs, includeOutsider})`:

- Principals default to up to 12 active accounts plus a synthetic outsider (`shadow-outsider-probe`) so both
  authorized and unauthorized groups are compared.
- For each sampled `content_refs` row and principal it evaluates the unified decision (`decide`) and the
  previous per-source decision (`legacyDecideSource`: same membership/history/floor/recall/flash/moment/
  uploader rules, ignoring the index).
- Active references must agree on visible/invisible and on the resolved attachment. A non-active reference
  that only the legacy path allows is counted as `narrowedByRevocation`; any other disagreement is a
  mismatch and blocks cutover.
- `BF shadow comparison rejects tampered references and blocks cutover` plants a reference whose
  `attachment_id` differs from the message body slot; both `alice` and `bob` are reported as mismatches and
  `runAndCutover()` returns `cutover: false`.

## Cutover and startup

`runAndCutover()`: `registerAll` → `backfill` → `verifyAll` → `reconcile` → (if verified) `shadowCompare` →
`cutover` for all six definitions. Any verification failure or shadow mismatch returns `cutover: false`
without changing read versions; readers stay on the indexed decision (unproven rows remain hidden).
`ReferenceUpgradeModule.start()` runs this flow at default-host startup and swallows errors so a failure
never blocks the host or reopens weaker reads; cutover is recorded only on success. Re-running on an already
cut-over database is a no-op for backfill/verify and idempotent for cutover.

## Rollback

`rollback()` calls B1 `StorageUpgrader.rollback` for every active cutover: `read_version` returns to `1`,
`writer_enabled=0`, `status='rolled_back'`; reference rows, revocations, deletions, cursors and evidence are
retained. The resolver treats "every registered `content_refs.*` upgrade rolled back" as legacy mode:

- source-scoped reads (message bytes, group file/album bytes, moment images, generated images, agent files)
  fall back to the previous per-source authorization for unindexed rows;
- attachment list, file search and export pass no visibility filter and return to their old queries;
- explicit `revoked`/`deleted` rows in the index still deny (revocations survive rollback);
- the retired raw-detail route (`GET /attachments/{id}`) never falls back and still answers 404 without a
  visible reference.

`BF rollback restores legacy reads for unindexed rows without reviving撤权` verifies this path end to end;
`CR read switch: pre-cutover legacy mode keeps authorized reads and revocations` verifies that pending
upgrades do not fall back and that rollback/cut-over transitions follow the recorded state.

## Operational notes / limits

- Startup shadow comparison is bounded; a mismatch found in a wider manual `reconcile`/`shadowCompare` run
  can be followed by `rollback()` to restore the legacy reads immediately.
- `content_refs.agent_artifact` walks attachments rather than `owner_files` because B1 requires a
  single-column primary key; verification still counts `owner_files` rows as the authoritative source.
- Departure removes attachments directly (existing behaviour); references to removed objects resolve 404 via
  live evidence and show up as `eligible` changes on the next reconciliation. Physical cleanup is A4.
