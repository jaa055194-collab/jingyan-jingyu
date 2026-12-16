# R3/M1 evidence index

M1 delivers the R3 batch-1 message submit and per-origin dispatch slice on top of merged B1 (`main@a41a171c`). No UI changes.

| File | Contents |
|---|---|
| `dispatch.md` / `dispatch.json` | Migration 221 `message_dispatch_jobs`, transactional `enqueueInTransaction`, per-destination receipts/retry/recovery, the source dispatch table, source wiring, acceptance matrix, commands and observed results, limits. |
| `traceability.md` | M1 requirement → implementation → evidence → explicit gaps. |

Two PRs are used and should be merged in order through dsh:

1. [#426](https://github.com/jaa055194-collab/jingyan-jingyu/pull/426) `R3/M1: 事务内登记按目的地分发任务与独立回执` — transactional registration foundation and per-destination queue (head commit `d334803a`).
2. [#427](https://github.com/jaa055194-collab/jingyan-jingyu/pull/427) `R3/M1: 按来源分发表接入规则问候/模型主动/独立定时/群 AI/Agent` — stacked on #426; default named observer table and source wiring + acceptance tests.

Merge #426 first, then #427 (its base is the #426 branch; it can be retargeted to `main` after #426 merges).
