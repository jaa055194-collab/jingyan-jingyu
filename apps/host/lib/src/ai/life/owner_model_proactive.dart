import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import '../../creative/creative_time.dart';
import '../context/request_context_assembler.dart';
import '../context/request_time_snapshot.dart';
import '../../models/model_gateway.dart';
import '../../models/openai_chat_adapter.dart';
import '../../models/usage_meter.dart';
import '../../social/owner_ai_direct_consent.dart';
import '../../storage/message_append_port.dart';
import '../../storage/database.dart';
import 'proactive_history.dart';
import 'proactive_life_context.dart';

/// Trusted route context; the caller's bearer, account and device are checked
/// together against current storage inside each settings transaction.
typedef ProactiveCaller = ({String owner, String device, String bearer});

typedef ProactiveUpdate = ({
  int expectedRevision,
  bool enabled,
  int localMinute,
  int? offsetMinutes,
  int quietStartMinute,
  int quietEndMinute,
  int intervalMinutes,
  int? expectedChatRevision,
  int? expectedGlobalRevision,
});

/// Trusted model port. Production composes [ModelRuntime.chat]; tests supply a
/// deterministic worker without credentials or outbound networking.
typedef ProactiveChatPort =
    Future<Result<ChatCompletion>> Function({
      required String ownerId,
      required AiId ai,
      required List<ChatTurn> turns,
      required String requestId,
      required BudgetLayer layer,
      required TrustedChatContext context,
      int? maxTokens,
      String? expectedProviderId,
      String? expectedModel,
    });

typedef _Slot = ({DateTime nominal, DateTime due});
typedef _ConsumedSlot = ({
  String owner,
  AiId ai,
  int revision,
  _Slot slot,
  int observedThrough,
  int nextDueAt,
});
typedef _Dispatch = ({
  OwnerAiDirectGrant grant,
  BudgetDay budgetDay,
  UserTimeZone zone,
  String day,
  int intervalMinutes,
  int quietStart,
  int quietEnd,
  DateTime? lastDeliveredAt,
  DateTime? lastMessageAt,
});

/// Model-driven proactive contact to the owner's own private chat.
///
/// It inherits the rule greeting's cursor/continuous-observation/quiet-window
/// scheduler and adds the model call under B3 plus an interval-based delivery
/// watermark. A missed or failed slot is never replayed or backfilled.
final class OwnerModelProactive {
  OwnerModelProactive({
    required this.database,
    required this.messages,
    required this.clock,
    required this.chat,
    this.maxTokens = 64,
    this.lifeContext,
    this.history,
    this.requestTimeClock,
  });

  /// R3/T1: optional request-level clock snapshot. Null keeps the legacy turns
  /// byte-identical; production composition injects one shared clock.
  final RequestTimeClock? requestTimeClock;

  /// Isolated hosts without a configured model worker still get the settings
  /// routes and the global stop, but every due slot stays silent: no model call,
  /// no message, no watermark and no token settlement. Never fabricate a reply.
  factory OwnerModelProactive.withoutModel({
    required Database database,
    required MessageTxAppender messages,
    required Clock clock,
    ProactiveLifeContext? lifeContext,
    ProactiveHistoryStore? history,
  }) => OwnerModelProactive(
    database: database,
    messages: messages,
    clock: clock,
    lifeContext: lifeContext,
    history: history,
    chat:
        ({
          required ownerId,
          required ai,
          required turns,
          required requestId,
          required layer,
          required context,
          maxTokens,
          expectedProviderId,
          expectedModel,
        }) async => err(
          FailureCode.modelUnavailable,
          'No model worker configured for proactive contact',
        ),
  );

  final Database database;
  final MessageTxAppender messages;
  final Clock clock;
  final ProactiveChatPort chat;
  final int maxTokens;

  /// Optional v2 dependencies. Absent means the legacy single fixed greeting
  /// path, so existing constructor callers and tests keep their exact behavior.
  final ProactiveLifeContext? lifeContext;
  final ProactiveHistoryStore? history;

  static const pollInterval = Duration(seconds: 10);
  static const _maxObservationGap = Duration(seconds: 30);
  static const _day = Duration(days: 1);
  static const _maxBodyBytes = 512;
  static const _prompt = '给主人发一句简短主动问候，不要编造事实，不要提记忆或历史';
  static const _defaultLocalMinute = 540;
  static const _defaultQuietStart = 1380;
  static const _defaultQuietEnd = 480;
  static const _defaultIntervalMinutes = 1440;

  DateTime? _lastPoll;
  DateTime? _observationStart;
  DateTime? _highWater;
  Future<int>? _running;
  bool? _modernSchema;

  /// Do not inherit an earlier host's pending delivery window on restart.
  void beginObservation() {
    final boot = clock.now().toUtc();
    _lastPoll = _observationStart = _highWater = boot;
  }

  Future<Result<Map<String, Object?>>> settings(
    ProactiveCaller caller,
    AiId ai, {
    ProactiveUpdate? update,
  }) => database.transaction((tx) async {
    final denied = await _callerFailure(tx, caller);
    if (denied != null) return Err(denied);
    final owner = caller.owner;
    final account = await _ownedAi(tx, owner, ai);
    if (account == null) return _hidden();
    final now = clock.now().toUtc();
    final global = await _stop(tx, owner);
    final grant = await _pair(tx, owner, ai, account);
    final level = await _level(tx, owner, ai);
    final budgetDay = await _budget(tx, owner, ai, now);
    final budgetReady = budgetDay != null;
    final budgetBlockReason = budgetReady
        ? null
        : await _budgetBlockReason(tx, owner, ai);
    final row = await _settingsRow(tx, owner, ai);
    final delivery = await _delivery(tx, owner, account);
    final revision = row?['revision'] as int? ?? 0;
    if (update != null) {
      if (!_valid(update)) return _invalid();
      if (update.expectedRevision != revision ||
          (update.enabled &&
              (global.blocked ||
                  !budgetReady ||
                  !_eligible(level) ||
                  grant == null ||
                  update.expectedChatRevision != grant.revision ||
                  update.expectedGlobalRevision != global.revision))) {
        return _changed();
      }
      final cutoff = _later(
        _later(now, _highWater ?? now),
        _at(row?['observed_through']) ?? now,
      );
      final _Slot? next = update.enabled
          ? _nextAfter(
              cutoff,
              localMinute: update.localMinute,
              offset: update.offsetMinutes!,
              quietStart: update.quietStartMinute,
              quietEnd: update.quietEndMinute,
            )
          : null;
      final modern = await _modernSchemaInTx(tx);
      final before = _snapshot(row, revision);
      await tx.execute(
        modern
            ? '''
INSERT INTO owner_model_proactive
(owner_id,ai_profile_id,revision,local_minute,offset_minutes,quiet_start,quiet_end,interval_minutes,conversation_id,chat_revision,nominal_at,due_at,observed_through,daily_limit,changed_at,changed_by)
VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?) ON CONFLICT(owner_id,ai_profile_id) DO UPDATE SET
revision=excluded.revision,local_minute=excluded.local_minute,offset_minutes=excluded.offset_minutes,
quiet_start=excluded.quiet_start,quiet_end=excluded.quiet_end,interval_minutes=excluded.interval_minutes,
conversation_id=excluded.conversation_id,chat_revision=excluded.chat_revision,nominal_at=excluded.nominal_at,
due_at=excluded.due_at,observed_through=excluded.observed_through,changed_at=excluded.changed_at,changed_by=excluded.changed_by'''
            : '''
INSERT INTO owner_model_proactive
(owner_id,ai_profile_id,revision,local_minute,offset_minutes,quiet_start,quiet_end,interval_minutes,conversation_id,chat_revision,nominal_at,due_at,observed_through)
VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?) ON CONFLICT(owner_id,ai_profile_id) DO UPDATE SET
revision=excluded.revision,local_minute=excluded.local_minute,offset_minutes=excluded.offset_minutes,
quiet_start=excluded.quiet_start,quiet_end=excluded.quiet_end,interval_minutes=excluded.interval_minutes,
conversation_id=excluded.conversation_id,chat_revision=excluded.chat_revision,nominal_at=excluded.nominal_at,
due_at=excluded.due_at,observed_through=excluded.observed_through''',
        [
          owner,
          ai.value,
          revision + 1,
          update.localMinute,
          update.offsetMinutes,
          update.quietStartMinute,
          update.quietEndMinute,
          update.intervalMinutes,
          update.enabled ? grant?.conversationId : null,
          update.enabled ? grant?.revision : null,
          next?.nominal.millisecondsSinceEpoch,
          next?.due.millisecondsSinceEpoch,
          cutoff.millisecondsSinceEpoch,
          if (modern) row?['daily_limit'] as int? ?? 3,
          if (modern) now.toIso8601String(),
          if (modern) 'owner',
        ],
      );
      if (history != null && modern) {
        await history!.recordInTx(
          tx,
          owner: owner,
          ai: ai,
          revision: revision + 1,
          actor: 'owner',
          reason: '主人调整主动消息设置',
          before: before,
          after: _snapshot(await _settingsRow(tx, owner, ai), revision + 1),
        );
      }
      await _audit(
        tx,
        now,
        owner,
        'owner_model_proactive.configure',
        'ai_profile',
        ai.value,
        {'revision': revision + 1, 'enabled': update.enabled},
      );
    }
    final effective = update == null ? row : await _settingsRow(tx, owner, ai);
    final latest = history == null
        ? null
        : await history!.latestInTx(tx, owner, ai);
    return Ok({
      'revision': effective?['revision'] as int? ?? 0,
      'enabled':
          !global.blocked && _eligible(level) && _matches(effective, grant),
      'localMinute': effective?['local_minute'] as int? ?? _defaultLocalMinute,
      'offsetMinutes': effective?['offset_minutes'],
      'quietStartMinute':
          effective?['quiet_start'] as int? ?? _defaultQuietStart,
      'quietEndMinute': effective?['quiet_end'] as int? ?? _defaultQuietEnd,
      'intervalMinutes':
          effective?['interval_minutes'] as int? ?? _defaultIntervalMinutes,
      'globalBlocked': global.blocked,
      'globalRevision': global.revision,
      'socialLevel': level,
      'chatRevision': grant?.revision,
      'budgetReady': budgetReady,
      'budgetBlockReason': budgetBlockReason,
      'lastSentAt': _at(delivery?['last_at'])?.toIso8601String(),
      if (history != null) 'dailyLimit': effective?['daily_limit'] as int? ?? 3,
      if (history != null) 'actor': latest?.actor,
      if (history != null)
        'changedAt': latest?.changedAt.toUtc().toIso8601String(),
      if (history != null) 'reason': latest?.reason,
    });
  });

  /// She may autonomously tune her proactive cadence without owner consent, but
  /// only inside strict guardrails: 1–3 messages/day, at least 60 minutes
  /// between messages, a quiet window of at least 6 hours and the same bounded
  /// minute/interval ranges. Every change is audited as `actor=self`.
  Future<Result<Map<String, Object?>>> selfAdjust({
    required String owner,
    required AiId ai,
    required int expectedRevision,
    required String reason,
    int? localMinute,
    int? offsetMinutes,
    int? quietStartMinute,
    int? quietEndMinute,
    int? intervalMinutes,
    int? dailyLimit,
    bool preserveCursor = false,
  }) => database.transaction((tx) async {
    final history = this.history;
    if (history == null || !await _modernSchemaInTx(tx)) return _hidden();
    final account = await _ownedAi(tx, owner, ai);
    if (account == null) return _hidden();
    final row = await _settingsRow(tx, owner, ai);
    if (row == null) return _hidden();
    final revision = row['revision'] as int;
    if (expectedRevision < 0 || expectedRevision != revision) return _changed();
    final trimmed = reason.trim();
    if (trimmed.isEmpty || trimmed.length > 200) return _invalid();
    final target = ProactiveSettingsSnapshot(
      revision: revision,
      localMinute: localMinute ?? row['local_minute'] as int,
      offsetMinutes: offsetMinutes ?? row['offset_minutes'] as int?,
      quietStartMinute: quietStartMinute ?? row['quiet_start'] as int,
      quietEndMinute: quietEndMinute ?? row['quiet_end'] as int,
      intervalMinutes: intervalMinutes ?? row['interval_minutes'] as int,
      dailyLimit: dailyLimit ?? row['daily_limit'] as int? ?? 3,
    );
    if (!_validSelfAdjustment(target)) return _invalid();
    if (target.offsetMinutes == null && row['conversation_id'] != null) {
      return _invalid();
    }
    final now = clock.now().toUtc();
    final before = _snapshot(row, revision);
    final cutoff = _later(
      _later(now, _highWater ?? now),
      _at(row['observed_through']) ?? now,
    );
    // Auto-adjust is evaluated right before a due slot; it must not move that
    // slot into tomorrow, otherwise her own message would be silently skipped.
    final _Slot? next = !preserveCursor && row['conversation_id'] != null
        ? _nextAfter(
            cutoff,
            localMinute: target.localMinute,
            offset: target.offsetMinutes ?? 0,
            quietStart: target.quietStartMinute,
            quietEnd: target.quietEndMinute,
          )
        : null;
    final nominal =
        next?.nominal.millisecondsSinceEpoch ??
        (preserveCursor ? row['nominal_at'] : null);
    final due =
        next?.due.millisecondsSinceEpoch ??
        (preserveCursor ? row['due_at'] : null);
    final observed = preserveCursor
        ? row['observed_through']
        : cutoff.millisecondsSinceEpoch;
    await tx.execute(
      '''UPDATE owner_model_proactive SET
revision=?,local_minute=?,offset_minutes=?,quiet_start=?,quiet_end=?,interval_minutes=?,
daily_limit=?,changed_at=?,changed_by='self',nominal_at=?,due_at=?,observed_through=?
WHERE owner_id=? AND ai_profile_id=? AND revision=?''',
      [
        revision + 1,
        target.localMinute,
        target.offsetMinutes,
        target.quietStartMinute,
        target.quietEndMinute,
        target.intervalMinutes,
        target.dailyLimit,
        now.toIso8601String(),
        nominal,
        due,
        observed,
        owner,
        ai.value,
        revision,
      ],
    );
    await history.recordInTx(
      tx,
      owner: owner,
      ai: ai,
      revision: revision + 1,
      actor: 'self',
      reason: trimmed,
      before: before,
      after: ProactiveSettingsSnapshot(
        revision: revision + 1,
        localMinute: target.localMinute,
        offsetMinutes: target.offsetMinutes,
        quietStartMinute: target.quietStartMinute,
        quietEndMinute: target.quietEndMinute,
        intervalMinutes: target.intervalMinutes,
        dailyLimit: target.dailyLimit,
      ),
    );
    await _audit(
      tx,
      now,
      account,
      'owner_model_proactive.self_adjust',
      'ai_profile',
      ai.value,
      {'revision': revision + 1, 'dailyLimit': target.dailyLimit},
    );
    return Ok({
      'revision': revision + 1,
      'localMinute': target.localMinute,
      'offsetMinutes': target.offsetMinutes,
      'quietStartMinute': target.quietStartMinute,
      'quietEndMinute': target.quietEndMinute,
      'intervalMinutes': target.intervalMinutes,
      'dailyLimit': target.dailyLimit,
      'actor': 'self',
      'changedAt': now.toIso8601String(),
      'reason': trimmed,
    });
  });

  /// Owner-visible settings change history.
  Future<Result<Map<String, Object?>>> historySettings(
    ProactiveCaller caller,
    AiId ai, {
    int limit = 50,
  }) => database.transaction((tx) async {
    final denied = await _callerFailure(tx, caller);
    if (denied != null) return Err(denied);
    if (limit < 1 || limit > 100) return _invalid();
    final owner = caller.owner;
    if (await _ownedAi(tx, owner, ai) == null || history == null) {
      return _hidden();
    }
    final entries = await history!.historyInTx(tx, owner, ai, limit: limit);
    return Ok({
      'items': [for (final entry in entries) entry.toJson()],
    });
  });

  /// Read-only courtesy probe for operations and tests: whether one more
  /// proactive message may be sent right now under the v2 politeness rules.
  Future<Result<bool>> courtesyGate(ProactiveCaller caller, AiId ai) =>
      database.transaction((tx) async {
        final denied = await _callerFailure(tx, caller);
        if (denied != null) return Err(denied);
        final owner = caller.owner;
        if (await _ownedAi(tx, owner, ai) == null) {
          return err(FailureCode.notFound, 'AI not found');
        }
        final row = await _settingsRow(tx, owner, ai);
        final conversationId = row?['conversation_id'] as String?;
        if (conversationId == null) return Ok(false);
        final account = await _ownedAi(tx, owner, ai);
        if (account == null) {
          return err(FailureCode.notFound, 'AI not found');
        }
        final zone = UserTimeZone(
          Duration(minutes: row?['offset_minutes'] as int? ?? 0),
        );
        return Ok(
          await _lifeAllows(
            tx,
            conversationId: conversationId,
            aiAccountId: account,
            zone: zone,
            now: clock.now().toUtc(),
            dailyLimit: row?['daily_limit'] as int? ?? 3,
          ),
        );
      });

  /// Deterministic, bounded autonomous adjustment evaluated before each due
  /// proactive slot (11-30 决定 2：她可自主更换，客户端可见).
  ///
  /// Two mutually exclusive rules only:
  /// A) two consecutive local days without an owner reply and dailyLimit > 1 →
  ///    dailyLimit = 1, reason "主人两天没回，先少打扰一点";
  /// B) the owner replied today or yesterday, dailyLimit < 3 and
  ///    intervalMinutes >= 120 → dailyLimit + 1 (cap 3) and intervalMinutes - 60
  ///    (floor 60), reason "主人最近有回应，可以偶尔说说话".
  ///
  /// Every write goes through [selfAdjust]'s guardrails (1–3 messages/day,
  /// 60–1440 minute interval, quiet window >= 6h, 0–1439 minute fields) and is
  /// recorded as `actor=self`. When no value would actually change, nothing is
  /// written and `{'changed': false}` is returned, so repeated calls are
  /// idempotent. A concurrent revision change also yields no extra history.
  Future<Result<Map<String, Object?>>> autoAdjustNow({
    required String owner,
    required AiId ai,
  }) async {
    if (history == null) return _hidden();
    final prepared = await database.transaction((tx) async {
      final account = await _ownedAi(tx, owner, ai);
      if (account == null) return (found: false, plan: null);
      final row = await _settingsRow(tx, owner, ai);
      final conversationId = row?['conversation_id'] as String?;
      if (row == null || conversationId == null) {
        return (found: true, plan: null);
      }
      final zone = UserTimeZone(
        Duration(minutes: row['offset_minutes'] as int? ?? 0),
      );
      final summary = await _summarize(
        tx,
        conversationId: conversationId,
        aiAccountId: account,
        zone: zone,
        now: clock.now().toUtc(),
      );
      final revision = row['revision'] as int;
      final dailyLimit = row['daily_limit'] as int? ?? 3;
      final interval = row['interval_minutes'] as int;
      if (summary.trailingUnansweredDays >= 2 && dailyLimit > 1) {
        return (
          found: true,
          plan: _AutoAdjustPlan(
            revision: revision,
            dailyLimit: 1,
            intervalMinutes: null,
            reason: '主人两天没回，先少打扰一点',
          ),
        );
      }
      if (summary.ownerRepliedRecently && dailyLimit < 3 && interval >= 120) {
        return (
          found: true,
          plan: _AutoAdjustPlan(
            revision: revision,
            dailyLimit: (dailyLimit + 1).clamp(1, 3).toInt(),
            intervalMinutes: (interval - 60).clamp(60, 1440).toInt(),
            reason: '主人最近有回应，可以偶尔说说话',
          ),
        );
      }
      return (found: true, plan: null);
    });
    if (!prepared.found) return _hidden();
    final plan = prepared.plan;
    if (plan == null) return Ok({'changed': false});
    final updated = await selfAdjust(
      owner: owner,
      ai: ai,
      expectedRevision: plan.revision,
      reason: plan.reason,
      dailyLimit: plan.dailyLimit,
      intervalMinutes: plan.intervalMinutes,
      preserveCursor: true,
    );
    if (updated.isErr) {
      // A concurrent owner edit or a guardrail failure is not retried; the next
      // due slot re-evaluates from the fresh row.
      return updated;
    }
    return Ok({...updated.value, 'changed': true});
  }

  /// Evaluate [autoAdjustNow] once for every owner/AI pair whose proactive slot
  /// is due, before the poll consumes and sends it. Best effort: a failure for
  /// one pair never blocks delivery or other pairs.
  Future<void> _autoAdjustDue(DateTime high) async {
    if (history == null) return;
    final rows = await database.query(
      '''SELECT owner_id,ai_profile_id FROM owner_model_proactive
WHERE conversation_id IS NOT NULL AND due_at IS NOT NULL AND due_at<=?
ORDER BY due_at,owner_id,ai_profile_id LIMIT 32''',
      [high.millisecondsSinceEpoch],
    );
    for (final row in rows) {
      try {
        await autoAdjustNow(
          owner: row['owner_id'] as String,
          ai: AiId.parse(row['ai_profile_id'] as String),
        );
      } catch (_) {
        // Never break the proactive poll for an autonomous cosmetics update.
      }
    }
  }

  /// Owner revert to an exact historical revision; writes another history row.
  Future<Result<Map<String, Object?>>> revert(
    ProactiveCaller caller,
    AiId ai, {
    required int targetRevision,
    required int expectedRevision,
  }) => database.transaction((tx) async {
    final denied = await _callerFailure(tx, caller);
    if (denied != null) return Err(denied);
    final owner = caller.owner;
    final account = await _ownedAi(tx, owner, ai);
    if (account == null || history == null) return _hidden();
    final row = await _settingsRow(tx, owner, ai);
    final revision = row?['revision'] as int? ?? 0;
    if (targetRevision < 1 || expectedRevision < 0) return _invalid();
    if (row == null || expectedRevision != revision) return _changed();
    final target = await history!.byRevisionInTx(tx, owner, ai, targetRevision);
    if (target == null) return _hidden();
    final after = target.after;
    if (!_validSelfAdjustment(after)) return _invalid();
    if (after.offsetMinutes == null && row['conversation_id'] != null) {
      return _invalid();
    }
    final now = clock.now().toUtc();
    final _Slot? next = row['conversation_id'] == null
        ? null
        : _nextAfter(
            now,
            localMinute: after.localMinute,
            offset: after.offsetMinutes ?? 0,
            quietStart: after.quietStartMinute,
            quietEnd: after.quietEndMinute,
          );
    await tx.execute(
      '''UPDATE owner_model_proactive SET
revision=?,local_minute=?,offset_minutes=?,quiet_start=?,quiet_end=?,interval_minutes=?,
daily_limit=?,changed_at=?,changed_by='owner',nominal_at=?,due_at=?
WHERE owner_id=? AND ai_profile_id=? AND revision=?''',
      [
        revision + 1,
        after.localMinute,
        after.offsetMinutes,
        after.quietStartMinute,
        after.quietEndMinute,
        after.intervalMinutes,
        after.dailyLimit,
        now.toIso8601String(),
        next?.nominal.millisecondsSinceEpoch,
        next?.due.millisecondsSinceEpoch,
        owner,
        ai.value,
        revision,
      ],
    );
    await history!.recordInTx(
      tx,
      owner: owner,
      ai: ai,
      revision: revision + 1,
      actor: 'owner',
      reason: '回滚到版本 $targetRevision',
      before: _snapshot(row, revision),
      after: _snapshot(await _settingsRow(tx, owner, ai), revision + 1),
    );
    return Ok({
      'revision': revision + 1,
      'localMinute': after.localMinute,
      'offsetMinutes': after.offsetMinutes,
      'quietStartMinute': after.quietStartMinute,
      'quietEndMinute': after.quietEndMinute,
      'intervalMinutes': after.intervalMinutes,
      'dailyLimit': after.dailyLimit,
      'actor': 'owner',
      'changedAt': now.toIso8601String(),
      'reason': '回滚到版本 $targetRevision',
    });
  });

  ProactiveSettingsSnapshot _snapshot(
    Map<String, Object?>? row,
    int revision,
  ) => ProactiveSettingsSnapshot(
    revision: revision,
    localMinute: row?['local_minute'] as int? ?? _defaultLocalMinute,
    offsetMinutes: row?['offset_minutes'] as int?,
    quietStartMinute: row?['quiet_start'] as int? ?? _defaultQuietStart,
    quietEndMinute: row?['quiet_end'] as int? ?? _defaultQuietEnd,
    intervalMinutes:
        row?['interval_minutes'] as int? ?? _defaultIntervalMinutes,
    dailyLimit: row?['daily_limit'] as int? ?? 3,
  );

  Future<bool> _modernSchemaInTx(Tx tx) async {
    final cached = _modernSchema;
    if (cached != null) return cached;
    final rows = await tx.query('PRAGMA table_info(owner_model_proactive)');
    _modernSchema = rows.any((row) => row['name'] == 'daily_limit');
    return _modernSchema!;
  }

  Future<Result<Map<String, Object?>>> stopSettings(
    ProactiveCaller caller, {
    ({int expectedRevision, bool blocked})? update,
  }) => database.transaction((tx) async {
    final denied = await _callerFailure(tx, caller);
    if (denied != null) return Err(denied);
    final owner = caller.owner;
    final current = await _stop(tx, owner);
    if (update == null) {
      return Ok({'revision': current.revision, 'blocked': current.blocked});
    }
    if (update.expectedRevision < 0) return _invalid();
    if (current.revision != update.expectedRevision) return _changed();
    final revision = current.revision + 1;
    await tx.execute(
      '''
INSERT INTO owner_model_proactive_stops(owner_id,revision,blocked) VALUES(?,?,?)
ON CONFLICT(owner_id) DO UPDATE SET revision=excluded.revision,blocked=excluded.blocked''',
      [owner, revision, update.blocked ? 1 : 0],
    );
    if (update.blocked) {
      await tx.execute(
        '$_revoke WHERE owner_id=? AND chat_revision IS NOT NULL',
        [owner],
      );
    }
    await _audit(
      tx,
      clock.now().toUtc(),
      owner,
      'owner_model_proactive.stop',
      'account',
      owner,
      {'revision': revision, 'blocked': update.blocked},
    );
    return Ok({'revision': revision, 'blocked': update.blocked});
  });

  /// Coalesce timer overlap. A missed deadline is skipped, not retried or
  /// backfilled. Each due row owns its own bounded write transaction; the model
  /// call happens only after the cursor is durably advanced.
  Future<int> poll() {
    final running = _running;
    if (running != null) return running;
    final next = _poll().whenComplete(() => _running = null);
    _running = next;
    return next;
  }

  Future<int> _poll() async {
    final now = clock.now().toUtc();
    final previous = _lastPoll;
    final priorHigh = _highWater ?? now;
    final high = _later(now, priorHigh);
    _highWater = high;
    _lastPoll = now;
    final forward =
        previous != null &&
        now.isAfter(previous) &&
        now.difference(previous) <= _maxObservationGap &&
        !now.isBefore(priorHigh);
    if (!forward && (previous == null || now != previous)) {
      _observationStart = high;
    }
    final since = _observationStart ?? high;
    // 11-30 决定 2：before consuming a due slot, she may autonomously and
    // deterministically tune her own cadence (bounded, actor=self, idempotent).
    try {
      await _autoAdjustDue(high);
    } catch (_) {
      // Cadence cosmetics never block or replay a proactive delivery.
    }
    final all = await database.query(
      '''
SELECT owner_id,ai_profile_id,revision,due_at FROM owner_model_proactive
WHERE due_at<=? ORDER BY due_at,owner_id,ai_profile_id LIMIT 32''',
      [high.millisecondsSinceEpoch],
    );
    var sent = 0;
    for (final candidate in all) {
      try {
        final consumed = await database.transaction(
          (tx) => _consume(tx, candidate, high),
        );
        if (consumed != null &&
            forward &&
            consumed.slot.due.isAfter(previous) &&
            !consumed.slot.due.isAfter(now) &&
            consumed.slot.nominal.isAfter(since)) {
          final composed = await _compose(consumed, observed: now);
          if (composed != null &&
              await database.transaction(
                (tx) => _deliver(tx, consumed, composed.text, observed: now),
              )) {
            sent++;
            if (composed.followupId != null && lifeContext != null) {
              try {
                await lifeContext!.markFollowupAsked(
                  ownerId: consumed.owner,
                  ai: consumed.ai,
                  followupId: composed.followupId!,
                );
              } catch (_) {
                // A follow-up marker failure never replays or undelivers the
                // already-sent message; the next poll moves on.
              }
            }
          }
        }
      } catch (_) {
        // Transaction rolls back append, watermark and audit together. No model
        // output or SQL diagnostics are emitted, and the next poll cannot replay
        // this already observed slot. Other due rows can still proceed.
      }
    }
    return sent;
  }

  /// Advance the cursor durably before attempting delivery. This survives a
  /// failed model call/append/audit plus a wall-clock rewind and a restart.
  Future<_ConsumedSlot?> _consume(
    Tx tx,
    Map<String, Object?> candidate,
    DateTime high,
  ) async {
    final owner = candidate['owner_id']! as String;
    final ai = AiId.parse(candidate['ai_profile_id']! as String);
    final row = await _settingsRow(tx, owner, ai);
    if (row == null ||
        row['revision'] != candidate['revision'] ||
        row['due_at'] != candidate['due_at']) {
      return null;
    }
    final now = clock.now().toUtc();
    final offset = row['offset_minutes']! as int;
    final slot = (nominal: _at(row['nominal_at'])!, due: _at(row['due_at'])!);
    final priorCutoff = _at(row['observed_through'])!;
    final cutoff = _later(_later(now, high), priorCutoff);
    final next = _nextAfter(
      cutoff,
      localMinute: row['local_minute']! as int,
      offset: offset,
      quietStart: row['quiet_start']! as int,
      quietEnd: row['quiet_end']! as int,
    );
    final nextDueAt = next.due.millisecondsSinceEpoch;
    final observedThrough = cutoff.millisecondsSinceEpoch;
    await tx.execute(
      '''
UPDATE owner_model_proactive SET nominal_at=?,due_at=?,observed_through=? WHERE owner_id=? AND ai_profile_id=?''',
      [
        next.nominal.millisecondsSinceEpoch,
        nextDueAt,
        observedThrough,
        owner,
        ai.value,
      ],
    );
    if (!slot.nominal.isAfter(priorCutoff) || now.isBefore(high)) return null;
    return (
      owner: owner,
      ai: ai,
      revision: row['revision']! as int,
      slot: slot,
      observedThrough: observedThrough,
      nextDueAt: nextDueAt,
    );
  }

  /// Short recheck plus model call. No usage is reserved or settled here; the
  /// final append transaction rechecks everything again. Null means silent skip.
  /// Selects the system turns for one proactive attempt.
  ///
  /// Exposed for deterministic tests; it touches no delivery state. When the
  /// optional life bridge is injected but has neither a daily plan item nor a
  /// due follow-up (`contextFor` null/empty), this falls back to the honest
  /// base instruction instead of aborting: a host booted right before the slot
  /// can otherwise silently lose the only proactive message of the day. The
  /// base instruction never claims plan facts; plan/follow-up data, when
  /// present, always wins.
  Future<({List<ChatTurn> turns, String? followupId})> composeTurns({
    required String ownerId,
    required AiId ai,
    required DateTime now,
    RequestTimeSnapshot? snapshot,
  }) async {
    List<ChatTurn> withTime(List<ChatTurn> base) => snapshot == null
        ? base
        : <ChatTurn>[
            ...base,
            ChatTurn(
              role: 'user',
              content: renderRequestTimeTail(
                snapshot,
                channel: RequestChannel.proactive,
              ),
            ),
          ];
    final life = lifeContext;
    if (life == null) {
      return (
        turns: withTime(const [ChatTurn(role: 'system', content: _prompt)]),
        followupId: null,
      );
    }
    final context = await life.contextFor(ownerId: ownerId, ai: ai, now: now);
    if (context != null && !context.isEmpty) {
      return (
        turns: withTime([ChatTurn(role: 'system', content: _lifePrompt(context))]),
        followupId: context.followupId,
      );
    }
    return (
      turns: withTime(const [ChatTurn(role: 'system', content: _prompt)]),
      followupId: null,
    );
  }

  Future<({String text, String? followupId})?> _compose(
    _ConsumedSlot consumed, {
    required DateTime observed,
  }) async {
    final dispatch = await database.transaction(
      (tx) => _recheck(tx, consumed, observed),
    );
    if (dispatch == null) return null;
    final life = lifeContext;
    final requestId = life == null
        ? 'mp_${consumed.owner}/${consumed.ai.value}/${dispatch.day}'
        : 'mp_${consumed.owner}/${consumed.ai.value}/${dispatch.day}/${consumed.slot.nominal.millisecondsSinceEpoch}';
    // R3/T1: fix the request time at the observed slot instant and reuse the
    // rechecked grant/offset/delivery evidence. The snapshot is captured before
    // generation so a slow model cannot drift its local date or interval.
    RequestTimeSnapshot? snapshot;
    final requestClock = requestTimeClock;
    if (requestClock != null) {
      snapshot = requestClock.captureAt(
        observed,
        RequestTimeInputs(
          scope: dispatch.grant.conversationId,
          requestId: requestId,
          utcOffsetMinutes: dispatch.zone.offset.inMinutes,
          lastMessageAtUtc: dispatch.lastMessageAt,
          lastDeliveredAtUtc: dispatch.lastDeliveredAt,
          authorizationVersion: dispatch.grant.revision,
          authorizationSource: 'owner_ai_direct_grant',
        ),
      );
    }
    final selected = await composeTurns(
      ownerId: consumed.owner,
      ai: consumed.ai,
      now: observed,
      snapshot: snapshot,
    );
    final turns = selected.turns;
    final followupId = selected.followupId;
    final result = await chat(
      ownerId: consumed.owner,
      ai: consumed.ai,
      turns: turns,
      requestId: requestId,
      layer: BudgetLayer.b3Proactive,
      context: TrustedChatContext(
        initiator: AccountId.parse(consumed.owner),
        conversationKind: ChatConversationKind.private,
        scopeKey: dispatch.grant.conversationId,
      ),
      maxTokens: maxTokens,
    );
    if (result.isErr) return null;
    final text = result.value.text;
    if (text.trim().isEmpty ||
        !_wellFormed(text) ||
        utf8.encode(text).length > _maxBodyBytes) {
      return null;
    }
    return (text: text, followupId: followupId);
  }

  String _lifePrompt(ProactiveMessageContext context) {
    final buffer = StringBuffer()
      ..writeln('你在给主人发一条主动消息。不要发固定问候，要从她今天正在做的事，或者一条跟主人有关的待跟进里，自然地说一句。')
      ..writeln('只写一句中文，不超过 60 字，不提系统/记忆/历史，不编造事实。');
    if (context.planScene != null) {
      buffer.writeln('今天她的事：${context.planScene}');
    }
    if (context.followupWhat != null) {
      buffer.writeln('可以问主人这件事的结果：${context.followupWhat}（只自然地问一句，不要替她回答）。');
    }
    if (context.worldScene != null) {
      // 世界快照（事实/派生/意向/未知四级，自带措辞纪律）作为接地参考；
      // 房间/家具/在场者只能引用快照列出的内容，未知与近似不得当事实。
      buffer
        ..writeln()
        ..writeln(context.worldScene!);
    }
    if (context.planScene != null && context.followupWhat != null) {
      buffer.writeln('优先问她待跟进的事；如果不合适就说今天的事。');
    }
    return buffer.toString();
  }

  /// Recheck the live grant, level, global stop, quiet window, B3 budget day and
  /// interval watermark. Returns null when the slot must be skipped silently.
  Future<_Dispatch?> _recheck(
    Tx tx,
    _ConsumedSlot consumed,
    DateTime observed,
  ) async {
    final (:owner, :ai, :revision, :slot, :observedThrough, :nextDueAt) =
        consumed;
    final row = await _settingsRow(tx, owner, ai);
    if (row == null ||
        row['revision'] != revision ||
        row['due_at'] != nextDueAt ||
        row['observed_through'] != observedThrough) {
      return null;
    }
    final account = await _ownedAi(tx, owner, ai);
    final grant = account == null ? null : await _pair(tx, owner, ai, account);
    final global = await _stop(tx, owner);
    if (global.blocked ||
        !_eligible(await _level(tx, owner, ai)) ||
        !_matches(row, grant)) {
      return null;
    }
    final now = clock.now().toUtc();
    final quietStart = row['quiet_start']! as int;
    final quietEnd = row['quiet_end']! as int;
    final quiet = _quiet(quietStart, quietEnd);
    final zone = UserTimeZone(Duration(minutes: row['offset_minutes']! as int));
    final day = dayKey(zone.toLocalWall(now));
    if (now.isBefore(observed) ||
        now.isBefore(_at(observedThrough)!) ||
        now.difference(slot.due) > _maxObservationGap ||
        quiet.containsWall(zone.toLocalWall(now))) {
      return null;
    }
    final budgetDay = await _budget(tx, owner, ai, now);
    if (budgetDay == null) return null;
    final intervalMinutes = row['interval_minutes']! as int;
    final delivery = await _delivery(tx, owner, account!);
    final lastAt = _at(delivery?['last_at']);
    DateTime? lastMessageAt;
    try {
      final latest = await tx.query(
        'SELECT sent_at FROM messages WHERE conversation_id=? '
        'ORDER BY seq DESC LIMIT 1',
        [row['conversation_id'] as String? ?? grant!.conversationId],
      );
      if (latest.length == 1) {
        final raw = latest.single['sent_at'];
        if (raw is String) lastMessageAt = DateTime.tryParse(raw)?.toUtc();
      }
    } catch (_) {
      lastMessageAt = null;
    }
    if (lastAt != null &&
        now.difference(lastAt) < Duration(minutes: intervalMinutes)) {
      return null;
    }
    if (lifeContext != null &&
        !await _lifeAllows(
          tx,
          conversationId:
              row['conversation_id'] as String? ?? grant!.conversationId,
          aiAccountId: grant!.aiAccountId,
          zone: zone,
          now: now,
          dailyLimit: row['daily_limit'] as int? ?? 3,
        )) {
      return null;
    }
    return (
      grant: grant!,
      budgetDay: budgetDay,
      zone: zone,
      day: day,
      intervalMinutes: intervalMinutes,
      quietStart: quietStart,
      quietEnd: quietEnd,
      lastDeliveredAt: lastAt,
      lastMessageAt: lastMessageAt,
    );
  }

  Future<bool> _deliver(
    Tx tx,
    _ConsumedSlot consumed,
    String text, {
    required DateTime observed,
  }) async {
    final dispatch = await _recheck(tx, consumed, observed);
    if (dispatch == null) return false;
    final owner = consumed.owner;
    final ai = consumed.ai;
    final grant = dispatch.grant;
    final budgetDay = dispatch.budgetDay;
    final zone = dispatch.zone;
    final day = dispatch.day;
    final quietStart = dispatch.quietStart;
    final quietEnd = dispatch.quietEnd;
    final now = clock.now().toUtc();
    final quiet = _quiet(quietStart, quietEnd);
    // A slow model call or a queued gate check cannot push the actual append
    // outside the observed finite slot or into another civil (or budget) day.
    final publishing = clock.now().toUtc();
    final wall = zone.toLocalWall(publishing);
    if (publishing.isBefore(now) ||
        publishing.difference(consumed.slot.due) > _maxObservationGap ||
        dayKey(wall) != day ||
        quiet.containsWall(wall) ||
        dayKey(publishing.add(Duration(minutes: budgetDay.offsetMinutes))) !=
            budgetDay.date) {
      return false;
    }
    final appended = await messages.appendInTransaction(
      tx,
      conversationId: grant.conversationId,
      senderId: grant.aiAccountId,
      clientMsgId: lifeContext == null
          ? 'mp_$owner/${ai.value}/$day'
          : 'mp_$owner/${ai.value}/$day/${consumed.slot.nominal.millisecondsSinceEpoch}',
      kind: MessageKind.text,
      body: {'text': text, 'source': 'owner_model_proactive'},
      // R3 M1: proactive delivery registers its visible event lane in the same
      // transaction as the slot/watermark/audit and never re-enters observers.
      origin: MessageOrigin.modelProactive,
    );
    if (appended.isErr || appended.value.duplicate) {
      throw const _DeliveryRollback();
    }
    final message = appended.value.message;
    final sentAt = message.sentAt;
    final sentWall = zone.toLocalWall(sentAt);
    if (sentAt.isBefore(publishing) ||
        sentAt.difference(consumed.slot.due) > _maxObservationGap ||
        dayKey(sentWall) != day ||
        quiet.containsWall(sentWall) ||
        dayKey(sentAt.add(Duration(minutes: budgetDay.offsetMinutes))) !=
            budgetDay.date) {
      throw const _DeliveryRollback();
    }
    await tx.execute(
      '''
INSERT INTO owner_model_proactive_delivery(owner_id,ai_account_id,last_at)
VALUES(?,?,?) ON CONFLICT(owner_id,ai_account_id) DO UPDATE SET
last_at=excluded.last_at''',
      [owner, grant.aiAccountId, sentAt.millisecondsSinceEpoch],
    );
    // No-body audit: only action/id/revision/time, never the generated text.
    await _audit(
      tx,
      sentAt,
      grant.aiAccountId,
      'owner_model_proactive.sent',
      'ai_profile',
      ai.value,
      {
        'messageId': message.messageId,
        'day': day,
        'revision': consumed.revision,
      },
    );
    return true;
  }

  bool _eligible(String? level) => level == 'L3' || level == 'L4';

  static const _revoke = '''UPDATE owner_model_proactive
SET revision=revision+1,chat_revision=NULL,conversation_id=NULL,nominal_at=NULL,due_at=NULL''';

  bool _matches(Map<String, Object?>? row, OwnerAiDirectGrant? grant) =>
      grant != null &&
      row?['chat_revision'] == grant.revision &&
      row?['conversation_id'] == grant.conversationId;

  Future<String?> _ownedAi(Tx tx, String owner, AiId ai) async =>
      (await tx.query(
            '''
SELECT p.account_id FROM ai_profile p
JOIN account a ON a.id=p.account_id AND a.kind='ai' AND a.disabled=0
JOIN ai_operator o ON o.ai_id=a.id AND o.operator_id=?
JOIN account h ON h.id=o.operator_id AND h.kind='human' AND h.disabled=0
WHERE p.id=?''',
            [owner, ai.value],
          )).singleOrNull?['account_id']
          as String?;

  Future<OwnerAiDirectGrant?> _pair(
    Tx tx,
    String owner,
    AiId ai,
    String account,
  ) async {
    final candidate = (await tx.query(
      '''
SELECT conversation_id FROM owner_ai_direct_grants g WHERE owner_account_id=? AND ai_profile_id=?
 AND NOT EXISTS(SELECT 1 FROM social_conversations s WHERE s.id=g.conversation_id)''',
      [owner, ai.value],
    )).singleOrNull;
    if (candidate == null) return null;
    final valid = await OwnerAiDirectConsent.resolveInTx(
      tx,
      ownerAccountId: owner,
      conversationId: candidate['conversation_id']! as String,
    );
    if (valid?.aiAccountId != account || valid?.aiProfileId != ai.value) {
      return null;
    }
    return valid;
  }

  Future<String?> _level(Tx tx, String owner, AiId ai) async =>
      (await tx.query(
            'SELECT level FROM ai_social_levels WHERE owner_id=? AND ai_profile_id=?',
            [owner, ai.value],
          )).singleOrNull?['level']
          as String?;

  Future<BudgetDay?> _budget(Tx tx, String owner, AiId ai, DateTime now) =>
      UsageMeter.forOwner(
        ownerId: owner,
        db: database,
        clock: clock,
        dayForClock: (_) =>
            throw StateError('Proactive must use the persisted budget offset'),
      ).ruleGreetingDayInTx(tx, ai, now);

  /// Diagnostics only: classify the existing B3 denial without changing the
  /// gate. Codes deliberately omit token amounts, providers, keys and request
  /// metadata. A malformed configuration is not equated with an absent one.
  Future<String> _budgetBlockReason(Tx tx, String owner, AiId ai) =>
      UsageMeter.forOwner(
        ownerId: owner,
        db: database,
        clock: clock,
        dayForClock: (_) =>
            throw StateError('Proactive must use the persisted budget offset'),
      ).ruleGreetingBlockReasonInTx(tx, ai);

  Future<({bool blocked, int revision})> _stop(Tx tx, String owner) async {
    final row = (await tx.query(
      'SELECT revision,blocked FROM owner_model_proactive_stops WHERE owner_id=?',
      [owner],
    )).singleOrNull;
    return (
      blocked: row?['blocked'] == 1,
      revision: row?['revision'] as int? ?? 0,
    );
  }

  Future<Map<String, Object?>?> _settingsRow(
    Tx tx,
    String owner,
    AiId ai,
  ) async => (await tx.query(
    'SELECT * FROM owner_model_proactive WHERE owner_id=? AND ai_profile_id=?',
    [owner, ai.value],
  )).singleOrNull;

  /// v2 courtesy rules, evaluated from actual conversation rows:
  /// - at most [dailyLimit] proactive messages per local day;
  /// - an unanswered proactive message blocks any further send that same day;
  /// - two consecutive local days with an unanswered message → wait for the
  ///   owner to speak first.
  Future<bool> _lifeAllows(
    Tx tx, {
    required String conversationId,
    required String aiAccountId,
    required UserTimeZone zone,
    required DateTime now,
    required int dailyLimit,
  }) async {
    final summary = await _summarize(
      tx,
      conversationId: conversationId,
      aiAccountId: aiAccountId,
      zone: zone,
      now: now,
    );
    if (summary.todaySends >= dailyLimit) return false;
    if (summary.todaySends > 0 && !summary.todayLastAnswered) return false;
    if (summary.trailingUnansweredDays >= 2) return false;
    return true;
  }

  /// Single read of the conversation for both courtesy and auto-adjust rules.
  /// Only machine-readable columns are read; no message body is decrypted.
  Future<_ConversationSummary> _summarize(
    Tx tx, {
    required String conversationId,
    required String aiAccountId,
    required UserTimeZone zone,
    required DateTime now,
  }) async {
    final rows = await tx.query(
      '''SELECT seq,sender_id,sent_at,client_msg_id FROM messages
WHERE conversation_id=? ORDER BY seq''',
      [conversationId],
    );
    final today = dayKey(zone.toLocalWall(now));
    final yesterday = dayKey(
      zone.toLocalWall(now).subtract(const Duration(days: 1)),
    );
    var ownerRepliedRecently = false;
    final sendsByDay = <String, List<int>>{};
    for (final row in rows) {
      final sender = row['sender_id'];
      final sentAt = DateTime.tryParse(row['sent_at'] as String? ?? '');
      if (sentAt == null) continue;
      final day = dayKey(zone.toLocalWall(sentAt.toUtc()));
      if (sender != aiAccountId && (day == today || day == yesterday)) {
        ownerRepliedRecently = true;
      }
      if (sender != aiAccountId) continue;
      final clientId = row['client_msg_id'];
      if (clientId is! String || !clientId.startsWith('mp_')) continue;
      sendsByDay.putIfAbsent(day, () => <int>[]).add(row['seq'] as int);
    }
    bool answeredAfter(int seq) => rows.any(
      (row) => (row['seq'] as int) > seq && row['sender_id'] != aiAccountId,
    );
    final todaySends = sendsByDay[today] ?? const <int>[];
    final days = sendsByDay.keys.toList()..sort();
    var trailing = 0;
    for (final day in days.reversed) {
      final sends = sendsByDay[day]!;
      if (answeredAfter(sends.last)) break;
      trailing++;
    }
    return _ConversationSummary(
      todaySends: todaySends.length,
      todayLastAnswered: todaySends.isEmpty || answeredAfter(todaySends.last),
      trailingUnansweredDays: trailing,
      ownerRepliedRecently: ownerRepliedRecently,
    );
  }

  Future<Map<String, Object?>?> _delivery(
    Tx tx,
    String owner,
    String aiAccount,
  ) async => (await tx.query(
    'SELECT last_at FROM owner_model_proactive_delivery WHERE owner_id=? AND ai_account_id=?',
    [owner, aiAccount],
  )).singleOrNull;

  Future<Failure?> _callerFailure(Tx tx, ProactiveCaller caller) async {
    if (caller.bearer.length != 22) {
      return const Failure(FailureCode.unauthenticated, 'Invalid credentials');
    }
    final rows = await tx.query(
      '''
SELECT a.kind FROM device d JOIN refresh_token r ON r.device_id=d.id
JOIN account a ON a.id=d.account_id AND a.disabled=0
WHERE d.id=? AND d.account_id=? AND d.access_hash=? AND d.access_expires>?''',
      [
        caller.device,
        caller.owner,
        sha256.convert(utf8.encode(caller.bearer)).toString(),
        clock.now().toUtc().millisecondsSinceEpoch,
      ],
    );
    if (rows.length != 1) {
      return const Failure(FailureCode.unauthenticated, 'Invalid credentials');
    }
    return rows.single['kind'] == 'human'
        ? null
        : const Failure(FailureCode.notFound, 'No model proactive settings');
  }

  Future<void> _audit(
    Tx tx,
    DateTime now,
    String actor,
    String action,
    String kind,
    String id,
    Map<String, Object?> meta,
  ) async {
    await tx.execute(
      'INSERT INTO audit_log (at,actor_id,action,target_kind,target_id,meta) VALUES(?,?,?,?,?,?)',
      [now.toIso8601String(), actor, action, kind, id, jsonEncode(meta)],
    );
  }
}

bool _valid(ProactiveUpdate update) {
  bool minute(int value) => value >= 0 && value < 1440;
  final offset = update.offsetMinutes;
  return update.expectedRevision >= 0 &&
      minute(update.localMinute) &&
      minute(update.quietStartMinute) &&
      minute(update.quietEndMinute) &&
      update.quietStartMinute != update.quietEndMinute &&
      update.intervalMinutes >= 60 &&
      update.intervalMinutes <= 10080 &&
      (offset == null || (offset >= -840 && offset <= 840)) &&
      (update.enabled
          ? offset != null &&
                (update.expectedChatRevision ?? -1) >= 0 &&
                (update.expectedGlobalRevision ?? -1) >= 0
          : update.expectedChatRevision == null &&
                update.expectedGlobalRevision == null);
}

bool _validSelfAdjustment(ProactiveSettingsSnapshot value) {
  bool minute(int raw) => raw >= 0 && raw < 1440;
  final offset = value.offsetMinutes;
  final quiet = (value.quietEndMinute - value.quietStartMinute + 1440) % 1440;
  return minute(value.localMinute) &&
      minute(value.quietStartMinute) &&
      minute(value.quietEndMinute) &&
      value.quietStartMinute != value.quietEndMinute &&
      value.intervalMinutes >= 60 &&
      value.intervalMinutes <= 1440 &&
      value.dailyLimit >= 1 &&
      value.dailyLimit <= 3 &&
      quiet >= 360 &&
      (offset == null || (offset >= -840 && offset <= 840));
}

bool _wellFormed(String text) {
  for (var i = 0; i < text.length; i++) {
    final unit = text.codeUnitAt(i);
    if (unit >= 0xd800 && unit <= 0xdbff) {
      if (++i >= text.length) return false;
      final low = text.codeUnitAt(i);
      if (low < 0xdc00 || low > 0xdfff) return false;
    } else if (unit >= 0xdc00 && unit <= 0xdfff) {
      return false;
    }
  }
  return true;
}

DateTime? _at(Object? ms) =>
    ms is int ? DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true) : null;
DateTime _later(DateTime a, DateTime b) => a.isAfter(b) ? a : b;
SilentWindow _quiet(int start, int end) => SilentWindow(
  start: LocalTime(start ~/ 60, start % 60),
  end: LocalTime(end ~/ 60, end % 60),
);

_Slot _nextAfter(
  DateTime cutoff, {
  required int localMinute,
  required int offset,
  required int quietStart,
  required int quietEnd,
}) {
  final zone = UserTimeZone(Duration(minutes: offset));
  final wall = zone.toLocalWall(cutoff);
  var nominal = DateTime.utc(
    wall.year,
    wall.month,
    wall.day,
  ).add(Duration(minutes: localMinute));
  if (!nominal.isAfter(wall)) nominal = nominal.add(OwnerModelProactive._day);
  return (
    nominal: zone.toInstant(nominal),
    due: zone.toInstant(_quiet(quietStart, quietEnd).deferToEnd(nominal)),
  );
}

Result<Map<String, Object?>> _hidden() =>
    err(FailureCode.notFound, 'AI not found');
Result<Map<String, Object?>> _changed() =>
    err(FailureCode.conflict, 'Model proactive consent or eligibility changed');
Result<Map<String, Object?>> _invalid() =>
    err(FailureCode.invalidArgument, 'Invalid model proactive settings');

final class _DeliveryRollback implements Exception {
  const _DeliveryRollback();
}

/// Aggregate conversation facts used by courtesy and auto-adjust rules.
final class _ConversationSummary {
  const _ConversationSummary({
    required this.todaySends,
    required this.todayLastAnswered,
    required this.trailingUnansweredDays,
    required this.ownerRepliedRecently,
  });

  final int todaySends;
  final bool todayLastAnswered;
  final int trailingUnansweredDays;
  final bool ownerRepliedRecently;
}

/// One bounded autonomous adjustment planned from the conversation state.
final class _AutoAdjustPlan {
  const _AutoAdjustPlan({
    required this.revision,
    required this.dailyLimit,
    required this.intervalMinutes,
    required this.reason,
  });

  final int revision;
  final int dailyLimit;
  final int? intervalMinutes;
  final String reason;
}
