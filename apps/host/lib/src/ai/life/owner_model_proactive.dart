import 'dart:async';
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
import '../../storage/cipher.dart';
import '../../storage/message_append_port.dart';
import '../../storage/database.dart';
import 'proactive_history.dart';
import 'proactive_life_context.dart';
import 'proactive_slots.dart';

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

/// Everything generation needs, captured in one read transaction after the
/// claim: live grant, offset zone, observed instant and T1 request snapshot.
final class _GenerationPlan {
  const _GenerationPlan({
    required this.owner,
    required this.ai,
    required this.grant,
    required this.zone,
    required this.observed,
    required this.snapshot,
  });
  final String owner;
  final AiId ai;
  final OwnerAiDirectGrant grant;
  final UserTimeZone zone;
  final DateTime observed;
  final RequestTimeSnapshot? snapshot;
}

final class _Defer {
  const _Defer(this.dueAt, this.reason);
  final DateTime dueAt;
  final String reason;
}

final class _Prepared {
  const _Prepared.plan(this.plan) : terminal = null, defer = null;
  const _Prepared.terminal(this.terminal) : plan = null, defer = null;
  _Prepared.defer(DateTime dueAt, String reason)
    : plan = null,
      terminal = null,
      defer = _Defer(dueAt, reason);
  final _GenerationPlan? plan;
  final String? terminal;
  final _Defer? defer;
}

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
    this.cipher,
    this.accountQuota,
    this.executor = 'host',
  });

  /// R3/T1: optional request-level clock snapshot. Null keeps the legacy turns
  /// byte-identical; production composition injects one shared clock.
  final RequestTimeClock? requestTimeClock;

  /// R3/T2: column cipher used to retain a generated body sealed across a
  /// quiet deferral. Without it, a body is not retained and a deferral simply
  /// regenerates on the next claim.
  final ColumnCipher? cipher;

  /// Optional account-level cap across every AI of the owner. Null keeps the
  /// historical behavior (no account-wide product limit); AI and channel
  /// limits are always intersected with it when present.
  final ProactiveQuotaRule? accountQuota;
  final String executor;

  /// Hard bound on real generation attempts per slot. Transient provider
  /// failures retry within the validity window up to this many attempts; every
  /// attempt is metered separately from the single visible message.
  static const _maxGenerationAttempts = 3;

  /// R3/T2 lease for one model generation. A slow provider call renews it while
  /// in flight (see [_runClaim]); five minutes bounds a crashed executor.
  static const _leaseDuration = Duration(minutes: 5);

  late final ProactiveSlotEngine _engine = ProactiveSlotEngine(
    database: database,
    clock: clock,
    executor: executor,
    adapters: {ProactiveChannel.modelProactive: _ModelProactiveAdapter(this)},
    claimChannels: const {ProactiveChannel.modelProactive},
    cipher: cipher,
    requestClock: requestTimeClock,
    leaseDuration: _leaseDuration,
  );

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
  static const _day = Duration(days: 1);
  static const _maxBodyBytes = 512;
  static const _prompt = '给主人发一句简短主动问候，不要编造事实，不要提记忆或历史';
  static const _defaultLocalMinute = 540;
  static const _defaultQuietStart = 1380;
  static const _defaultQuietEnd = 480;
  static const _defaultIntervalMinutes = 1440;

  DateTime? _highWater;
  Future<int>? _running;
  bool? _modernSchema;

  /// Start a fresh observation horizon for this process. The durable scan
  /// watermark lives in `owner_model_proactive.observed_through`, so a restart
  /// rescans the valid range instead of silently skipping missed points.
  void beginObservation() {
    _highWater = clock.now().toUtc();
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
      await _engine.revokePlanInTx(
        tx,
        ownerId: owner,
        aiProfileId: ai.value,
        channel: ProactiveChannel.modelProactive,
        reason: 'plan_changed',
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
    await _engine.revokePlanInTx(
      tx,
      ownerId: owner,
      aiProfileId: ai.value,
      channel: ProactiveChannel.modelProactive,
      reason: 'plan_changed',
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

  /// Read-only courtesy probe for operations and tests: whether the proactive
  /// plan is switched on and not globally stopped. R3/T2 removed the unreplied
  /// stop and auto-throttle rules, so unanswered messages no longer close this
  /// probe; the live grant, level, quiet window, B3 budget and quotas are
  /// rechecked by the slot gate at claim and commit time.
  Future<Result<bool>> courtesyGate(ProactiveCaller caller, AiId ai) =>
      database.transaction((tx) async {
        final denied = await _callerFailure(tx, caller);
        if (denied != null) return Err(denied);
        final owner = caller.owner;
        final account = await _ownedAi(tx, owner, ai);
        if (account == null) {
          return err(FailureCode.notFound, 'AI not found');
        }
        final row = await _settingsRow(tx, owner, ai);
        final global = await _stop(tx, owner);
        return Ok(
          row?['conversation_id'] != null && !global.blocked,
        );
      });

  /// R3/T2 removed the old unreplied auto-throttle: two silent days no longer
  /// lower the daily limit and a recent reply no longer raises it. The bounded
  /// owner-visible [selfAdjust] API itself stays (guardrails, history, revert);
  /// only the automatic pre-poll invocation is gone.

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
    await _engine.revokePlanInTx(
      tx,
      ownerId: owner,
      aiProfileId: ai.value,
      channel: ProactiveChannel.modelProactive,
      reason: 'plan_changed',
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
      await _engine.revokePlanInTx(
        tx,
        ownerId: owner,
        channel: ProactiveChannel.modelProactive,
        reason: 'revoked',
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

  /// Coalesce timer overlap. R3/T2: every poll recovers expired leases,
  /// registers the plan points reached since the durable scan watermark in the
  /// same transaction, claims due slots with a lease generation, generates
  /// outside the transaction and commits the visible message together with its
  /// receipt, quota settlement, watermark, audit and M1 dispatch intent.
  Future<int> poll() {
    final running = _running;
    if (running != null) return running;
    final next = _poll().whenComplete(() => _running = null);
    _running = next;
    return next;
  }

  Future<int> _poll() async {
    final now = clock.now().toUtc();
    final high = _later(now, _highWater ?? now);
    _highWater = high;
    try {
      await _engine.recover();
      await _scanAndRegister(high);
    } catch (_) {
      // Registration is best effort per poll; the durable watermark only
      // advances inside the registration transaction, so nothing is skipped.
    }
    final claims = await _engine.claimDueSlots(now, 8);
    var sent = 0;
    for (final claim in claims) {
      try {
        sent += await _runClaim(claim);
      } catch (_) {
        // The commit transaction rolled back every side effect; the slot's
        // lease expires and a later poll can retry the same business key.
      }
    }
    return sent;
  }

  Future<void> _scanAndRegister(DateTime high) async {
    final rows = await database.query(
      '''SELECT * FROM owner_model_proactive
WHERE conversation_id IS NOT NULL AND offset_minutes IS NOT NULL
ORDER BY owner_id,ai_profile_id''',
    );
    for (final row in rows) {
      try {
        final owner = row['owner_id']! as String;
        final ai = row['ai_profile_id']! as String;
        final revision = row['revision']! as int;
        final offset = row['offset_minutes']! as int;
        final localMinute = row['local_minute']! as int;
        final quietStart = row['quiet_start']! as int;
        final quietEnd = row['quiet_end']! as int;
        final watermark = _at(row['observed_through']) ?? high;
        if (!high.isAfter(watermark)) continue;
        final points = _planPoints(
          owner: owner,
          ai: ai,
          revision: revision,
          offset: offset,
          localMinute: localMinute,
          quietStart: quietStart,
          quietEnd: quietEnd,
          from: watermark,
          through: high,
        );
        if (points.isEmpty) continue;
        await _engine.register(
          points,
          inSameTx: (tx) async {
            await tx.execute(
              '''UPDATE owner_model_proactive SET observed_through=?
WHERE owner_id=? AND ai_profile_id=? AND revision=? AND observed_through<?''',
              [high.millisecondsSinceEpoch, owner, ai, revision, high.millisecondsSinceEpoch],
            );
          },
        );
      } catch (_) {
        // One malformed row never blocks other owners.
      }
    }
  }

  /// Runs one claimed slot: reuse a sealed body if a quiet deferral kept one,
  /// otherwise open a new attempt, generate outside any transaction, record the
  /// attempt and outcome, then commit under a renewed lease.
  Future<int> _runClaim(ProactiveClaim claim) async {
    final engine = _engine;
    final slot = claim.slot;
    var body = await engine.reusableBody(claim.lease);
    String? followupRef;
    if (body == null) {
      final prepared = await database.transaction(
        (tx) => _prepareGeneration(tx, slot),
      );
      if (prepared.terminal != null) {
        final attempt = await engine.beginAttempt(claim.lease);
        await engine.finishAttempt(
          claim.lease,
          attempt.attemptNo,
          _attemptOutcomeForTerminal(prepared.terminal!),
          failureCode: prepared.terminal,
        );
        await engine.commitDelivery(claim.lease, 'terminal:${prepared.terminal}');
        return 0;
      }
      if (prepared.defer != null) {
        final attempt = await engine.beginAttempt(claim.lease);
        await engine.finishAttempt(
          claim.lease,
          attempt.attemptNo,
          ProactiveAttemptOutcome.deferred,
          failureCode: prepared.defer!.reason,
        );
        await engine.retryLater(
          claim.lease,
          prepared.defer!.dueAt,
          prepared.defer!.reason,
          outcome: ProactiveAttemptOutcome.deferred,
        );
        return 0;
      }
      final plan = prepared.plan!;
      final attempt = await engine.beginAttempt(claim.lease);
      await engine.markCallIssued(claim.lease, attempt.attemptNo);
      final requestId =
          attempt.requestId ?? 'mp_${slot.slotId.substring(3)}_${attempt.attemptNo}';
      final selected = await composeTurns(
        ownerId: plan.owner,
        ai: plan.ai,
        now: plan.observed,
        snapshot: plan.snapshot,
      );
      final result = await () async {
        // A slow provider call keeps its lease alive while in flight; renewal
        // fails harmlessly once the lease is gone and the commit recheck then
        // refuses to send.
        final keepAlive = Timer.periodic(const Duration(seconds: 60), (_) {
          unawaited(engine.renewLease(claim.lease));
        });
        try {
          return await chat(
            ownerId: plan.owner,
            ai: plan.ai,
            turns: selected.turns,
            requestId: requestId,
            layer: BudgetLayer.b3Proactive,
            context: TrustedChatContext(
              initiator: AccountId.parse(plan.owner),
              conversationKind: ChatConversationKind.private,
              scopeKey: plan.grant.conversationId,
            ),
            maxTokens: maxTokens,
          );
        } finally {
          keepAlive.cancel();
        }
      }();
      if (result.isErr) {
        final code = result.failureOrNull!.code;
        if (code == FailureCode.modelUnavailable ||
            code == FailureCode.budgetExhausted) {
          final reason = code == FailureCode.budgetExhausted
              ? 'budget'
              : 'model_unavailable';
          await engine.finishAttempt(
            claim.lease,
            attempt.attemptNo,
            _attemptOutcomeForTerminal(reason),
            failureCode: code.name,
            usageState: ProactiveUsageState.unknown,
          );
          await engine.commitDelivery(claim.lease, 'terminal:$reason');
          return 0;
        }
        // A transient provider failure is retried a bounded number of times
        // inside the slot's validity window; each real call is its own attempt.
        await engine.finishAttempt(
          claim.lease,
          attempt.attemptNo,
          ProactiveAttemptOutcome.failed,
          failureCode: code.name,
          usageState: ProactiveUsageState.unknown,
        );
        if (attempt.attemptNo >= _maxGenerationAttempts) {
          await engine.commitDelivery(claim.lease, 'terminal:failed');
          return 0;
        }
        final now = clock.now().toUtc();
        final retryAt = now.add(Duration(minutes: 2 * attempt.attemptNo));
        await engine.retryLater(
          claim.lease,
          retryAt,
          'model_failed',
          outcome: ProactiveAttemptOutcome.failed,
        );
        return 0;
      }
      final text = result.value.text;
      if (text.trim().isEmpty ||
          !_wellFormed(text) ||
          utf8.encode(text).length > _maxBodyBytes) {
        await engine.finishAttempt(
          claim.lease,
          attempt.attemptNo,
          ProactiveAttemptOutcome.invalid,
          failureCode: 'invalid_output',
          usageState: ProactiveUsageState.settled,
        );
        await engine.commitDelivery(claim.lease, 'terminal:failed');
        return 0;
      }
      await engine.finishAttempt(
        claim.lease,
        attempt.attemptNo,
        ProactiveAttemptOutcome.generated,
        generatedBody: text,
        followupRef: selected.followupId,
        usageState: ProactiveUsageState.settled,
      );
      body = text;
      followupRef = selected.followupId;
    } else {
      followupRef = (await engine.reusableAttempt(claim.lease))?.followupRef;
    }
    // Renew before the commit so a slow model that crossed its original lease
    // can still commit; a lost lease may only leave the recorded usage.
    final renewed = await engine.renewLease(claim.lease);
    if (!renewed) return 0;
    final receipt = await engine.commitDelivery(claim.lease, body);
    if (receipt.messageId == null) return 0;
    if (followupRef != null && lifeContext != null) {
      try {
        await lifeContext!.markFollowupAsked(
          ownerId: slot.ownerId,
          ai: AiId.parse(slot.aiProfileId),
          followupId: followupRef,
        );
      } catch (_) {
        // A follow-up marker failure never replays or undelivers the
        // already-computed message.
      }
    }
    return 1;
  }

  /// Read-only preparation before generation: rechecks every current permit
  /// and captures the T1 request-time snapshot at the observed instant.
  Future<_Prepared> _prepareGeneration(Tx tx, ProactiveSlot slot) async {
    final owner = slot.ownerId;
    final ai = AiId.parse(slot.aiProfileId);
    final row = await _settingsRow(tx, owner, ai);
    final account = await _ownedAi(tx, owner, ai);
    final grant = account == null ? null : await _pair(tx, owner, ai, account);
    final global = await _stop(tx, owner);
    if (row == null ||
        row['revision'] != slot.planRevision ||
        global.blocked ||
        !_eligible(await _level(tx, owner, ai)) ||
        !_matches(row, grant)) {
      return const _Prepared.terminal('revoked');
    }
    final now = clock.now().toUtc();
    final quiet = _quiet(row['quiet_start']! as int, row['quiet_end']! as int);
    final zone = UserTimeZone(Duration(minutes: row['offset_minutes']! as int));
    final wall = zone.toLocalWall(now);
    if (quiet.containsWall(wall)) {
      return _Prepared.defer(
        zone.toInstant(quiet.deferToEnd(wall)),
        'quiet',
      );
    }
    final budgetDay = await _budget(tx, owner, ai, now);
    if (budgetDay == null) {
      final reason = await _budgetBlockReason(tx, owner, ai);
      return _Prepared.terminal('budget:$reason');
    }
    final liveGrant = grant!;
    final delivery = await _delivery(tx, owner, account!);
    final lastAt = _at(delivery?['last_at']);
    DateTime? lastMessageAt;
    try {
      final latest = await tx.query(
        'SELECT sent_at FROM messages WHERE conversation_id=? '
        'ORDER BY seq DESC LIMIT 1',
        [liveGrant.conversationId],
      );
      if (latest.length == 1) {
        final raw = latest.single['sent_at'];
        if (raw is String) lastMessageAt = DateTime.tryParse(raw)?.toUtc();
      }
    } catch (_) {
      lastMessageAt = null;
    }
    final requestId =
        _engine.previewRequestId(slot, slot.attemptCount + 1) ??
        'mp_${slot.slotId.substring(3)}_${slot.attemptCount + 1}';
    RequestTimeSnapshot? snapshot;
    final requestClock = requestTimeClock;
    if (requestClock != null) {
      snapshot = requestClock.captureAt(
        now,
        RequestTimeInputs(
          scope: liveGrant.conversationId,
          requestId: requestId,
          utcOffsetMinutes: zone.offset.inMinutes,
          lastMessageAtUtc: lastMessageAt,
          lastDeliveredAtUtc: lastAt,
          authorizationVersion: liveGrant.revision,
          authorizationSource: 'owner_ai_direct_grant',
        ),
      );
    }
    return _Prepared.plan(
      _GenerationPlan(
        owner: owner,
        ai: ai,
        grant: liveGrant,
        zone: zone,
        observed: now,
        snapshot: snapshot,
      ),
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


final class _ModelProactiveAdapter implements ProactiveChannelAdapter {
  _ModelProactiveAdapter(this.service);
  final OwnerModelProactive service;

  @override
  Future<ProactiveGateDecision> gateInTx(
    Tx tx,
    ProactiveSlot slot, {
    required bool commit,
  }) async {
    final owner = slot.ownerId;
    final ai = AiId.parse(slot.aiProfileId);
    final row = await service._settingsRow(tx, owner, ai);
    if (row == null || row['revision'] != slot.planRevision) {
      return const ProactiveGateTerminal('revoked');
    }
    final account = await service._ownedAi(tx, owner, ai);
    final grant = account == null
        ? null
        : await service._pair(tx, owner, ai, account);
    final global = await service._stop(tx, owner);
    if (global.blocked ||
        !service._eligible(await service._level(tx, owner, ai)) ||
        !service._matches(row, grant)) {
      return const ProactiveGateTerminal('revoked');
    }
    final now = service.clock.now().toUtc();
    final zone = UserTimeZone(Duration(minutes: row['offset_minutes']! as int));
    final quiet = _quiet(row['quiet_start']! as int, row['quiet_end']! as int);
    final wall = zone.toLocalWall(now);
    if (quiet.containsWall(wall)) {
      return ProactiveGateDefer(zone.toInstant(quiet.deferToEnd(wall)), 'quiet');
    }
    final budgetDay = await service._budget(tx, owner, ai, now);
    if (budgetDay == null) {
      final reason = await service._budgetBlockReason(tx, owner, ai);
      return ProactiveGateTerminal('budget:$reason');
    }
    final dailyLimit = row['daily_limit'] as int? ?? 3;
    final interval = row['interval_minutes']! as int;
    return ProactiveGateAllow(
      quotas: [
        if (service.accountQuota != null) service.accountQuota!,
        // Shared admission for the AI across both proactive channels: at most
        // one visible proactive message per AI per 24h, so enabling both a rule
        // greeting and the model proactive can never double-send the same day.
        ProactiveQuotaRule(
          scope: ProactiveQuotaScope.ai,
          scopeKey: ai.value,
          limit: 1,
          cooldown: const Duration(hours: 24),
        ),
        ProactiveQuotaRule(
          scope: ProactiveQuotaScope.channel,
          scopeKey: ProactiveChannel.modelProactive,
          limit: dailyLimit,
          cooldown: Duration(minutes: interval),
        ),
      ],
    );
  }

  @override
  Future<ProactiveAppendResult> appendInTx(
    Tx tx,
    ProactiveSlot slot, {
    required String? body,
    required int attemptNo,
  }) async {
    final owner = slot.ownerId;
    final ai = AiId.parse(slot.aiProfileId);
    final account = await service._ownedAi(tx, owner, ai);
    final grant = account == null
        ? null
        : await service._pair(tx, owner, ai, account);
    final row = await service._settingsRow(tx, owner, ai);
    if (account == null || grant == null || row == null || body == null) {
      throw StateError('Model proactive plan changed before append');
    }
    final zone = UserTimeZone(Duration(minutes: row['offset_minutes']! as int));
    final appended = await service.messages.appendInTransaction(
      tx,
      conversationId: grant.conversationId,
      senderId: account,
      clientMsgId: proactiveClientMsgId(
        ProactiveChannel.modelProactive,
        slot.slotId,
      ),
      kind: MessageKind.text,
      body: {'text': body, 'source': 'owner_model_proactive'},
      // R3 M1: register the visible event lane inside the same transaction as
      // the slot, receipt, watermark, quota and audit; never enters observers.
      origin: MessageOrigin.modelProactive,
    );
    if (appended.isErr) {
      throw StateError('Model proactive append failed');
    }
    final message = appended.value.message;
    final sentAt = message.sentAt;
    final day = dayKey(zone.toLocalWall(sentAt));
    await tx.execute(
      '''
INSERT INTO owner_model_proactive_delivery(owner_id,ai_account_id,last_at)
VALUES(?,?,?) ON CONFLICT(owner_id,ai_account_id) DO UPDATE SET
last_at=excluded.last_at''',
      [owner, grant.aiAccountId, sentAt.millisecondsSinceEpoch],
    );
    // No-body audit: only action/id/revision/time, never the generated text.
    await service._audit(
      tx,
      sentAt,
      grant.aiAccountId,
      'owner_model_proactive.sent',
      'ai_profile',
      ai.value,
      {
        'messageId': message.messageId,
        'day': day,
        'revision': slot.planRevision,
      },
    );
    return ProactiveAppendResult(
      messageId: message.messageId,
      duplicate: appended.value.duplicate,
    );
  }

  @override
  String? requestIdFor(ProactiveSlot slot, int attemptNo) =>
      'mp_${slot.slotId.substring(3)}_$attemptNo';
}

/// Plan points reached in `(from, through]` for a daily local-minute plan.
/// `validUntil` is the next point's due instant: a cross-day rescan therefore
/// expires older points and keeps only the newest still valid slot.
List<ProactivePlanPoint> _planPoints({
  required String owner,
  required String ai,
  required int revision,
  required int offset,
  required int localMinute,
  required int quietStart,
  required int quietEnd,
  required DateTime from,
  required DateTime through,
}) {
  final zone = UserTimeZone(Duration(minutes: offset));
  final quiet = _quiet(quietStart, quietEnd);
  final fromDay = zone.toLocalWall(from);
  final throughDay = zone.toLocalWall(through);
  final points = <ProactivePlanPoint>[];
  var day = DateTime.utc(fromDay.year, fromDay.month, fromDay.day);
  final last = DateTime.utc(throughDay.year, throughDay.month, throughDay.day);
  var guard = 0;
  while (!day.isAfter(last) && guard++ < 400) {
    final nominalWall = day.add(Duration(minutes: localMinute));
    final nominal = zone.toInstant(nominalWall);
    if (nominal.isAfter(from) && !nominal.isAfter(through)) {
      final due = zone.toInstant(quiet.deferToEnd(nominalWall));
      final nextDue = zone.toInstant(
        quiet.deferToEnd(
          day.add(const Duration(days: 1)).add(Duration(minutes: localMinute)),
        ),
      );
      points.add(
        ProactivePlanPoint(
          ownerId: owner,
          aiProfileId: ai,
          channel: ProactiveChannel.modelProactive,
          planId: 'owner_ai',
          localDay: dayKey(nominalWall),
          planSlot: localMinute,
          nominalAt: nominal,
          dueAt: due,
          validUntil: nextDue,
          planRevision: revision,
        ),
      );
    }
    day = day.add(const Duration(days: 1));
  }
  return points;
}

String _attemptOutcomeForTerminal(String reason) {
  if (reason.startsWith('budget')) return ProactiveAttemptOutcome.budget;
  if (reason.startsWith('model_unavailable')) {
    return ProactiveAttemptOutcome.modelUnavailable;
  }
  if (reason.startsWith('quota')) return ProactiveAttemptOutcome.quota;
  if (reason.startsWith('expired') || reason.endsWith('beyond_validity')) {
    return ProactiveAttemptOutcome.expired;
  }
  if (reason.startsWith('superseded')) return ProactiveAttemptOutcome.superseded;
  if (reason.startsWith('cancelled')) return ProactiveAttemptOutcome.cancelled;
  if (reason.startsWith('revoked') || reason.startsWith('plan_changed')) {
    return ProactiveAttemptOutcome.revoked;
  }
  return ProactiveAttemptOutcome.failed;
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

