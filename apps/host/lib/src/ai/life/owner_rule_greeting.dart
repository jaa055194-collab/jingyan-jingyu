import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import '../../models/usage_meter.dart';
import '../../social/owner_ai_direct_consent.dart';
import '../../storage/database.dart';
import '../../storage/message_append_port.dart';
import '../../storage/owner_ai_time_zones.dart';
import 'proactive_history.dart';
import 'proactive_schedule_time.dart';
import 'proactive_slots.dart';

/// Trusted route context; the caller's bearer, account and device are checked
/// together against current storage inside each settings transaction.
typedef GreetingCaller = ({String owner, String device, String bearer});

typedef GreetingUpdate = ({
  int expectedRevision,
  bool enabled,
  int localMinute,
  int? offsetMinutes,
  int quietStartMinute,
  int quietEndMinute,
  int? expectedChatRevision,
  int? expectedGlobalRevision,
  // R3/T3: optional shared IANA zone. `timeZoneIdSpecified` distinguishes an
  // absent key (old client: keep the current zone) from an explicit null
  // (clear back to the legacy offset). The zone is shared with the model
  // proactive for the same (owner, AI).
  String? timeZoneId,
  bool timeZoneIdSpecified,
});

typedef _Slot = ({DateTime nominal, DateTime due});

/// Fixed, local, owner-only greeting. It receives no inbound events, reads no
/// conversational context and performs no model work. Only the live module
/// controls polling; no settings route dispatches a message.
///
/// R3/T2: the greeting is now registered as a durable plan point, claimed with
/// a lease generation, and committed together with its M1 dispatch intent,
/// send watermark, quota settlement and audit. The old "observed then consumed"
/// cursor semantics are gone: a missed point is still sent when the host
/// rescans inside its validity window, while older points expire as terminal
/// receipts and can never be replayed.
final class OwnerRuleGreeting {
  OwnerRuleGreeting({
    required this.database,
    required this.messages,
    required this.clock,
    this.accountQuota,
    this.executor = 'host',
    this.proactiveHistory,
  });

  final Database database;
  final MessageTxAppender messages;
  final Clock clock;

  /// R3/T3: optional model-proactive history store. A zone switch made from
  /// the rule-greeting settings also retimes the model plan; when injected,
  /// that retime is recorded in the model's settings history too.
  final ProactiveHistoryStore? proactiveHistory;

  /// Optional account-level cap across every AI of the owner. Null keeps the
  /// historical behavior (no account-wide product limit); the AI and channel
  /// limits below are always intersected with it when present.
  final ProactiveQuotaRule? accountQuota;
  final String executor;

  static const pollInterval = Duration(seconds: 10);
  static const _text = '【规则问候】你好，愿你今天顺利。';

  late final ProactiveSlotEngine _engine = ProactiveSlotEngine(
    database: database,
    clock: clock,
    executor: executor,
    adapters: {ProactiveChannel.ruleGreeting: _RuleGreetingAdapter(this)},
    claimChannels: const {ProactiveChannel.ruleGreeting},
  );

  DateTime? _highWater;
  Future<int>? _running;

  /// Start a fresh observation horizon for this process. The durable scan
  /// watermark lives in `owner_rule_greetings.observed_through`, so a restart
  /// rescans the valid range instead of silently skipping missed points.
  void beginObservation() {
    _highWater = clock.now().toUtc();
  }

  Future<Result<Map<String, Object?>>> settings(
    GreetingCaller caller,
    AiId ai, {
    GreetingUpdate? update,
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
    final budgetReady = await _budget(tx, owner, ai, now) != null;
    final row = await _settingsRow(tx, owner, ai);
    final delivery = await _delivery(tx, owner, account);
    final revision = row?['revision'] as int? ?? 0;
    var zone = await OwnerAiTimeZones.readInTx(tx, owner, ai.value);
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
      if (update.timeZoneIdSpecified) {
        // A zone switch shares one transaction with the plan write: zone
        // revision + slot revocation + watermark advance, never a replay.
        zone = await applyOwnerAiTimeZoneInTx(
          tx,
          owner: owner,
          ai: ai.value,
          originChannel: ProactiveChannel.ruleGreeting,
          timeZoneId: update.timeZoneId,
          offsetMinutes: update.offsetMinutes,
          now: now,
          cutoff: cutoff,
          engine: _engine,
          actor: owner,
          history: proactiveHistory,
        );
      }
      final resolver = OwnerAiTimeZones.resolverFor(
        zone,
        legacyOffsetMinutes: update.offsetMinutes ?? row?['offset_minutes'] as int?,
      );
      if (update.enabled && !resolver.isKnown) {
        // Enabling without any usable zone is refused rather than silently
        // scheduling against the host zone or a hard-coded offset.
        return _invalid();
      }
      if (update.enabled &&
          update.offsetMinutes == null &&
          resolver.timeZoneId == null) {
        // Legacy gate kept: without an authoritative IANA zone an enabled
        // plan still needs a reported offset (old clients keep their 400).
        return _invalid();
      }
      final _Slot? next = update.enabled
          ? proactiveNextAfter(
              resolver,
              cutoff,
              localMinute: update.localMinute,
              quietStart: update.quietStartMinute,
              quietEnd: update.quietEndMinute,
            )
          : null;
      // A plan change voids every outstanding slot and lease of this plan.
      await _engine.revokePlanInTx(
        tx,
        ownerId: owner,
        aiProfileId: ai.value,
        channel: ProactiveChannel.ruleGreeting,
        reason: 'plan_changed',
      );
      // Legacy CHECK compatibility: an enabled plan needs a non-null offset.
      // With an IANA zone and `offsetMinutes: null` the derived current offset
      // is stored while `offset_reported=0` keeps the echoed value null.
      final reportedOffset = update.offsetMinutes;
      final storedOffset =
          reportedOffset ??
          (resolver.timeZoneId != null
              ? resolver.offsetMinutesAt(now)
              : null);
      await tx.execute(
        '''
INSERT INTO owner_rule_greetings
(owner_id,ai_profile_id,revision,local_minute,offset_minutes,offset_reported,quiet_start,quiet_end,conversation_id,chat_revision,nominal_at,due_at,observed_through)
VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?) ON CONFLICT(owner_id,ai_profile_id) DO UPDATE SET
revision=excluded.revision,local_minute=excluded.local_minute,offset_minutes=excluded.offset_minutes,offset_reported=excluded.offset_reported,
quiet_start=excluded.quiet_start,quiet_end=excluded.quiet_end,conversation_id=excluded.conversation_id,
chat_revision=excluded.chat_revision,nominal_at=excluded.nominal_at,due_at=excluded.due_at,
observed_through=excluded.observed_through''',
        [
          owner,
          ai.value,
          revision + 1,
          update.localMinute,
          storedOffset,
          reportedOffset == null ? 0 : 1,
          update.quietStartMinute,
          update.quietEndMinute,
          update.enabled ? grant?.conversationId : null,
          update.enabled ? grant?.revision : null,
          next?.nominal.millisecondsSinceEpoch,
          next?.due.millisecondsSinceEpoch,
          cutoff.millisecondsSinceEpoch,
        ],
      );
      await _audit(
        tx,
        now,
        owner,
        'owner_rule_greeting.configure',
        'ai_profile',
        ai.value,
        {'revision': revision + 1, 'enabled': update.enabled},
      );
    }
    final effective = update == null ? row : await _settingsRow(tx, owner, ai);
    if (update == null || update.timeZoneIdSpecified) {
      zone = await OwnerAiTimeZones.readInTx(tx, owner, ai.value);
    }
    // R3/T3: additive schedule projection (next plan, pending state, last
    // skip). Legacy keys above keep their exact shape and meaning.
    final schedule = await proactiveScheduleStatusInTx(
      tx,
      owner: owner,
      ai: ai.value,
      channel: ProactiveChannel.ruleGreeting,
      row: effective,
      zone: zone,
      now: now,
      planOn: effective?['conversation_id'] != null,
      grantOk: _matches(effective, grant),
      globalBlocked: global.blocked,
      levelOk: _eligible(level),
      budgetReady: budgetReady,
      configured: effective != null,
      hasLiveGrant: grant != null,
    );
    return Ok({
      'revision': effective?['revision'] as int? ?? 0,
      'enabled':
          !global.blocked && _eligible(level) && _matches(effective, grant),
      'localMinute': effective?['local_minute'] as int? ?? 540,
      // Echo the reported value: a derived offset stored for the legacy CHECK
      // is not a client-reported offset and reads back as null.
      'offsetMinutes': effective?['offset_reported'] == 0
          ? null
          : effective?['offset_minutes'],
      'quietStartMinute': effective?['quiet_start'] as int? ?? 1380,
      'quietEndMinute': effective?['quiet_end'] as int? ?? 480,
      'globalBlocked': global.blocked,
      'globalRevision': global.revision,
      'socialLevel': level,
      'chatRevision': grant?.revision,
      'budgetReady': budgetReady,
      'lastSentAt': _at(delivery?['last_sent_at'])?.toIso8601String(),
      ...schedule,
    });
  });

  Future<Result<Map<String, Object?>>> stopSettings(
    GreetingCaller caller, {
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
INSERT INTO owner_rule_greeting_stops(owner_id,revision,blocked) VALUES(?,?,?)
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
        channel: ProactiveChannel.ruleGreeting,
        reason: 'global_stop',
      );
    }
    await _audit(
      tx,
      clock.now().toUtc(),
      owner,
      'owner_rule_greeting.stop',
      'account',
      owner,
      {'revision': revision, 'blocked': update.blocked},
    );
    return Ok({'revision': revision, 'blocked': update.blocked});
  });

  /// Coalesce timer overlap. Each poll recovers expired leases, registers the
  /// plan points reached since the durable scan watermark (same transaction),
  /// claims due slots with a lease generation and commits them. A point missed
  /// while the host slept is still delivered when it is inside its validity
  /// window; older points expire and are never replayed.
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
        final receipt = await _engine.commitDelivery(claim.lease, '');
        if (receipt.messageId != null) sent++;
      } catch (_) {
        // The commit transaction rolled back every side effect; the slot's
        // lease expires and a later poll can retry the same business key.
      }
    }
    return sent;
  }

  Future<void> _scanAndRegister(DateTime high) async {
    final rows = await database.query(
      '''SELECT * FROM owner_rule_greetings
WHERE conversation_id IS NOT NULL
ORDER BY owner_id,ai_profile_id''',
    );
    for (final row in rows) {
      try {
        final owner = row['owner_id']! as String;
        final ai = row['ai_profile_id']! as String;
        final revision = row['revision']! as int;
        final localMinute = row['local_minute']! as int;
        final quietStart = row['quiet_start']! as int;
        final quietEnd = row['quiet_end']! as int;
        final watermark = _at(row['observed_through']) ?? high;
        if (!high.isAfter(watermark)) continue;
        final zone = await OwnerAiTimeZones.read(database, owner, ai);
        final resolver = OwnerAiTimeZones.resolverFor(
          zone,
          legacyOffsetMinutes: row['offset_minutes'] as int?,
        );
        // A plan without a usable zone is skipped explicitly, never scheduled
        // against the host's own zone.
        if (!resolver.isKnown) continue;
        final points = proactivePlanPoints(
          resolver: resolver,
          owner: owner,
          ai: ai,
          channel: ProactiveChannel.ruleGreeting,
          revision: revision,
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
              '''UPDATE owner_rule_greetings SET observed_through=?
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

  bool _eligible(String? level) => level == 'L3' || level == 'L4';

  static const _revoke = '''UPDATE owner_rule_greetings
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
            throw StateError('Greeting must use the persisted budget offset'),
      ).ruleGreetingDayInTx(tx, ai, now);

  Future<({bool blocked, int revision})> _stop(Tx tx, String owner) async {
    final row = (await tx.query(
      'SELECT revision,blocked FROM owner_rule_greeting_stops WHERE owner_id=?',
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
    'SELECT * FROM owner_rule_greetings WHERE owner_id=? AND ai_profile_id=?',
    [owner, ai.value],
  )).singleOrNull;
  Future<Map<String, Object?>?> _delivery(
    Tx tx,
    String owner,
    String aiAccount,
  ) async => (await tx.query(
    'SELECT last_sent_at,last_day FROM owner_rule_greeting_delivery WHERE owner_id=? AND ai_account_id=?',
    [owner, aiAccount],
  )).singleOrNull;

  Future<Failure?> _callerFailure(Tx tx, GreetingCaller caller) async {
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
        : const Failure(FailureCode.notFound, 'No rule greeting settings');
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

/// Channel adapter: eligibility recheck and transactional append for the fixed
/// rule greeting. Every read and write below uses the commit transaction.
final class _RuleGreetingAdapter implements ProactiveChannelAdapter {
  _RuleGreetingAdapter(this.service);
  final OwnerRuleGreeting service;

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
      return const ProactiveGateTerminal('plan_changed');
    }
    final account = await service._ownedAi(tx, owner, ai);
    final grant = account == null
        ? null
        : await service._pair(tx, owner, ai, account);
    final global = await service._stop(tx, owner);
    // R3/T3: distinct machine reasons (all terminal `revoked` receipts).
    if (global.blocked) return const ProactiveGateTerminal('global_stop');
    if (!service._eligible(await service._level(tx, owner, ai))) {
      return const ProactiveGateTerminal('level');
    }
    if (!service._matches(row, grant)) {
      return const ProactiveGateTerminal('grant_revoked');
    }
    final now = service.clock.now().toUtc();
    final resolved = await proactiveResolverInTx(
      tx,
      owner,
      ai.value,
      legacyOffsetMinutes: row['offset_minutes'] as int?,
    );
    final zone = resolved.resolver;
    final quiet = proactiveQuietWindow(
      row['quiet_start']! as int,
      row['quiet_end']! as int,
    );
    final wall = zone.localWall(now);
    if (wall == null) {
      // Unknown/unsupported zone: explicit, explainable, never a guess.
      return const ProactiveGateTerminal('zone_unknown');
    }
    if (quiet.containsWall(wall)) {
      final deferred = zone.instantFor(quiet.deferToEnd(wall));
      if (deferred == null) return const ProactiveGateTerminal('zone_unknown');
      return ProactiveGateDefer(deferred, 'quiet');
    }
    final budgetDay = await service._budget(tx, owner, ai, now);
    if (budgetDay == null) {
      return const ProactiveGateTerminal('budget');
    }
    return ProactiveGateAllow(
      quotas: [
        if (service.accountQuota != null) service.accountQuota!,
        ProactiveQuotaRule(
          scope: ProactiveQuotaScope.ai,
          scopeKey: ai.value,
          limit: 1,
          cooldown: const Duration(hours: 24),
        ),
        const ProactiveQuotaRule(
          scope: ProactiveQuotaScope.channel,
          scopeKey: ProactiveChannel.ruleGreeting,
          limit: 1,
          cooldown: Duration(hours: 24),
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
    if (account == null || grant == null || row == null) {
      throw StateError('Rule greeting plan changed before append');
    }
    final resolved = await proactiveResolverInTx(
      tx,
      owner,
      ai.value,
      legacyOffsetMinutes: row['offset_minutes'] as int?,
    );
    final zone = resolved.resolver;
    final appended = await service.messages.appendInTransaction(
      tx,
      conversationId: grant.conversationId,
      senderId: account,
      clientMsgId: proactiveClientMsgId(
        ProactiveChannel.ruleGreeting,
        slot.slotId,
      ),
      kind: MessageKind.text,
      body: const {'text': OwnerRuleGreeting._text, 'source': 'owner_rule_greeting'},
      // R3 M1: register the visible event lane inside the same transaction as
      // the slot, receipt, watermark, quota and audit; never enters observers.
      origin: MessageOrigin.ruleGreeting,
    );
    if (appended.isErr) {
      throw StateError('Rule greeting append failed');
    }
    final message = appended.value.message;
    final sentAt = message.sentAt;
    final sentWall = zone.localWall(sentAt) ?? sentAt.toUtc();
    final day = dayKey(sentWall);
    await tx.execute(
      '''
INSERT INTO owner_rule_greeting_delivery(owner_id,ai_account_id,last_day,last_sent_at)
VALUES(?,?,?,?) ON CONFLICT(owner_id,ai_account_id) DO UPDATE SET
last_day=excluded.last_day,last_sent_at=excluded.last_sent_at''',
      [owner, account, day, sentAt.millisecondsSinceEpoch],
    );
    await service._audit(
      tx,
      sentAt,
      account,
      'owner_rule_greeting.sent',
      'ai_profile',
      ai.value,
      {'messageId': message.messageId, 'day': day},
    );
    return ProactiveAppendResult(
      messageId: message.messageId,
      duplicate: appended.value.duplicate,
      sentAt: sentAt,
      timeZoneId: zone.timeZoneId,
      zoneRevision: resolved.zone?.zoneRevision,
    );
  }

  @override
  String? requestIdFor(ProactiveSlot slot, int attemptNo) => null;
}

bool _valid(GreetingUpdate update) {
  bool minute(int value) => value >= 0 && value < 1440;
  final offset = update.offsetMinutes;
  final zoneId = update.timeZoneId;
  // R3/T3: an unknown/invalid IANA id is rejected explicitly; it is never
  // rewritten into a fixed offset or another zone.
  final zoneValid =
      !update.timeZoneIdSpecified ||
      zoneId == null ||
      (zoneId.length <= 64 && IanaTimeZone.isKnown(zoneId));
  return update.expectedRevision >= 0 &&
      minute(update.localMinute) &&
      minute(update.quietStartMinute) &&
      minute(update.quietEndMinute) &&
      update.quietStartMinute != update.quietEndMinute &&
      zoneValid &&
      (offset == null || (offset >= -840 && offset <= 840)) &&
      (update.enabled
          ? (update.expectedChatRevision ?? -1) >= 0 &&
                (update.expectedGlobalRevision ?? -1) >= 0
          : update.expectedChatRevision == null &&
                update.expectedGlobalRevision == null);
}

DateTime? _at(Object? ms) =>
    ms is int ? DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true) : null;
DateTime _later(DateTime a, DateTime b) => a.isAfter(b) ? a : b;

Result<Map<String, Object?>> _hidden() =>
    err(FailureCode.notFound, 'AI not found');
Result<Map<String, Object?>> _changed() =>
    err(FailureCode.conflict, 'Rule greeting consent or eligibility changed');
Result<Map<String, Object?>> _invalid() =>
    err(FailureCode.invalidArgument, 'Invalid rule greeting settings');
