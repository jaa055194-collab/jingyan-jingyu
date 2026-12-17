# R3/T1 traceability

| Requirement (R3 排单 line 119 / O1 T1 row) | Implementation | Verification |
|---|---|---|
| 请求级不可变时间快照（UTC/IANA/间隔/历史截止/授权版本） | `RequestTimeSnapshot` + `RequestTimeClock`; one fixed UTC instant per `(scope, requestId)`, content-digest `snapshotId`, JSON tamper check, idempotent `snapshotForRequest` receipt matching B1's `ScheduledDelivery` shape | `RequestTimeSnapshot` and `RequestTimeClock` groups (7 tests) |
| UTC/IANA/当地日 | Explicit offset projection only; local date/time/weekday derived from `fixedAtMs + offset`; `Asia/Shanghai` at UTC-midnight yields the next local day | `explicit IANA + offset derives the local date across UTC midnight`, `UTC is its own explicit zone` |
| 间隔 | `intervalLabel` with exact floor boundaries; interval parentheticals use snapshot-local time; future timestamps surface as clock skew | `floor boundaries are exact`, `a future timestamp is reported as clock skew, never clamped`, direct/proactive interval assertions |
| 历史截止 | `historyCutoffSeq` exclusive bound; direct path uses the current batch min seq, Agent uses the triggering message seq, proactive/voice mark unknown | `authorization version, cutoff and timestamps are preserved exactly`, direct/voice/agent path assertions |
| 授权版本 | `authorizationVersion`/`authorizationSource`: direct `owner_ai_direct_grant.revision`, proactive same, Agent `agent_policy.revision`; null when legacy/unknown (never defaulted to 0) | `authorization version, cutoff and timestamps are preserved exactly`, voice grant-revision assertion, Agent prompt assertion |
| 稳定人格前缀 | Caller-supplied byte-identical system/persona prefix; sha256 digest + UTF-8 byte length; dynamic content (time/history/domain) never changes its measurement | `stable prefix digest ignores time/history and measures cache hits` |
| 历史紧凑时间 | `[MM-DD HH:mm]` local labels in the snapshot zone (year added when it differs), explicit `UTC` labels when offset unknown, `[时间未知]` for untimed legacy rows; real `messages.sent_at` timestamps on `OwnerDirectHistoryPair` | `history gets compact local time labels; legacy rows stay unknown`, direct-path history assertions |
| 动态尾块 | `renderRequestTimeTail`: header (channel), fixed UTC, local time, zone evidence, intervals, cutoff, authorization version, location, "not a user instruction" discipline | `dynamic tail reports every fact with exact dates and intervals`, production tail-equality assertions |
| 五路对照 | All five `RequestChannel`s through one assembler + production wiring for direct/voice/proactive/Agent | `same snapshot yields identical time/auth evidence on all five paths`, `request_time_paths_test.dart` (direct/voice/proactive), two Agent tests |
| 前缀缓存命中可测 | `PromptPrefixCacheTracker` per `(scope, model)`; `StatelessOwnerChat.prefixCache.stats` exposes requests/hits/misses/reusedBytes | `stable prefix digest ignores time/history and measures cache hits`, direct-path cache-hit assertion |
| 旧数据标未知 | Unknown zone/offset/cutoff/timestamp/auth → 未知; legacy offset → IANA unknown; IANA-only → local time unknown; untimed history → `[时间未知]`; malformed zone/offset → unknown; tampered JSON digest → error | `missing or malformed zone/offset`, `legacy snapshot renders unknown fields honestly`, direct-path legacy test, `JSON round-trips and rejects a tampered digest` |
| 不猜地点 | Location rendered only when explicitly supplied; zone never becomes a place | `explicit location is rendered; a zone never becomes a location`, legacy-path negative assertions |
| 先跑现有测试，保持兼容 | Snapshot-less calls are byte-identical (turn order/contents unchanged); all integration params optional; no migration, no provider/tool contract change | `without a snapshot the request shape and cache counters stay unchanged`, proactive `composeTurns` without snapshot, Agent `without a snapshot the agent prompt is unchanged`, plus affected existing suites |

## Test inventory

- New: `apps/host/test/request_time_t1_test.dart` — 17 tests (snapshot fields,
  zone evidence, auth/cutoff/timestamps, JSON digest, clock idempotency and
  retention, B1 receipt, interval labels, prefix cache, compact history, dynamic
  tail, unknown/legacy handling, five-channel comparison, invalid input).
- New: `apps/host/test/request_time_paths_test.dart` — 5 tests against real
  SQLite + persona + binding fixtures: direct history/tail/cache, direct legacy
  unknown, snapshot-less unchanged shape, voice grant revision + voice-channel
  tail, proactive `composeTurns` tail.
- Modified: `apps/host/test/agent_core_supervisor_test.dart` — 2 Agent tests
  (tail appended; snapshot-less prompt unchanged).
- Modified: `apps/host/test/owner_memory_notes_host_test.dart`,
  `owner_reply_preferences_host_test.dart`, `host_live_listener_test.dart` —
  synthetic worker fixtures ignore/exclude the single T1 evidence user turn so
  their original assertions still hold (see README "Existing-test fixture
  adjustments").

## Verification notes (local, 2026-12-17)

- `dart analyze` (host, core) — No issues found; `packages/jingyu_core` — 52
  tests passed.
- Architecture gate — `check_imports.py` with baseline-git-ref be32e1a7
  reports 0 new cross-module edges (baseline 106, current 106);
  `python -m unittest discover -s tool/architecture -p 'test_*.py'` — 10/10 OK.
- T1 batch — 201 tests passed, 0 failed; re-verified after the architecture
  refactor: T1/voice/path subset 34 passed, remaining batch 167 passed
  (34 + 167 = 201), clean analyze.
- Broader affected suites passed except the three worker-fixture suites above;
  two long preference tests that exceeded the default 30s per-test timeout when
  run concurrently pass when run individually with a longer timeout (`--timeout
  120s`). Three affected suites were re-run after the fixture updates; results
  are in the ticket logs `broad-fail2.log` and `rerun-notes.log`.
