# R3/B1 evidence index

B1 delivers the R3 batch-0 data upgrade, execution ownership, and compatibility contracts on top of the merged B0 baseline (`main@99761415`, tree `939af9f622`). No UI or production feature wiring is included.

| File | Contents |
|---|---|
| `migration.md` / `migration.json` | Append-only upgrade framework (migration 1310), bounded backfill cursor/error counts, read/write version cutover, rollback retention, crash and restore scenarios. |
| `tasks-contracts.md` / `tasks-contracts.json` | Durable long tasks and grants (migration 1311), business-ID idempotency, account switch, late revoked results, awaiting-review state, and the seven ahead interface contracts with synthetic samples. |
| `traceability.md` | Requirement-to-implementation-to-evidence matrix and explicit gaps. |

Two PRs are used: the migration framework PR first, then the durable-tasks/contracts PR stacked on it. Merge both in order through dsh. Test commands and observed results are recorded in each evidence file and in the PR description.
