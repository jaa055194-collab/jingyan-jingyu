# P4-t1 / P4-t2 unattended scheduled runs — working notes

Product decisions already taken by the owner:

- A scheduled run may use **read-tier tools only**. No write tool, no shell/exec,
  no external MCP surface, no subagents. Anything else fails closed.
- Schedules are **default OFF**: creating one stores it disabled; enabling is a
  separate explicit owner action.
- Every run is capped by per-schedule budget caps that can only tighten the
  live policy budgets, never widen them.
- One due time can start **at most one** run (idempotency key = the occurrence).
- Failures are visible: run status + an `agent_run`/`agent_schedule` audit row.
- Interactive per-call approval is impossible unattended, so the restriction is
  structural (tool registration + a hard tool gate), never a prompt.
- **Answer delivery is a separate per-schedule opt-in and default OFF.** When it
  is armed, the bounded answer of a completed run is appended into the owner's
  **own** private direct conversation with that same AI — never a group, never
  another account, never externally, never a newly created conversation.

## Plan / status

- [x] Notes file.
- [x] Migration 1305 (`agent_schedules`, `agent_runs.origin/schedule_id/scheduled_answer`).
- [x] `agent_schedules.dart`: model, read-tier allowlist, caps, SQLite store.
- [x] `agent_schedule_routes.dart`: create / list / enable-disable / delete.
- [x] Broker: `admitScheduled()` (idempotent), scheduled `AgentRunLaunch`,
      outcome recording, no fallback reply, no approval prompt.
- [x] Supervisor: read-tier-only registration, hard gate, budget caps, no MCP.
- [x] `agent_scheduler.dart`: due scan, single-flight tick, audit.
- [x] Composition + `AgentModule` wiring (store, scheduler start/stop).
- [x] Tests under `apps/host/test/` for P4-t1.
- [x] Migration 1306: `deliver_to_chat` (DEFAULT 0), `last_delivery_status`,
      `agent_runs.scheduled_delivery_status/_error`.
- [x] `agent_scheduled_delivery.dart`: the delivery port; the SQLite adapter
      (composition) does resolve → append → record in ONE transaction, one
      body-free audit row per attempt.
- [x] Routes: `deliverToChat` accepted at create (optional, strictly boolean,
      default off) and its own `POST …/delivery` toggle; both exposed in JSON.
- [x] Broker: completed scheduled run delivers only when armed; a failed
      delivery is stored on the run, the schedule and the audit.
- [x] Migration 1307: `consumed_occurrence_at` — an exhausted one-off is
      distinguishable from one the owner switched off.
- [x] Fix: a `once` schedule that had to QUEUE still starts when the slot frees.
- [x] Fix: every queued-run failure records the schedule outcome and one
      `agent.schedule.failed` audit row (no more `last_status` stuck at `queued`).
- [x] `dart analyze --fatal-infos`: no issues.
- [x] `test/default_assembly_order_test.dart`: frozen migration list extended
      with 1306 and 1307 (append-only manifest maintenance, not behaviour).

## Route shapes

| Method | Path | Body |
| --- | --- | --- |
| GET | `/api/v1/agent-schedules[?aiId=]` | none |
| POST | `/api/v1/agent-schedules` | `{aiId, prompt, dueAt, recurrence, allowedToolIds, budgetCaps, deliverToChat?}` |
| POST | `/api/v1/agent-schedules/{scheduleId}/enabled` | `{enabled: bool}` |
| POST | `/api/v1/agent-schedules/{scheduleId}/delivery` | `{deliverToChat: bool}` |
| DELETE | `/api/v1/agent-schedules/{scheduleId}` | none |

`POST` never accepts `enabled`/`ownerId`: a schedule is created DISABLED and
owned by the authenticated principal; enabling is the separate `/enabled` call.
`recurrence` ∈ `once|daily|weekly`; `allowedToolIds` must be a non-empty subset
of `agentScheduledReadToolIds`; `budgetCaps` is exactly
`{maxSteps, maxToolCalls, maxDurationSeconds, maxTokens, maxCostMicros}`.
`deliverToChat` is the single optional key: when present it must be a real
boolean, and its absence means OFF. Both `/enabled` and `/delivery` take exactly
one boolean key, reject any query, and read the owner from the principal only.

## What is deliberately NOT done (successor notes)

- **A client surface**: no `apps/client_flutter` change (out of scope). The
  routes are host-only for now, like the rest of the P4 control plane.
- **`AgentScenario.schedule` is still unreachable**: the closed 12/21/24-key
  policy contract cannot grow a new scenario bit, so the outer gate remains
  `enabled` + `privateChat` and the per-schedule `enabled` flag is the opt-in.
- **No delivery retry**: a failed delivery is recorded and left failed. It is
  never retried automatically, because a retry is a second write the owner did
  not ask for.
- **No re-delivery of an old run**: only the completed run's own answer is
  delivered; `agent_runs.scheduled_answer` stays the archive.
- **No web UI / no "run now" button**: enabling an overdue schedule fires it on
  the next tick, which is the intended manual trigger for now.

### Fire sequence (why the order matters)

1. `AgentScheduler.tick()` → `due()` (enabled rows only).
2. `broker.admitScheduled(schedule, run)`:
   policy gate → run insert with `source_message_id = scheduled:<id>:<ms>`
   (the UNIQUE idempotency claim) → `declareRun(last_run_id, running|queued)`
   → `agent.schedule.fired` audit → run (awaited when the slot is free).
3. Run terminal → `_terminal()` → `markOutcome(last_status)` +
   `agent.schedule.<status>` audit.
4. `scheduler` → `markFired` (CAS on `due_at`, arms the next slot; a one-shot
   schedule is disabled there AND its consumed occurrence is recorded).
   A crash between 2 and 4 leaves the occurrence looking due; the next tick gets
   `duplicate` (the unique claim), writes `agent.schedule.duplicate` and
   advances the slot with `advanceOccurrence` — never a second run.

A run that had to queue is resumed by `_startQueuedScheduled`, which re-reads
the schedule: it is failed closed with `schedule_disabled` /
`schedule_unavailable` / `policy_revoked` / `scheduled_no_read_tools`, and every
one of those paths records the schedule outcome and an `agent.schedule.failed`
audit row. The **one** accepted exception is an exhausted one-off: it
auto-disables when its occurrence is consumed, and its queued run still starts
(see "Consumed vs disabled" below).

## Decisions

- **Where the schedule lives**: `agent_schedules`, keyed by `(owner_id, ai_id)`
  scope with a random `sch_…` id. The prompt is encrypted with the host column
  cipher (AAD `agent_schedule:<id>`); `allowed_tool_ids` and `caps` are plain
  JSON because they contain no owner text.
- **Read tier** is an explicit constant set of tool ids
  (`agentScheduledReadToolIds`) — the built-in `read`/`ls` and the app read
  families. It is *not* "whatever the harness calls a read tier": most app read
  tools do not declare `ApprovalTier.read`, so the harness tier alone would be
  both too narrow and not stable. A schedule's allowlist must be a subset of
  this set; anything else is rejected at parse time and again at run time.
- **Idempotency**: a scheduled run's `agent_runs.source_message_id` is the
  synthetic, unique string `scheduled:<scheduleId>:<occurrenceEpochMs>`. The
  existing `UNIQUE(source_message_id)` constraint is therefore the durable
  "one due time, at most one run" guarantee; a duplicate admission is reported
  as `duplicate` and nothing is written. `agent_runs.schedule_id` +
  `origin='scheduled'` make the run identifiable.
- **Delivery (P4-t2)**: the bounded answer is always stored encrypted in
  `agent_runs.scheduled_answer` (it is the archive; only its rune count reaches
  events/audit). When, and only when, `agent_schedules.deliver_to_chat` is 1,
  the same bounded answer is also appended through
  `SqliteMessageStore.appendInTransaction` into the conversation resolved from
  the owner's own ENABLED consent grant for exactly that AI profile
  (`owner_ai_direct_grants` → canonical `direct_conversations` pair). Nothing is
  resolved by name, nothing is created, and the grant's AI account must equal
  the run's AI account — so a group, another owner's chat and any external
  surface are structurally unreachable. One run appends at most one message: the
  deterministic `client_msg_id = schdlv_<runId>` plus the canonical
  `UNIQUE(conversation_id, sender_id, client_msg_id)` makes a repeated delivery
  a no-op that returns the stored row.
- **Delivery outcome surfaces**: `agent_runs.scheduled_delivery_status/_error`
  (run-level), `agent_schedules.last_delivery_status` (schedule-level, guarded on
  `last_run_id`), and exactly one `agent.schedule.delivered` /
  `agent.schedule.delivery_failed` audit row per attempt — ids, a status, a
  neutral code and a rune count only, never the body or any argument. The
  message append, both status columns and the audit row commit together, so a
  delivered message can never exist without its visible outcome (and a failed
  attempt never leaves a message behind).
- **Budget caps** are applied by capping the live `AgentBudgets` (min of live
  vs. cap) in three places that all read budgets: the launch policy, the run's
  `readPolicy` hook, and a policy-store decorator in front of the model proxy.
- **Enablement**: no new policy capability key can be added (the published
  12/21/24-key client contracts are closed), so the outer gate stays the
  existing agent policy (`enabled` + `privateChat` scenario) and the schedule's
  own `enabled` flag is the per-schedule opt-in.
- **Consumed vs disabled**: a `once` schedule auto-disables itself when its only
  occurrence is fired, which used to be indistinguishable from the owner
  switching it off — so a one-off that had to QUEUE behind a busy slot was
  failed with `schedule_disabled` as soon as the slot freed. `markFired` /
  `advanceOccurrence` now record the consumed occurrence
  (`agent_schedules.consumed_occurrence_at`), and a queued resume accepts a
  disabled schedule only when its consumed occurrence is exactly that run's
  occurrence. An owner-disabled schedule has no consumed marker and still fails
  closed. `consumedAt` is projected in the schedule JSON so the two states are
  visible to the owner.
- **Queue failures are schedule failures**: failing a queued run writes the run
  row + `run_failed` + `agent.run.failed` (as before) AND, in the same
  transaction, the schedule's `last_status = 'failed'` (guarded on
  `last_run_id`) plus one `agent.schedule.failed` audit row. A run-level failure
  alone used to leave `last_status` at `queued` forever.

## Files

- `lib/src/agent/agent_migrations.dart` — migrations 1305, 1306, 1307.
- `lib/src/agent/agent_schedules.dart` — model/store/read tier/caps/consumption.
- `lib/src/agent/agent_schedule_routes.dart` — owner-scoped routes (+ delivery).
- `lib/src/agent/agent_scheduled_delivery.dart` — P4-t2 delivery **port**
  (`AgentScheduledAnswerDelivery`, report, wire constants). No store/social
  import: the agent module stays independent of M03/M05.
- `lib/src/composition/agent_scheduled_delivery_sqlite.dart` — the P4-t2
  cross-module adapter (resolve grant → append message → record outcome in one
  transaction), composed in the composition root and injected into the broker,
  exactly like the generated-image append guard.
- `lib/src/agent/agent_scheduler.dart` — due-tick scheduler.
- `lib/src/agent/agent_broker.dart` — scheduled admission, queue, outcomes,
  delivery call and the run view.
- `lib/src/agent/agent_core_supervisor.dart` — structural read-only run.
- `lib/src/social/owner_ai_direct_consent.dart` — `resolveForAiInTx` (pure
  resolution, never creates a conversation).
- `lib/src/composition/agent_modules.dart` — wiring.
- `test/agent_schedule_*_test.dart`, `test/agent_scheduled_*_test.dart` —
  focused tests.
