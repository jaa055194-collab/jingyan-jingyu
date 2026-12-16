# R3/B1 · Durable long tasks and seven interface contracts evidence

- Ticket: `a7627b857168ea9dbf09b8d8c39b9031` (R3 batch 0, B1 data upgrade/compatibility contract)
- Baseline: `main@99761415b8f83a34fdbccde5973d69796b61d285`, tree `939af9f622b15e6c3c4ca9519996ad70b0629004`
- Environment: Windows x64, Dart 3.14.0 stable, SQLite through `sqlite3` 3.9.3.
- Production change: `durable_task_migrations.dart` (append-only migration 1311), `durable_task_store.dart`, and shared contracts in `packages/jingyu_core/lib/r3_contracts.dart`; no UI change.
- Test entries:
  - `apps/host/test/b1_durable_task_test.dart` (9 tests)
  - `packages/jingyu_core/test/r3_contracts_test.dart` (21 tests) with `packages/jingyu_core/samples/r3.json`
  - `apps/host/test/b1_upgrade_test.dart` (13 tests, from the migration PR)

## Durable long task records

Schema 1311 adds `execution_grants`, `durable_tasks` and `durable_task_events`. Each task persists the stable business ID, owner account/AI, target kind/ID, executor, input digest, grant scope/version, status, progress JSON, receipt ID/payload, result digest and timestamps.

| Scenario | Test | Observed result |
|---|---|---|
| Persistence/restart | `empty database receives durable task schema and records survive restart` | Task, progress and delivered receipt survive reopen; `integrity_check=ok`. |
| Grant versions | `grants are versioned, revocable and isolate owners` | Active version reissue is idempotent; cross-owner issue/revoke refused; revoke is idempotent; reactivation requires a strictly newer version. |
| Business-ID idempotency | `task creation is idempotent by business ID and digest, and conflicts on changed input` | Same ID/content returns original task/receipt; changed digest/target or another owner conflicts; duplicate audit events are not written. |
| Authorization/executor | `task creation and progress require an active matching grant and assigned executor` | Missing, revoked, stale or mismatched owner grants and wrong executors are refused without mutating progress. |
| Account switch | `account switch cannot read, progress, complete or list another account task` | Other owner sees notFound for read/progress/complete/events and empty list; pending task and event count unchanged. |
| Completion idempotency | `completion is idempotent for the same result and conflicts for a different result` | Same result digest + receipt ID + canonical receipt body returns the original receipt with no duplicate event; different digest, different receipt ID or changed receipt body conflicts (key order does not change content); progress after completion conflicts. |
| Late revoked result | `late result after revocation is recorded but never delivered; renewed grant leaves old task stale` | Revoked grant rejects delivery with `late_rejected` event and task status `rejected` with no receipt; a previously delivered receipt stays intact; renewed version 2 rejects an old-version attempt while the valid task completes. |
| Unknown external result | `unknown external result is parked for review and cannot be delivered automatically` | `markNeedsReview` sets `awaiting_review`, records reason/detail, and blocks automatic delivery with `needs_review`. |
| Rollback retention | `upgrade rollback stops new writers while preserving revocations and delivered receipts` | After `StorageUpgrader.rollback`, revoked grant stays revoked, delivered receipt and task stay complete, and an in-flight late result is rejected; state survives reopen. |

## Seven ahead interface contracts

`packages/jingyu_core/lib/r3_contracts.dart` defines the seven family interfaces and typed v1 wire payloads/receipts with synthetic samples for:

| Family | Interface | Methods |
|---|---|---|
| M1 | `MessageFollowUps` | `enqueueInTransaction` |
| A1/A2 | `VisibleContent` | `resolveVisibleRef`, `openContent` |
| T1/T2 | `ScheduledDelivery` | `snapshotForRequest`, `claimDue`, `commitDelivery` |
| W2/W3 | `HomeAccess` | `enterHome`, `subscribeHome` |
| D2/G4a | `Documents` | `requestDocument` (submission/approval status), `create_document` (execution receipt) |
| G1/G2 | `OfficialService` | `setEnabled`, `openOfficialUi`, `leaveOfficialUi` |
| G3b/G4b | `TurnExchange` | `prepareSession`, `commitTurn` |

Contract tests cover: 15 synthetic call pairs round-trip and drop unknown additive fields; missing version is accepted for legacy peers; missing/wrong-typed fields, unsupported versions, unknown methods and ambiguous frames fail; unknown error codes survive; delivery receipts require exactly one of message ID or terminal state; content ranges must be bounded positive; document submission and execution receipts stay distinct.

## Commands and verification

Run from `apps/host`:

```
dart test -r expanded test/b1_upgrade_test.dart test/b1_durable_task_test.dart
dart test -r expanded test/storage_extra_migrations_test.dart test/default_assembly_order_test.dart test/messages_append_seam_test.dart test/message_revision_sync_test.dart test/message_read_state_test.dart test/b1_upgrade_test.dart test/b1_durable_task_test.dart
```

Run from `packages/jingyu_core`:

```
dart analyze --fatal-infos
dart test -r expanded
```

Recorded results: see `tasks-contracts.json` and the repository CI run on each PR.

## Notes and limits

- Receipts/progress are metadata only; callers must not put raw private content in them. No private Feishu content or credentials are present in tests or samples.
- The shared contracts are pure Dart definitions and wire samples. Flutter, web and DSH producers are not yet wired; cross-language field validation happens when the downstream units (M1 through G4b) implement their sides.
- Unknown external results can be parked for review; resolving a review into delivered/failed is left to later units and is intentionally blocked from automatic delivery here.
- This PR is stacked on the migration PR; merge the migration PR first (or both in order).
