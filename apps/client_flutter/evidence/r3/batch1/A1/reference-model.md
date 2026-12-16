# A1 reference model and unified visibility decision

## Schema (migration 1312)

`apps/host/lib/src/references/reference_migrations.dart` adds `content_refs`:

| Field | Meaning |
|---|---|
| `ref_id` | Stable, deterministic `ref_<24-byte-base64url-sha256>` derived from `(source_kind, source_id, slot)`; passes `validateId`. |
| `source_kind` | `message`, `group_file`, `group_album`, `moment`, `generated_image`, `agent_artifact`. |
| `source_id` | `message_id`; group file/album item id; moment id; generation id; attachment id for agent artifacts. |
| `slot` | `attachment` for messages; `content` for every other source. |
| `attachment_id` | Immutable content object (`attachments.id`). |
| `scope_id` | Conversation id for message/group sources; author/owner account id for moments, generated images and agent artifacts. |
| `source_seq` | Message seq; moment seq; null where the source has no sequence. |
| `revision` | Reference-local revision, `>= 1`; incremented when the slot's content or lifecycle state changes. Backfill never lowers it. |
| `state` | `active`, `pending`, `revoked`, `deleted`, `superseded`. Audience is never stored here. |
| `created_at` / `updated_at` | Source content time / last reference change. |

Constraints: `PRIMARY KEY(ref_id)`, `UNIQUE(source_kind, source_id, slot)`; indexes
`content_refs_attachment(attachment_id, state)`, `content_refs_scope(scope_id, source_kind, source_seq, ref_id)`,
`content_refs_state(state, source_kind)`.

## Transactional write maintenance

| Source | Write path | Behaviour |
|---|---|---|
| Message | `SqliteMessageStore.appendInTransaction` / `edit` / `recall` → `reindexMessageInTransaction` | The slot is the encrypted body's `attachmentId`. Append/edit upsert an `active` ref in the same tx; replacing the attachment bumps revision; removing it marks the ref `superseded`; recall marks it `revoked`; flash is never indexed. |
| Group file | `GroupFilesService.register` / `delete` | Registration inserts an active `group_file` ref in the tx; deletion marks it `deleted`. |
| Group album | `GroupAlbumService.register` / `delete` | Same with `group_album`. |
| Moment | `MomentService.publishGeneratedInTransaction`; deletion by direct row removal | Generated moments index the AI-owned image copy in the publish tx; source removal makes live evidence fail (and explicit revocation marks `deleted`). |
| Generated image | `ImageGenerationService` completion tx | A completed generation indexes its owner image as `generated_image` (`status='completed'` + attachment required); in-flight generations are not indexed. |
| Agent artifact | `AgentOwnerFileService.save` | The `owner_files` row and its `agent_artifact` ref commit in one tx; deleting an attachment marks every ref to it `deleted`. |
| All | `AttachmentService.deleteAttachment` | Deletes the row and marks every still-live reference `deleted` in the same tx, so deletion/revocation always wins and backfill cannot resurrect it. |

## Unified decision (`ContentReferenceService`)

Every read re-evaluates live evidence inside one transaction. Nothing in `content_refs` caches audience.

| Source | Required evidence |
|---|---|
| Message | Current conversation membership + history floor (`firstVisibleSeq`); message row exists, not recalled, not flash; body slot still points at the referenced attachment; attachment is owned by the message sender and bound to the same conversation. |
| Group file | Current active group member (human or AI with active human operator; never a direct conversation); joined-at floor when `history_visibility='joined'`; source row exists; uploader owns the attachment and it is bound to the group; attachment kind in {file,text,video,live2d}. |
| Group album | Same group membership/floor/source checks; uploader owns the attachment in the group; raster image, `<= 8 MiB`. |
| Moment | Active viewer; live moment visibility (`self`/`friends`/`all`, either-direction block, friendship) via `MomentService.visibleMomentInTransaction`; `moments.attachment_id` matches; author owns the AI copy and it is a raster image. |
| Generated image | Generation exists, `status='completed'`, `attachment_id` matches; principal is the owner; attachment is an owner raster image. |
| Agent artifact | `owner_files(owner_id, attachment_id)` exists for the principal; attachment owner equals the principal. |

A non-`active` reference is always denied (`state:<state>`). Missing evidence is a uniform `notFound`; the
decision carries a private-content-free reason code (`no_ref`, `not_member`, `before_history`, `recalled`,
`flash`, `slot_changed`, `source_grant`, `state:revoked`, `content_missing`, ...) used only by reconciliation
and shadow comparison.

### Read modes and rollback

- No `content_refs.*` upgrade registered, or any registered upgrade not rolled back → **unified**: only
  references proven by the index resolve. Unbackfilled legacy rows stay hidden rather than falling back to
  weaker checks (R3 §一: "未能证明可见的记录暂不展示").
- Every registered upgrade explicitly rolled back (`ContentRefBackfillService.rollback`) → **legacy**:
  source-scoped reads, attachment list/search and export fall back to the previous per-source authorization
  for unindexed rows; recorded revocations/deletions still win.
- The retired raw-detail route (`resolveAttachment`) never falls back: it always requires at least one
  currently visible active reference.

### Shared authorization bits

- `apps/host/lib/src/references/group_media_access.dart` is the single group-media authority helper
  used by group files, group albums and the reference resolver (replaces the two duplicated `_access`
  queries).
- Moment authority reuses `MomentService.visibleMomentInTransaction`.
- Conversation authority reuses `CombinedMembership.firstVisibleSeqInTransaction` / `canRead`.
- `ContentRefVisibleContent` adapts the service to `VisibleContent.resolveVisibleRef` from
  `packages/jingyu_core/lib/r3_contracts.dart`; `openContent` reports `unsupported_capability` (A2 scope).
