# R3/T1 · Unified request time and authorization evidence

- Ticket: `27b2233c908af96cb9ca799497af4288` (R3 batch-1 unit **T1**).
- Baseline: `origin/main` at A1 merge (`be32e1a7`), branch `agent/r3-t1-27b2233c908a`.
- Environment: Windows x64, Dart 3.14.0 stable, SQLite through `sqlite3` 3.9.3.
- Scope: one PR — request clock snapshot + unified context assembler, with the
  direct-chat, voice, proactive and Agent production paths wired and all five
  channels (direct/group/voice/proactive/Agent) compared at the assembler level.
- No UI change, no DB migration, no provider/tool contract change.

## What is delivered

| Area | Files | Behavior |
|---|---|---|
| Immutable request snapshot | `apps/host/lib/src/ai/context/request_time_snapshot.dart` | One `RequestTimeSnapshot` per `(scope, requestId)` captured once from the injected `Clock` (or from a claim/run start instant). Fields: `fixedAtMs`/UTC, validated IANA zone (or unknown), explicit UTC offset, derived local date/time/weekday (or unknown), history cutoff `seq`, last message time, last delivery time, authorization version/source. `snapshotId` is a sha256 content digest; JSON round-trip verifies it and rejects tampering. `RequestTimeClock` is idempotent per request (retries never drift) and exposes the B1 `ScheduledDelivery.snapshotForRequest` receipt shape. |
| Unified assembler | `apps/host/lib/src/ai/context/request_context_assembler.dart` | Stable persona prefix (digest + byte length) → compact-time history → dynamic tail. The tail carries fixed UTC, local time, zone evidence, intervals, cutoff, authorization version and location (unknown unless explicitly given; never inferred from a zone). Unknown legacy fields are rendered as 未知. `PromptPrefixCacheTracker` measures hits/misses/reused bytes per `(scope, model)`. |
| Direct path | `models/stateless_owner_chat.dart`, `brain/owner_ai_direct_reply_observer.dart`, `brain/owner_direct_history.dart`, `composition/brain_modules.dart` | Owner direct replies capture the snapshot before any model work (grant revision = auth version, exclusive batch cutoff, incoming message time, latest durable history delivery, explicit `usage_budget` offset). `StatelessOwnerChat` (buffered and streaming) emits compact-time history, the dynamic tail and prefix-cache counters. `OwnerDirectHistoryPair` now carries real row timestamps (unparseable legacy values stay null). |
| Voice path | `voice/call_brain.dart`, `voice/call_media.dart` | `StatelessCallBrain` captures the same snapshot shape for a voice turn: direct-consent grant revision when the conversation is an owner↔AI direct pair, explicit offset, no history. `buildCallBrain` injects the shared clock. |
| Proactive path | `ai/life/owner_model_proactive.dart`, `composition/life_modules.dart` | The proactive attempt fixes its clock at the observed slot instant, using the rechecked grant revision, explicit settings offset, newest conversation message and delivery watermark; `composeTurns` appends the same tail for the `主动` channel. |
| Agent path | `agent/agent_broker.dart`, `agent/agent_core_supervisor.dart` | `AgentRunLaunch` carries the snapshot fixed at run start (policy revision = auth version, triggering message time/cutoff, explicit offset). The supervisor appends the identical evidence body to the agent system prompt with the `Agent` channel header. |

## Acceptance mapping

| T1 acceptance item | Evidence | Test |
|---|---|---|
| Same snapshot has identical semantics across five paths | `renderRequestTimeEvidence(snapshot)` is channel-independent; only the `入口：<直聊/群聊/语音/主动/Agent>` header changes. Production paths render exactly `renderRequestTimeTail(snapshot, channel: ...)`; the voice test also asserts body equality with the direct rendering. | `same snapshot yields identical time/auth evidence on all five paths` (assembler), voice/proactive/agent/direct production assertions |
| Dates and intervals are correct | UTC↔local date at the UTC-midnight boundary (`2026-12-16T16:30Z` → `2026-12-17 00:30`, 周四), UTC/IANA/legacy-offset/unknown distinctions, exact interval floors (59s/60s/59m59s/60m/90m/24h/25h) and future clock-skew reporting. | `RequestTimeSnapshot` group, `interval labels` group, `dynamic tail reports every fact` |
| Prefix cache hits are measurable | Stable prefix digest + byte length; hit/miss/reused-byte counters per scope+model. First request misses, second request at a later clock hits (digest unchanged, tail differs), changed persona/model misses. Exposed at `StatelessOwnerChat.prefixCache.stats` for direct/voice. | `stable prefix digest ignores time/history and measures cache hits`, direct path `renders compact history time, dynamic tail and measures prefix hits` |
| Legacy data is marked unknown | Missing zone/offset/cutoff/timestamps/auth version render `未知`; legacy offset marks IANA unknown while keeping local date; IANA-only marks local time unknown; untimed history rows read `[时间未知]`; malformed zone/offset degrades to unknown; JSON digest tampering throws. | `missing or malformed zone/offset is unknown and never guessed`, `legacy snapshot renders unknown fields honestly`, direct-path legacy test |
| No location is guessed | Location is only rendered when explicitly supplied; a zone name never becomes a place. The default tail reads `地点：未知（未提供，不依据时区推断）`. | `explicit location is rendered; a zone never becomes a location`, all legacy-path assertions (`上海`/`Shanghai`/`+08:00` absent) |

## Verification

Run from `apps/host`:

```
dart analyze
dart test test/request_time_t1_test.dart test/request_time_paths_test.dart test/agent_core_supervisor_test.dart
dart test test/stateless_owner_chat_test.dart test/call_brain_test.dart test/contextual_chat_test.dart test/context_assembler_test.dart
dart test test/owner_ai_direct_reply_observer_test.dart test/owner_model_proactive_test.dart test/owner_model_proactive_v2_test.dart test/agent_broker_test.dart
```

Results are recorded after running (see `traceability.md`). New T1 coverage:
`request_time_t1_test.dart` (17 tests) and `request_time_paths_test.dart`
(5 tests), plus two Agent tests in `agent_core_supervisor_test.dart`.

## Limits and next units

- T1 adds **no DB migration** and no persisted IANA zone setting. The snapshot
  carries an explicit IANA zone id when a caller supplies one; T3 owns IANA/DST
  resolution, migration and the settings page. Without an offset the zone is
  preserved but local time is honestly unknown.
- The local-time offset comes from the existing explicit settings
  (`usage_budget.offset_minutes` for direct/voice/agent, proactive settings
  offset for proactive). Missing offsets stay unknown; the host never falls back
  to its own time zone or to a hard-coded +08:00.
- `historyCutoffSeq` is an exclusive bound (`seq < cutoff`). Voice has no
  history, so its cutoff/delivery fields are unknown. `lastDeliveredAt` on the
  direct path is the newest durable history assistant timestamp; the proactive
  path uses the real delivery watermark.
- The default host has **no model-backed group S2 responder** (group AI replies
  are curated S1 rules; `S2Generation` has no production adapter). T1 therefore
  covers the group channel at the unified assembler boundary (`RequestChannel.group`)
  and the five-channel comparison test; wiring a future group model adapter must
  reuse `RequestContextAssembler`, not fork the time/auth evidence. Group voice
  rooms already go through the voice path.
- An ephemeral domain card appended to the direct system text is part of that
  request's system content, so its digest changes when the card changes; the
  stable persona prefix (engine rules + persona + examples) is what T1 measures.
- Merge is left to dsh; no auto-merge is enabled.
