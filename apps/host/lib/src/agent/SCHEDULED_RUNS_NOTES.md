# P4-t1 unattended scheduled agent runs — working notes

Product decision already taken by the owner:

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
- [x] Tests under `apps/host/test/` (23 new tests, all green).
- [x] `dart analyze --fatal-infos`: no issues. Existing affected agent tests
      (broker/queue/supervisor/event-bus/policy/owner-files) still pass.
- [x] `test/default_assembly_order_test.dart`: frozen migration list extended
      with 1305 (append-only manifest maintenance, not a behaviour change).

## Route shapes

| Method | Path | Body |
| --- | --- | --- |
| GET | `/api/v1/agent-schedules[?aiId=]` | none |
| POST | `/api/v1/agent-schedules` | `{aiId, prompt, dueAt, recurrence, allowedToolIds, budgetCaps}` |
| POST | `/api/v1/agent-schedules/{scheduleId}/enabled` | `{enabled: bool}` |
| DELETE | `/api/v1/agent-schedules/{scheduleId}` | none |

`POST` never accepts `enabled`/`ownerId`: a schedule is created DISABLED and
owned by the authenticated principal; enabling is the separate `/enabled` call.
`recurrence` ∈ `once|daily|weekly`; `allowedToolIds` must be a non-empty subset
of `agentScheduledReadToolIds`; `budgetCaps` is exactly
`{maxSteps, maxToolCalls, maxDurationSeconds, maxTokens, maxCostMicros}`.

## What is deliberately NOT done (successor notes)

- **Answer delivery**: a scheduled run appends no message (it has no write
  surface). The bounded answer is stored encrypted in
  `agent_runs.scheduled_answer` and only its rune count is projected. Delivering
  it into the owner-AI direct conversation is a P4-t2 decision (it needs the
  consent + conversation binding this tier deliberately avoids).
- **A client surface**: no `apps/client_flutter` change (out of scope). The
  routes are host-only for now, like the rest of the P4 control plane.
- **`AgentScenario.schedule` is still unreachable**: the closed 12/21/24-key
  policy contract cannot grow a new scenario bit, so the outer gate remains
  `enabled` + `privateChat` and the per-schedule `enabled` flag is the opt-in.
- **Queued scheduled runs** are implemented (`_startQueuedScheduled` re-reads the
  schedule and fails closed with `schedule_disabled` / `schedule_unavailable` /
  `policy_revoked`) but only the free-slot path is covered by a test; the
  duplicate-claim test covers the crash window.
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
   schedule is disabled there).
   A crash between 2 and 4 leaves the occurrence looking due; the next tick gets
   `duplicate` (the unique claim), writes `agent.schedule.duplicate` and
   advances the slot with `advanceOccurrence` — never a second run.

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
- **Delivery**: no message is appended (a scheduled run has no conversation and
  no write surface). The bounded final answer is stored encrypted in
  `agent_runs.scheduled_answer`; only its rune count reaches events/audit. The
  `conversation_id` of a scheduled run is the sentinel `scheduled:<scheduleId>`.
- **Budget caps** are applied by capping the live `AgentBudgets` (min of live
  vs. cap) in three places that all read budgets: the launch policy, the run's
  `readPolicy` hook, and a policy-store decorator in front of the model proxy.
- **Enablement**: no new policy capability key can be added (the published
  12/21/24-key client contracts are closed), so the outer gate stays the
  existing agent policy (`enabled` + `privateChat` scenario) and the schedule's
  own `enabled` flag is the per-schedule opt-in.

## Files

- `lib/src/agent/agent_migrations.dart` — migration 1305.
- `lib/src/agent/agent_schedules.dart` — model/store/read tier/caps.
- `lib/src/agent/agent_schedule_routes.dart` — owner-scoped routes.
- `lib/src/agent/agent_scheduler.dart` — due-tick scheduler.
- `lib/src/agent/agent_broker.dart` — scheduled admission + outcomes.
- `lib/src/agent/agent_core_supervisor.dart` — structural read-only run.
- `lib/src/composition/agent_modules.dart` — wiring.
- `test/agent_schedule_*_test.dart` — focused tests.
