# R3/B1 · Data upgrade framework evidence

- Ticket: `a7627b857168ea9dbf09b8d8c39b9031` (R3 batch 0, B1 data upgrade/compatibility contract)
- Baseline: `main@99761415b8f83a34fdbccde5973d69796b61d285`, tree `939af9f622b15e6c3c4ca9519996ad70b0629004`
- Environment: Windows x64, Dart 3.14.0 stable, SQLite through `sqlite3` 3.9.3.
- Production change: `upgrade_migrations.dart` (append-only migration 1310) and `storage_upgrader.dart`. No UI change.
- Test entry: `apps/host/test/b1_upgrade_test.dart` (13 tests) with `test/support/b1_upgrade_fixture.dart`, `test/fixtures/b1_power_loss_fixture.dart` and `test/fixtures/b1_power_loss_child_test.dart`.

## Recorded scenarios

| Scenario | Test | Observed result |
|---|---|---|
| Empty DB | `empty database receives append-only upgrade schema` | Fresh DB reaches schema 1310+ with `storage_upgrades`, `storage_upgrade_events`, legacy tables and `integrity_check=ok`. |
| Old 1309 DB | `old database backfills bounded batches and cuts read over only after verification` | Legacy rows retained; 5 source rows applied in batches 2/2/1; cursor advances `2→4→5`; read version stays 1 and new writers stay off until verification passes; cutover switches read version to 2. |
| Power loss mid-batch | `power loss inside a batch leaves only the committed prefix, then resumes cleanly` | Child Dart process writes rows in the next batch transaction and exits with code 9 before commit. Reopen shows processed 2, cursor `2`, no rows from the interrupted batch, then resume completes all 5 rows with one effect each. |
| Repeated migration | `old database backfills...` and `empty source registers, verifies and cuts over exactly once` | Repeated `run` does not reapply rows or increment batches; repeated `verify` and `cutover` are no-ops with one cutover audit event. |
| Old version reads new | `new schema remains readable and writable by the previous application version` | An old migration plan (≤1309) opens the upgraded file, reads new and old rows in legacy tables, writes another legacy row, and the new app still sees both the old write and B1 state. |
| Failed batch | `failed batch rolls back rows and cursor, counts the error, and retries cleanly` | Injected failure rolls back the partial batch and cursor, increments `error_count` to 1 and records `last_error_code=StateError`; retry resumes at row 3 and completes without duplicate effects. |
| Failed verification | `verification failure blocks cutover and can be retried after fixing evidence` | Mismatched evidence sets status `failed`, `last_error_code=verification_failed`, increments errors and refuses cutover; corrected evidence verifies and cuts over. |
| Rollback | `rollback stops new writers, restores previous read version, and preserves revocations and receipts` | Read version returns `2→1`, `writer_enabled=0`; `b1_revocations` and `b1_receipts` rows, built read model, cursor and evidence are retained; rollback audit event is written once. |
| Restored old DB | `restoring a pre-upgrade backup recovers legacy rows and re-applies additive migrations` | Restoring a pre-upgrade backup and reopening re-applies additive migrations, keeps the legacy row, leaves B1 upgrade state empty for re-registration/reconciliation, and passes `integrity_check`. |
| Definition/state safety | `register validates identifiers and versions without SQL injection` | Invalid table identifiers and non-increasing version pairs are refused with `invalid_definition`; `key_store` remains intact. |
| Primary-key binding | `registration is bound to one source table and single-column primary key` | Tables without a single-column non-null primary key are refused; a registered name cannot change source table or key column and reuses no unrelated cursor. |
| Source write before cutover | `source writes after verification are caught by re-verification at cutover` | A row inserted after `verify` is detected by verification repeated inside the cutover transaction; cutover fails with `verification_failed`, keeps read version 1/writers off, then backfill resumes from the saved cursor and cutover succeeds after re-verification. |
| Separate connections / delayed runner | `separate connections resume batches and a delayed runner cannot revert cutover` | Two connections resume batches 2→4→5 without skipped/duplicated rows; a delayed `run` after cutover returns `verified` with read version 2 and writers enabled; rollback still succeeds. |

## Notes and limits

- `cutover` repeats the verification callback inside the same transaction that switches `read_version`/`writer_enabled`, so legacy writes between `verify` and cutover cannot leave the new model incomplete. State transitions are conditioned on a persisted revision and checked inside each write transaction.
- A backfill's source table must have a single-column non-null primary key, and the registered source/key identity is persisted and checked on every re-registration/cutover.
- Power loss is simulated by terminating a child process after uncommitted writes, not by cutting power to hardware. SQLite WAL recovery covers the persisted file state; physical device testing remains outside this ticket.
- Restoring a backup taken **before** B1 cannot carry revocations or receipts written after that backup. The framework marks the restored DB as needing new registrations; preserving later revocation/receipt state across backup restore requires backup rotation/audit reconciliation outside B1.
- The framework is a reusable storage contract only; M1/A1/A2/T1/T2/W2/W3/D2/G4a/G1/G2/G3b/G4b register their own backfills in their units.
- Reproduction: from `apps/host`, `dart test -r expanded test/b1_upgrade_test.dart`. The power-loss test launches the child-only test `test/fixtures/b1_power_loss_child_test.dart` through `dart test` with `B1_POWER_LOSS_DB`/`B1_POWER_LOSS_MARKER` set, so the child resolves SQLite native assets on both Windows and Linux; normal discovery skips that child test.
