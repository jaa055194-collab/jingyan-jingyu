# R3/A1 evidence index — source references, unified visibility, and backfill

A1 implements the R3 batch-1 attachment reference model (plan line 117; `鲸言鲸语-R3-实施排单-2026-12-16.md` §4 A1):
a stable reference index for every content source, one unified visibility decision shared by lists, counts,
search, preview, export and AI references, tightened legacy detail reads (404 without evidence), legacy
backfill with reconciliation and shadow comparison, and a read-switch rollback.

Base: `main@bc441aab` (B1 merged as PR #422 / #423; D0 as PR #425).

| File | Contents |
|---|---|
| `reference-model.md` | Migration 1312 `content_refs`, `refId` derivation, states, transactional write maintenance for all six sources, and the unified decision matrix. |
| `overreach-matrix.md` | Acceptance matrix for B–C private chats, groups without A, pre-join, ex-member uploader/non-uploader, flash/recall/delete/pending, plus count/search/preview/export/AI consistency. |
| `backfill-rollback.md` | Six B1 `storage_upgrades` registrations, bounded idempotent backfill, per-source reconciliation counters, authorized/unauthorized shadow comparison, cutover gate, rollback and startup module. |
| `traceability.md` | Requirement → implementation → test/evidence matrix and explicit gaps handed to later units. |

## Delivery (three stacked PRs, merge in order through dsh)

1. **PR 1 — reference model and unified decision**: migration 1312, `ContentReferenceService`, transactional
   reference writes for messages, group files, group albums, moments, generated images and agent artifacts,
   resolver wiring in `composeConversation` / models / agent, and attachment-service read enforcement.
   Tests: `content_references_test.dart`.
2. **PR 2 — read surfaces and overreach matrix**: HTTP enforcement for message attachment bytes, retired raw
   attachment detail/list/search, export domain filtering and delivery-time recheck, AI image-reference path,
   plus the HTTP overreach matrix. Tests: `content_visibility_http_test.dart`.
3. **PR 3 — backfill, reconciliation, shadow compare and rollback**: `ContentRefBackfillService`,
   `ReferenceUpgradeModule` startup wiring, and the backfill/idempotency/rollback/shadow tests.
   Tests: `content_ref_backfill_test.dart`.

## How to verify

```powershell
cd apps/host
dart analyze --fatal-infos
dart test -r expanded `
  test/content_references_test.dart `
  test/content_visibility_http_test.dart `
  test/content_ref_backfill_test.dart
# affected existing suites
dart test -r compact `
  test/attachments_test.dart test/attachments_list_test.dart `
  test/attachment_message_test.dart test/message_attachment_content_test.dart `
  test/message_recall_test.dart test/message_edit_test.dart `
  test/group_files_test.dart test/group_album_test.dart `
  test/moments_service_test.dart test/moments_routes_test.dart `
  test/favorites_test.dart test/agent_owner_files_test.dart `
  test/image_generation_routes_test.dart test/attachment_export_import_test.dart `
  test/owner_data_export_test.dart test/default_assembly_order_test.dart `
  test/host_models_assembly_test.dart test/b1_upgrade_test.dart `
  test/b1_durable_task_test.dart test/models_composition_test.dart
```

## Verification record

- `cd apps/host && dart analyze --fatal-infos` — **No issues found** (whole `apps/host`, including tests).
- New A1 tests (`content_references_test.dart`, `content_visibility_http_test.dart`,
  `content_ref_backfill_test.dart`) — **20 passed** (11 reference model/decision, 3 HTTP matrix,
  6 backfill/rollback/shadow/startup).
- Existing affected suites (23 files: attachments, attachment message/content, recall, edit, group files/album,
  moments service/routes, favorites, agent owner files, image generation routes, attachment export/import,
  owner data export, default assembly order, host models assembly, B1 upgrade/durable tasks, models
  composition, host, composition split) — **all passed** (run locally on 2026-12-17; rerun commands above).
- No UI changed; no screenshots required for A1.

## Scope and known limits

- A1 adds **no UI**; there are no before/after screenshots. The retired raw-detail path is a server-side
  tightening and the existing clients keep using source-scoped routes.
- `VisibleContent.openContent` stays `unsupported_capability`; bounded byte streaming by `refId` is A2.
- `ref.revision` is a reference-local revision (slot/state changes); content version is the immutable `1`
  until A2 introduces versioned content objects.
- Flash photos are never indexed and stay on the dedicated one-time open/consume path; message search hides
  flash and recalled hits, file search hides objects without a visible reference, and the raw-detail route
  never serves flash.
- Message sync, reactions, pins and message favorites remain message-level surfaces (their existing
  membership/history/recall/floor checks are unchanged); they are not content-reference surfaces.
- Import remains E1 scope: messages restored by `SqliteImportSink` are not re-indexed by A1; imported
  attachments stay hidden by the unified decision until the importer/exporter carries references (E1).
- Departure cleanup deletes attachments directly; references then resolve 404 through live evidence joins.
  Physical cleanup/expiry/quota is A4.
- Diary illustrations and other non-listed generated-image consumers are outside A1's six source kinds.
- Shadow comparison at startup is bounded (first 12 active accounts + one synthetic outsider, first 300
  references); explicit reconciliation can pass wider bounds.
