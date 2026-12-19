/// R3/T2 proactive slot engine: 先登记到期计划，再认领、生成、提交.
///
/// The engine owns the four records added by migration 1315:
///
/// * `proactive_slots` — the durable plan registration. One logical slot per
///   `(owner, AI, channel, plan, local day, plan minute)`; carries the due UTC
///   instant, the validity deadline, the plan revision and the lease
///   generation/executor/deadline.
/// * `proactive_attempts` — one row per real generation attempt, linked to the
///   model request id. Attempts are metered independently from the single
///   visible send; a generated body may be retained sealed for a quiet
///   deferral so a slow model is never called twice for the same slot.
/// * `proactive_receipts` — at most one per slot, either the bound message id
///   or an explicit terminal reason. A partial unique index guarantees one
///   visible message per logical plan slot across both channels.
/// * `proactive_quotas` — `(account, billing day, scope)` counters with the
///   current reservation. Account, AI and channel limits are intersected
///   atomically inside the claim transaction and settled or released in the
///   same transaction as the outcome.
///
/// Channel specific eligibility (grant/level/quiet/budget) and the actual
/// message append are delegated to a [ProactiveChannelAdapter], so every gate
/// recheck and the M1 dispatch registration happen inside the caller's
/// transaction. The engine never opens a nested transaction and never calls a
/// model itself.
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_core/request_time.dart';

import '../../storage/cipher.dart';
import '../../storage/database.dart';

abstract final class ProactiveChannel {
  static const ruleGreeting = 'rule_greeting';
  static const modelProactive = 'model_proactive';
  static const values = <String>{ruleGreeting, modelProactive};
}

abstract final class ProactiveSlotState {
  static const scheduled = 'scheduled';
  static const claimed = 'claimed';
  static const committed = 'committed';
  static const terminal = 'terminal';
}

abstract final class ProactiveReceiptState {
  static const sent = 'sent';
  static const expired = 'expired';
  static const superseded = 'superseded';
  static const revoked = 'revoked';
  static const cancelled = 'cancelled';
  static const quota = 'quota';
  static const budget = 'budget';
  static const modelUnavailable = 'model_unavailable';
  static const failed = 'failed';

  static const terminalStates = <String>{
    expired,
    superseded,
    revoked,
    cancelled,
    quota,
    budget,
    modelUnavailable,
    failed,
  };
}

abstract final class ProactiveAttemptOutcome {
  static const pending = 'pending';
  static const generated = 'generated';
  static const empty = 'empty';
  static const invalid = 'invalid';
  static const deferred = 'deferred';
  static const expired = 'expired';
  static const revoked = 'revoked';
  static const superseded = 'superseded';
  static const cancelled = 'cancelled';
  static const quota = 'quota';
  static const budget = 'budget';
  static const modelUnavailable = 'model_unavailable';
  static const failed = 'failed';
  static const committed = 'committed';
}

abstract final class ProactiveUsageState {
  static const none = 'none';
  static const pending = 'pending';
  static const settled = 'settled';
  static const unknown = 'unknown';
  static const released = 'released';
}

abstract final class ProactiveQuotaScope {
  static const account = 'account';
  static const ai = 'ai';
  static const channel = 'channel';
}

/// Stable slot id for one logical plan point. 43 ASCII characters, so it also
/// fits the 64 character `client_msg_id` limit with a channel prefix.
String proactiveSlotId({
  required String ownerId,
  required String aiProfileId,
  required String channel,
  required String planId,
  required String localDay,
  required int planSlot,
}) {
  final digest = sha256
      .convert(
        utf8.encode(
          jsonEncode([
            ownerId,
            aiProfileId,
            channel,
            planId,
            localDay,
            planSlot,
          ]),
        ),
      )
      .toString();
  return 'ps_${digest.substring(0, 40)}';
}

/// The idempotency key of the visible message for [slotId]. Retries of the
/// same business slot keep the same key; two slots never share one.
String proactiveClientMsgId(String channel, String slotId) {
  final prefix = channel == ProactiveChannel.ruleGreeting ? 'rg_' : 'mp_';
  return '$prefix${slotId.substring(3)}';
}

/// One plan point discovered by a scheduler scan. R3/T3: [validUntil] is
/// `min(due + 15 minutes, the next distinct plan point's due)` — the quiet
/// deferred due instant plus the 15 minute catch-up window. A rescan therefore
/// keeps only the newest still valid slot of a plan instead of backfilling
/// every missed greeting, and a point whose window elapsed is recorded as a
/// terminal `expired` receipt instead of being delivered late.
final class ProactivePlanPoint {
  const ProactivePlanPoint({
    required this.ownerId,
    required this.aiProfileId,
    required this.channel,
    required this.planId,
    required this.localDay,
    required this.planSlot,
    required this.nominalAt,
    required this.dueAt,
    required this.validUntil,
    required this.planRevision,
  });

  final String ownerId;
  final String aiProfileId;
  final String channel;
  final String planId;

  /// Local civil day (`yyyy-MM-dd`) in the plan's own offset.
  final String localDay;

  /// Local minute-of-day of the nominal plan point (0–1439). A repeated civil
  /// hour maps onto the same logical slot.
  final int planSlot;
  final DateTime nominalAt;
  final DateTime dueAt;
  final DateTime validUntil;
  final int planRevision;

  String get slotId => proactiveSlotId(
    ownerId: ownerId,
    aiProfileId: aiProfileId,
    channel: channel,
    planId: planId,
    localDay: localDay,
    planSlot: planSlot,
  );
}

final class ProactiveSlot {
  const ProactiveSlot({
    required this.slotId,
    required this.ownerId,
    required this.aiProfileId,
    required this.channel,
    required this.planId,
    required this.localDay,
    required this.planSlot,
    required this.nominalAt,
    required this.dueAt,
    required this.validUntil,
    required this.planRevision,
    required this.state,
    required this.leaseGeneration,
    required this.attemptCount,
    required this.quotaReserved,
    required this.quotaScopes,
    this.executor,
    this.leaseUntil,
    this.deferReason,
  });

  final String slotId;
  final String ownerId;
  final String aiProfileId;
  final String channel;
  final String planId;
  final String localDay;
  final int planSlot;
  final DateTime nominalAt;
  final DateTime dueAt;
  final DateTime validUntil;
  final int planRevision;
  final String state;
  final int leaseGeneration;
  final int attemptCount;
  final bool quotaReserved;

  /// `scope:scopeKey` pairs reserved at claim time, comma separated.
  final String quotaScopes;
  final String? executor;
  final DateTime? leaseUntil;

  /// R3/T3: why this slot is waiting (`quiet`, `quota_ai_cooldown`, …). Null
  /// for a freshly registered point; cleared on commit/terminal.
  final String? deferReason;

  Lease get lease => Lease(slotId, leaseGeneration);

  static ProactiveSlot fromRow(Map<String, Object?> row) => ProactiveSlot(
    slotId: row['slot_id']! as String,
    ownerId: row['owner_id']! as String,
    aiProfileId: row['ai_profile_id']! as String,
    channel: row['channel']! as String,
    planId: row['plan_id']! as String,
    localDay: row['local_day']! as String,
    planSlot: row['plan_slot']! as int,
    nominalAt: _at(row['nominal_at'])!,
    dueAt: _at(row['due_at'])!,
    validUntil: _at(row['valid_until'])!,
    planRevision: row['plan_revision']! as int,
    state: row['state']! as String,
    leaseGeneration: row['lease_generation']! as int,
    attemptCount: row['attempt_count']! as int,
    quotaReserved: row['quota_reserved'] == 1,
    quotaScopes: row['quota_scopes']! as String,
    executor: row['executor'] as String?,
    leaseUntil: _at(row['lease_until']),
    deferReason: row['defer_reason'] as String?,
  );
}

final class ProactiveAttempt {
  const ProactiveAttempt({
    required this.slotId,
    required this.attemptNo,
    required this.leaseGeneration,
    required this.startedAt,
    required this.callIssued,
    required this.outcome,
    required this.usageState,
    this.requestId,
    this.finishedAt,
    this.failureCode,
    this.followupRef,
  });

  final String slotId;
  final int attemptNo;
  final int leaseGeneration;
  final String? requestId;
  final DateTime startedAt;
  final bool callIssued;
  final DateTime? finishedAt;
  final String outcome;
  final String? failureCode;

  /// Life follow-up marker captured at generation time so a quiet deferral
  /// that later reuses the sealed body still marks the same follow-up asked.
  final String? followupRef;
  final String usageState;

  static ProactiveAttempt fromRow(Map<String, Object?> row) => ProactiveAttempt(
    slotId: row['slot_id']! as String,
    attemptNo: row['attempt_no']! as int,
    leaseGeneration: row['lease_generation']! as int,
    requestId: row['request_id'] as String?,
    startedAt: _at(row['started_at'])!,
    callIssued: row['call_issued'] == 1,
    finishedAt: _at(row['finished_at']),
    outcome: row['outcome']! as String,
    failureCode: row['failure_code'] as String?,
    followupRef: row['followup_ref'] as String?,
    usageState: row['usage_state']! as String,
  );
}

final class ProactiveReceipt {
  const ProactiveReceipt({
    required this.slotId,
    required this.clientMsgId,
    required this.state,
    required this.createdAt,
    this.messageId,
    this.reason,
    this.nominalAt,
    this.sentAt,
    this.timeZoneId,
    this.zoneRevision,
  });

  final String slotId;
  final String clientMsgId;
  final String? messageId;
  final String state;
  final String? reason;
  final DateTime createdAt;

  /// R3/T3 occurrence evidence: original plan point, real send UTC and the
  /// zone (+ revision) that was authoritative for the occurrence.
  final DateTime? nominalAt;
  final DateTime? sentAt;
  final String? timeZoneId;
  final int? zoneRevision;

  DeliveryReceipt get deliveryReceipt => state == ProactiveReceiptState.sent
      ? DeliveryReceipt(messageId: messageId)
      : DeliveryReceipt(terminal: reason ?? state);

  static ProactiveReceipt fromRow(Map<String, Object?> row) => ProactiveReceipt(
    slotId: row['slot_id']! as String,
    clientMsgId: row['client_msg_id']! as String,
    messageId: row['message_id'] as String?,
    state: row['state']! as String,
    reason: row['reason'] as String?,
    createdAt: _at(row['created_at'])!,
    nominalAt: _at(row['nominal_at']),
    sentAt: _at(row['sent_at']),
    timeZoneId: row['time_zone_id'] as String?,
    zoneRevision: row['zone_revision'] as int?,
  );
}

/// One quota dimension checked atomically at claim time. A null [limit] means
/// no count cap for the scope; a null [cooldown] means no spacing rule.
final class ProactiveQuotaRule {
  const ProactiveQuotaRule({
    required this.scope,
    this.scopeKey = '',
    this.limit,
    this.cooldown,
  });

  final String scope;
  final String scopeKey;
  final int? limit;
  final Duration? cooldown;

  String get reservationKey => '$scope:$scopeKey';
}

sealed class ProactiveGateDecision {
  const ProactiveGateDecision();
}

/// Every current permit holds; [quotas] are reserved before generation and
/// settled only when the visible message commits.
final class ProactiveGateAllow extends ProactiveGateDecision {
  const ProactiveGateAllow({this.quotas = const []});
  final List<ProactiveQuotaRule> quotas;
}

/// Not now, but the same slot may still send at [dueAt] inside its validity
/// window (for example a quiet window started while the model was running).
final class ProactiveGateDefer extends ProactiveGateDecision {
  const ProactiveGateDefer(this.dueAt, this.reason);
  final DateTime dueAt;
  final String reason;
}

/// The slot can never produce a visible message; [reason] is a stable machine
/// code such as `revoked`, `budget`, `model_unavailable` or `cancelled`.
final class ProactiveGateTerminal extends ProactiveGateDecision {
  const ProactiveGateTerminal(this.reason, {this.receiptState});
  final String reason;
  final String? receiptState;
}

final class ProactiveAppendResult {
  const ProactiveAppendResult({
    required this.messageId,
    this.duplicate = false,
    this.sentAt,
    this.timeZoneId,
    this.zoneRevision,
  });
  final String messageId;
  final bool duplicate;

  /// R3/T3 occurrence evidence: the real send instant and the zone that was
  /// authoritative for it. Optional so existing adapters/tests stay valid.
  final DateTime? sentAt;
  final String? timeZoneId;
  final int? zoneRevision;
}

/// Channel specific behavior. All methods run inside the engine's transaction;
/// implementations must use the supplied [Tx] for every read and write.
abstract interface class ProactiveChannelAdapter {
  /// Recheck the live grant, level, switches, quiet window, B3/budget and
  /// plan revision. Called at claim ([commit] false) and again at commit.
  Future<ProactiveGateDecision> gateInTx(
    Tx tx,
    ProactiveSlot slot, {
    required bool commit,
  });

  /// Append the visible message and its M1 dispatch intent plus the channel
  /// watermarks and audit inside the commit transaction. [body] is the
  /// generated text (null for a fixed rule greeting).
  Future<ProactiveAppendResult> appendInTx(
    Tx tx,
    ProactiveSlot slot, {
    required String? body,
    required int attemptNo,
  });

  /// Stable per-attempt model request id; null for non-model channels.
  String? requestIdFor(ProactiveSlot slot, int attemptNo);
}

final class ProactiveClaim {
  const ProactiveClaim({required this.slot, required this.lease});
  final ProactiveSlot slot;
  final Lease lease;
}

/// Owns proactive plan registration, lease claims, attempts, receipts and
/// quota reservations for one executor endpoint.
final class ProactiveSlotEngine implements ScheduledDelivery {
  ProactiveSlotEngine({
    required Database database,
    required Clock clock,
    required String executor,
    required Map<String, ProactiveChannelAdapter> adapters,
    RequestTimeClock? requestClock,
    ColumnCipher? cipher,
    Set<String>? claimChannels,
    this.leaseDuration = const Duration(seconds: 60),
  }) : _db = database,
       _clock = clock,
       _executor = executor,
       _adapters = adapters,
       _requestClock = requestClock,
       _cipher = cipher,
       _claimChannels = claimChannels;

  final Database _db;
  final Clock _clock;
  final String _executor;
  final Map<String, ProactiveChannelAdapter> _adapters;
  final RequestTimeClock? _requestClock;
  final ColumnCipher? _cipher;

  /// Optional channel filter for executors that own only one channel. The
  /// shared quota and receipt constraints still span both channels.
  final Set<String>? _claimChannels;
  final Duration leaseDuration;

  DateTime get _now => _clock.now().toUtc();

  @override
  Future<SnapshotReceipt> snapshotForRequest(String scope, String requestId) {
    final clock = _requestClock;
    if (clock == null) {
      throw R3Error.unsupported;
    }
    return clock.snapshotForRequest(scope, requestId);
  }

  // ---------------------------------------------------------------------------
  // Registration and expiry
  // ---------------------------------------------------------------------------

  /// Idempotently registers plan points discovered by a scheduler scan. Points
  /// whose validity already elapsed are imported directly as terminal
  /// `expired` receipts, so a cross-day rescan only leaves the newest valid
  /// slot of a plan available for delivery. A newer plan revision reschedules
  /// the slot and voids the previous lease.
  Future<void> register(
    Iterable<ProactivePlanPoint> points, {
    Future<void> Function(Tx tx)? inSameTx,
  }) {
    final list = points.toList(growable: false);
    if (list.isEmpty) return Future.value();
    return _db.transaction((tx) async {
      for (final point in list) {
        await _registerInTx(tx, point);
      }
      await _expireInTx(tx);
      await _reconcileQuotaInTx(tx);
      // The scheduler coverage watermark is written in the same transaction
      // as the plan registration: a crash can never skip or double a point.
      if (inSameTx != null) await inSameTx(tx);
    });
  }

  /// Revokes every non-terminal slot of a plan inside the caller's transaction
  /// (settings change, global stop, disable). The old executor can no longer
  /// commit because the slot is terminal and its lease generation is void.
  Future<int> revokePlanInTx(
    Tx tx, {
    required String ownerId,
    String? aiProfileId,
    required String channel,
    required String reason,
  }) async {
    final args = <Object?>[ownerId, channel];
    final sql = StringBuffer(
      "SELECT * FROM proactive_slots WHERE owner_id=? AND channel=? AND state IN ('scheduled','claimed')",
    );
    if (aiProfileId != null) {
      sql.write(' AND ai_profile_id=?');
      args.add(aiProfileId);
    }
    final rows = await tx.query(sql.toString(), args);
    for (final row in rows) {
      await _terminalizeInTx(
        tx,
        ProactiveSlot.fromRow(row),
        state: _receiptStateFor(reason),
        reason: reason,
      );
    }
    return rows.length;
  }

  Future<void> _registerInTx(Tx tx, ProactivePlanPoint point) async {
    final now = _now;
    final existing = await _slotInTx(tx, point.slotId);
    if (existing != null) {
      if (existing.state == ProactiveSlotState.committed ||
          existing.state == ProactiveSlotState.terminal) {
        return;
      }
      if (point.planRevision <= existing.planRevision) {
        return;
      }
      // A plan revision voids the old lease and re-registers the same logical
      // slot; no second visible message can appear because the receipt key and
      // the client message id are stable.
      await _releaseClaimInTx(tx, existing, reason: 'plan_changed');
      await tx.execute(
        '''UPDATE proactive_slots SET nominal_at=?,due_at=?,valid_until=?,
plan_revision=?,state='scheduled',executor=NULL,lease_until=NULL,defer_reason=NULL,
quota_reserved=0,quota_scopes='',updated_at=? WHERE slot_id=?''',
        [
          point.nominalAt.millisecondsSinceEpoch,
          point.dueAt.millisecondsSinceEpoch,
          point.validUntil.millisecondsSinceEpoch,
          point.planRevision,
          now.millisecondsSinceEpoch,
          point.slotId,
        ],
      );
      return;
    }
    final expired = !point.validUntil.isAfter(now);
    await tx.execute(
      '''INSERT INTO proactive_slots
(slot_id,owner_id,ai_profile_id,channel,plan_id,local_day,plan_slot,nominal_at,
 due_at,valid_until,plan_revision,state,lease_generation,attempt_count,
 quota_reserved,quota_scopes,created_at,updated_at)
VALUES(?,?,?,?,?,?,?,?,?,?,?,?,0,0,0,'',?,?)''',
      [
        point.slotId,
        point.ownerId,
        point.aiProfileId,
        point.channel,
        point.planId,
        point.localDay,
        point.planSlot,
        point.nominalAt.millisecondsSinceEpoch,
        point.dueAt.millisecondsSinceEpoch,
        point.validUntil.millisecondsSinceEpoch,
        point.planRevision,
        expired ? ProactiveSlotState.terminal : ProactiveSlotState.scheduled,
        now.millisecondsSinceEpoch,
        now.millisecondsSinceEpoch,
      ],
    );
    if (expired) {
      await _writeReceiptInTx(
        tx,
        point.slotId,
        state: ProactiveReceiptState.expired,
        reason: 'validity_elapsed',
      );
    }
  }

  /// Terminalizes slots whose validity elapsed and releases their leases and
  /// quota reservations. Already committed slots are left untouched: the M1
  /// dispatcher replays their registered destinations after a restart.
  Future<void> expire() => _db.transaction((tx) async {
    await _expireInTx(tx);
    await _reconcileQuotaInTx(tx);
  });

  Future<void> _expireInTx(Tx tx) async {
    final now = _now.millisecondsSinceEpoch;
    final rows = await tx.query(
      '''SELECT * FROM proactive_slots
WHERE state IN ('scheduled','claimed') AND valid_until<=?''',
      [now],
    );
    for (final row in rows) {
      final slot = ProactiveSlot.fromRow(row);
      await _terminalizeInTx(
        tx,
        slot,
        state: ProactiveReceiptState.expired,
        reason: 'validity_elapsed',
      );
    }
  }

  // ---------------------------------------------------------------------------
  // Claims and leases
  // ---------------------------------------------------------------------------

  @override
  Future<List<Lease>> claimDue(int now, int limit) async {
    final claims = await claimDueSlots(
      DateTime.fromMillisecondsSinceEpoch(now, isUtc: true),
      limit,
    );
    return [for (final claim in claims) claim.lease];
  }

  /// Claims due slots with a conditional update that increments the lease
  /// generation and registers this executor. Two executors racing the same
  /// slot can never both hold a valid lease; the loser simply sees no claim.
  Future<List<ProactiveClaim>> claimDueSlots(DateTime now, int limit) async {
    if (limit <= 0) return const [];
    final channels = _claimChannels;
    final channelFilter = channels == null || channels.isEmpty
        ? ''
        : ' AND channel IN (${List.filled(channels.length, '?').join(',')})';
    final candidates = await _db.query(
      '''SELECT * FROM proactive_slots
WHERE valid_until>? AND due_at<=?
  AND (state='scheduled' OR (state='claimed' AND lease_until<=?))$channelFilter
ORDER BY due_at,slot_id LIMIT ?''',
      [
        now.millisecondsSinceEpoch,
        now.millisecondsSinceEpoch,
        now.millisecondsSinceEpoch,
        if (channels != null && channels.isNotEmpty) ...channels,
        limit,
      ],
    );
    final claims = <ProactiveClaim>[];
    for (final row in candidates) {
      final claim = await _claimOne(ProactiveSlot.fromRow(row).slotId);
      if (claim != null) claims.add(claim);
    }
    return claims;
  }

  Future<ProactiveClaim?> _claimOne(String slotId) {
    return _db.transaction((tx) async {
      await _expireInTx(tx);
      var slot = await _slotInTx(tx, slotId);
      final now = _now;
      if (slot == null) return null;
      if (slot.state == ProactiveSlotState.claimed) {
        // The previous executor's lease already elapsed: close its attempt
        // (without inventing usage), free its reservation and take over.
        if (slot.leaseUntil != null && slot.leaseUntil!.isAfter(now)) {
          return null;
        }
        await _releaseClaimInTx(
          tx,
          slot,
          reason: 'lease_expired',
          keepGenerated: true,
        );
        await tx.execute(
          '''UPDATE proactive_slots SET state='scheduled',executor=NULL,
lease_until=NULL,quota_reserved=0,quota_scopes='',updated_at=?
WHERE slot_id=? AND state='claimed' AND lease_generation=?''',
          [now.millisecondsSinceEpoch, slotId, slot.leaseGeneration],
        );
        slot = (await _slotInTx(tx, slotId))!;
      }
      if (slot.state != ProactiveSlotState.scheduled) return null;
      if (slot.dueAt.isAfter(now) || !slot.validUntil.isAfter(now)) {
        return null;
      }
      // Win the slot first: the conditional update is the only inter-executor
      // decision point, so a loser leaves no side effects behind.
      final generation = slot.leaseGeneration + 1;
      final claimed = await tx.execute(
        '''UPDATE proactive_slots SET state='claimed',lease_generation=?,
executor=?,lease_until=?,updated_at=?
WHERE slot_id=? AND state='scheduled' AND lease_generation=?''',
        [
          generation,
          _executor,
          now.add(leaseDuration).millisecondsSinceEpoch,
          now.millisecondsSinceEpoch,
          slotId,
          slot.leaseGeneration,
        ],
      );
      if (claimed != 1) return null;
      final held = (await _slotInTx(tx, slotId))!;
      if (await _visiblePlanTakenInTx(tx, held)) {
        await _terminalizeInTx(
          tx,
          held,
          state: ProactiveReceiptState.superseded,
          reason: 'superseded_by_channel',
        );
        return null;
      }
      final adapter = _adapterFor(held.channel);
      final gate = await adapter.gateInTx(tx, held, commit: false);
      switch (gate) {
        case ProactiveGateTerminal(:final reason, :final receiptState):
          await _terminalizeInTx(
            tx,
            held,
            state: receiptState ?? _receiptStateFor(reason),
            reason: reason,
          );
          return null;
        case ProactiveGateDefer(:final dueAt, :final reason):
          await _deferInTx(tx, held, dueAt: dueAt, reason: reason);
          return null;
        case ProactiveGateAllow(:final quotas):
          final denial = await _reserveQuotaInTx(tx, held, quotas);
          if (denial != null) {
            if (denial.terminal) {
              await _terminalizeInTx(
                tx,
                held,
                state: ProactiveReceiptState.quota,
                reason: denial.reason,
              );
            } else {
              await _deferInTx(
                tx,
                held,
                dueAt: denial.dueAt!,
                reason: denial.reason,
              );
            }
            return null;
          }
          await tx.execute(
            '''UPDATE proactive_slots SET quota_reserved=1,quota_scopes=?,updated_at=?
WHERE slot_id=?''',
            [
              [for (final rule in quotas) rule.reservationKey].join(','),
              _now.millisecondsSinceEpoch,
              slotId,
            ],
          );
          return ProactiveClaim(slot: held, lease: held.lease);
      }
    });
  }

  /// Extends the lease of a slow generation while it is still alive. Returns
  /// false when the lease already elapsed or was taken over; the caller must
  /// then stop and may only report real usage for its own attempt.
  Future<bool> renewLease(Lease lease, {Duration? ttl}) async {
    final now = _now.millisecondsSinceEpoch;
    final until = now + (ttl ?? leaseDuration).inMilliseconds;
    final changed = await _db.execute(
      '''UPDATE proactive_slots SET lease_until=?,updated_at=?
WHERE slot_id=? AND state='claimed' AND lease_generation=? AND executor=?
  AND lease_until>?''',
      [until, now, lease.taskId, lease.generation, _executor, now],
    );
    return changed == 1;
  }

  // ---------------------------------------------------------------------------
  // Attempts
  // ---------------------------------------------------------------------------

  /// Opens one generation attempt under an active lease. Every retry creates a
  /// new attempt with its own request id, so real calls are metered separately
  /// from the single visible send.
  Future<ProactiveAttempt> beginAttempt(Lease lease) {
    return _db.transaction((tx) async {
      final slot = await _requireLeaseInTx(tx, lease);
      final attemptNo = slot.attemptCount + 1;
      final requestId = _adapterFor(slot.channel).requestIdFor(slot, attemptNo);
      final now = _now.millisecondsSinceEpoch;
      await tx.execute(
        '''INSERT INTO proactive_attempts
(slot_id,attempt_no,lease_generation,request_id,started_at,call_issued,outcome,usage_state)
VALUES(?,?,?,?,?,0,'pending','none')''',
        [slot.slotId, attemptNo, lease.generation, requestId, now],
      );
      await tx.execute(
        'UPDATE proactive_slots SET attempt_count=?,updated_at=? WHERE slot_id=?',
        [attemptNo, now, slot.slotId],
      );
      return ProactiveAttempt(
        slotId: slot.slotId,
        attemptNo: attemptNo,
        leaseGeneration: lease.generation,
        requestId: requestId,
        startedAt: _now,
        callIssued: false,
        outcome: ProactiveAttemptOutcome.pending,
        usageState: ProactiveUsageState.none,
      );
    });
  }

  /// Marks that the external call was actually issued. [usageState] normally
  /// becomes `pending`, mirroring the usage ledger's unknown-not-zero row.
  Future<void> markCallIssued(
    Lease lease,
    int attemptNo, {
    String usageState = ProactiveUsageState.pending,
  }) async {
    await _db.execute(
      '''UPDATE proactive_attempts SET call_issued=1,usage_state=?
WHERE slot_id=? AND attempt_no=? AND lease_generation=?''',
      [usageState, lease.taskId, attemptNo, lease.generation],
    );
  }

  /// Records the generation outcome. [generatedBody] is sealed with the column
  /// cipher (never stored in plaintext) so a quiet deferral can reuse it
  /// instead of calling the model again.
  Future<void> finishAttempt(
    Lease lease,
    int attemptNo,
    String outcome, {
    String? generatedBody,
    Duration bodyRetention = const Duration(hours: 12),
    String? failureCode,
    String? usageState,
    String? followupRef,
  }) async {
    String? sealed;
    int? expires;
    if (generatedBody != null && _cipher != null) {
      sealed = _cipher.encrypt(
        generatedBody,
        aad: 'proactive-attempt:${lease.taskId}:$attemptNo',
      );
      expires = _now.add(bodyRetention).millisecondsSinceEpoch;
    }
    // R3/T3: only a still-open attempt may be finished. A lease that was
    // revoked (zone switch, settings change, stop) or expired closes its
    // pending attempt; a late provider return must never rewrite that closed
    // outcome (`generated` after `revoked`) — it may only report the real
    // usage receipt, exactly like `recordUsage`.
    final changed = await _db.execute(
      '''UPDATE proactive_attempts SET finished_at=?,outcome=?,failure_code=?,
followup_ref=COALESCE(?,followup_ref),
sealed_body=COALESCE(?,sealed_body),body_expires_at=COALESCE(?,body_expires_at),
usage_state=COALESCE(?,usage_state)
WHERE slot_id=? AND attempt_no=? AND lease_generation=? AND outcome='pending' ''',
      [
        _now.millisecondsSinceEpoch,
        outcome,
        failureCode,
        followupRef,
        sealed,
        expires,
        usageState,
        lease.taskId,
        attemptNo,
        lease.generation,
      ],
    );
    if (changed == 0 && usageState != null) {
      await recordUsage(lease, attemptNo, usageState);
    }
  }

  /// Late provider callbacks may only write the real usage receipt of an
  /// existing attempt; an expired lease never gains back delivery rights.
  Future<void> recordUsage(
    Lease lease,
    int attemptNo,
    String usageState,
  ) async {
    await _db.execute(
      '''UPDATE proactive_attempts SET usage_state=?,finished_at=COALESCE(finished_at,?)
WHERE slot_id=? AND attempt_no=? AND lease_generation=?''',
      [
        usageState,
        _now.millisecondsSinceEpoch,
        lease.taskId,
        attemptNo,
        lease.generation,
      ],
    );
  }

  /// The newest still retained generated body for this slot, if any. Bodies
  /// survive a quiet deferral and a re-claim of the same slot, so a slow model
  /// is never called twice for one plan point.
  Future<String?> reusableBody(Lease lease) async {
    final rows = await _db.query(
      '''SELECT attempt_no,sealed_body FROM proactive_attempts
WHERE slot_id=? AND sealed_body IS NOT NULL
  AND outcome IN ('generated','deferred')
  AND (body_expires_at IS NULL OR body_expires_at>?)
ORDER BY attempt_no DESC LIMIT 1''',
      [lease.taskId, _now.millisecondsSinceEpoch],
    );
    if (rows.isEmpty) return null;
    final cipher = _cipher;
    if (cipher == null) return null;
    final attemptNo = rows.single['attempt_no']! as int;
    final opened = cipher.decrypt(
      rows.single['sealed_body']! as String,
      aad: 'proactive-attempt:${lease.taskId}:$attemptNo',
    );
    return opened.isOk ? opened.value : null;
  }

  /// The retained attempt whose body [reusableBody] would return, so callers
  /// can reuse its follow-up marker alongside the text.
  Future<ProactiveAttempt?> reusableAttempt(Lease lease) async {
    final rows = await _db.query(
      '''SELECT * FROM proactive_attempts
WHERE slot_id=? AND sealed_body IS NOT NULL
  AND outcome IN ('generated','deferred')
  AND (body_expires_at IS NULL OR body_expires_at>?)
ORDER BY attempt_no DESC LIMIT 1''',
      [lease.taskId, _now.millisecondsSinceEpoch],
    );
    return rows.isEmpty ? null : ProactiveAttempt.fromRow(rows.single);
  }

  /// The request id [beginAttempt] will assign to the next attempt of [slot];
  /// lets the caller capture the T1 request snapshot under the same id.
  String? previewRequestId(ProactiveSlot slot, int attemptNo) =>
      _adapterFor(slot.channel).requestIdFor(slot, attemptNo);

  Future<List<ProactiveAttempt>> attemptsOf(String slotId) async {
    final rows = await _db.query(
      'SELECT * FROM proactive_attempts WHERE slot_id=? ORDER BY attempt_no',
      [slotId],
    );
    return [for (final row in rows) ProactiveAttempt.fromRow(row)];
  }

  // ---------------------------------------------------------------------------
  // Commit
  // ---------------------------------------------------------------------------

  /// Commits a terminal outcome (no visible message) or the visible message
  /// for [lease]. [result] is the generated body for model channels, an empty
  /// string for fixed rule greetings, or `terminal:<reason>` to finish without
  /// sending. An existing receipt is returned unchanged, so a retried business
  /// commit never produces a second message. A `deferred:<reason>` terminal
  /// value means the same slot was postponed inside its validity window.
  @override
  Future<DeliveryReceipt> commitDelivery(Lease lease, String result) async {
    if (result.startsWith('terminal:')) {
      return _commitTerminal(lease, result.substring('terminal:'.length));
    }
    return _commitSent(lease, result.isEmpty ? null : result);
  }

  Future<DeliveryReceipt> _commitTerminal(Lease lease, String reason) {
    return _db.transaction((tx) async {
      final existing = await _receiptInTx(tx, lease.taskId);
      if (existing != null) return existing.deliveryReceipt;
      final slot = await _requireLeaseInTx(tx, lease);
      await _terminalizeInTx(
        tx,
        slot,
        state: _receiptStateFor(reason),
        reason: reason,
      );
      return DeliveryReceipt(terminal: reason);
    });
  }

  Future<DeliveryReceipt> _commitSent(Lease lease, String? body) {
    return _db.transaction((tx) async {
      final existing = await _receiptInTx(tx, lease.taskId);
      if (existing != null) return existing.deliveryReceipt;
      final slot = await _requireLeaseInTx(tx, lease);
      if (await _visiblePlanTakenInTx(tx, slot)) {
        await _terminalizeInTx(
          tx,
          slot,
          state: ProactiveReceiptState.superseded,
          reason: 'superseded_by_channel',
        );
        return const DeliveryReceipt(terminal: 'superseded_by_channel');
      }
      final adapter = _adapterFor(slot.channel);
      final gate = await adapter.gateInTx(tx, slot, commit: true);
      switch (gate) {
        case ProactiveGateTerminal(:final reason, :final receiptState):
          await _terminalizeInTx(
            tx,
            slot,
            state: receiptState ?? _receiptStateFor(reason),
            reason: reason,
          );
          return DeliveryReceipt(terminal: reason);
        case ProactiveGateDefer(:final dueAt, :final reason):
          await _deferInTx(tx, slot, dueAt: dueAt, reason: reason);
          return DeliveryReceipt(terminal: 'deferred:$reason');
        case ProactiveGateAllow():
          final appended = await adapter.appendInTx(
            tx,
            slot,
            body: body,
            attemptNo: slot.attemptCount,
          );
          final now = _now.millisecondsSinceEpoch;
          // R3/T3: persist the occurrence evidence (original plan point, real
          // send UTC, authoritative zone + zone revision) with the receipt, so
          // a later zone switch can never turn an already-sent occurrence into
          // an unexplained or repeated one.
          await tx.execute(
            '''INSERT INTO proactive_receipts
(slot_id,owner_id,ai_profile_id,channel,local_day,plan_slot,client_msg_id,
 message_id,state,reason,created_at,nominal_at,sent_at,time_zone_id,zone_revision)
VALUES(?,?,?,?,?,?,?,?,'sent',NULL,?,?,?,?,?)''',
            [
              slot.slotId,
              slot.ownerId,
              slot.aiProfileId,
              slot.channel,
              slot.localDay,
              slot.planSlot,
              proactiveClientMsgId(slot.channel, slot.slotId),
              appended.messageId,
              now,
              slot.nominalAt.millisecondsSinceEpoch,
              (appended.sentAt ?? _now).millisecondsSinceEpoch,
              appended.timeZoneId,
              appended.zoneRevision,
            ],
          );
          await tx.execute(
            '''UPDATE proactive_slots SET state='committed',executor=NULL,
lease_until=NULL,quota_reserved=0,quota_scopes='',defer_reason=NULL,updated_at=? WHERE slot_id=?''',
            [now, slot.slotId],
          );
          await _settleQuotaInTx(tx, slot);
          await _closeAttemptInTx(
            tx,
            slot,
            outcome: ProactiveAttemptOutcome.committed,
          );
          return DeliveryReceipt(messageId: appended.messageId);
      }
    });
  }

  /// Releases the current lease and schedules the same slot for a bounded
  /// retry at [dueAt] (for example a transient model failure). Returns false
  /// when [dueAt] lies outside the slot's validity: the slot then becomes a
  /// terminal failure receipt instead of retrying forever.
  Future<bool> retryLater(
    Lease lease,
    DateTime dueAt,
    String reason, {
    String? outcome,
  }) {
    return _db.transaction((tx) async {
      final existing = await _receiptInTx(tx, lease.taskId);
      if (existing != null) return false;
      final slot = await _requireLeaseInTx(tx, lease);
      if (!dueAt.isBefore(slot.validUntil)) {
        await _terminalizeInTx(
          tx,
          slot,
          state: _receiptStateFor(reason),
          reason: reason,
        );
        return false;
      }
      await _releaseClaimInTx(
        tx,
        slot,
        reason: reason,
        attemptOutcome: outcome ?? _attemptOutcomeFor(reason),
      );
      final now = _now.millisecondsSinceEpoch;
      await tx.execute(
        '''UPDATE proactive_slots SET state='scheduled',due_at=?,defer_reason=?,executor=NULL,
lease_until=NULL,quota_reserved=0,quota_scopes='',updated_at=? WHERE slot_id=?''',
        [dueAt.millisecondsSinceEpoch, reason, now, slot.slotId],
      );
      return true;
    });
  }

  // ---------------------------------------------------------------------------
  // Recovery and inspection
  // ---------------------------------------------------------------------------

  /// Startup/hibernate recovery: expired slots become terminal, expired leases
  /// return their slot to `scheduled` (pending attempts are closed without
  /// inventing usage), committed slots keep their receipts for the M1 replay,
  /// and quota reservations are recomputed from the surviving claims.
  Future<void> recover() => _db.transaction((tx) async {
    await _expireInTx(tx);
    final now = _now.millisecondsSinceEpoch;
    final rows = await tx.query(
      "SELECT * FROM proactive_slots WHERE state='claimed' AND lease_until<=?",
      [now],
    );
    for (final row in rows) {
      final slot = ProactiveSlot.fromRow(row);
      await _releaseClaimInTx(
        tx,
        slot,
        reason: 'lease_expired',
        keepGenerated: true,
      );
      await tx.execute(
        '''UPDATE proactive_slots SET state='scheduled',executor=NULL,
lease_until=NULL,quota_reserved=0,quota_scopes='',updated_at=? WHERE slot_id=?''',
        [now, slot.slotId],
      );
    }
    await _reconcileQuotaInTx(tx);
  });

  Future<ProactiveSlot?> slot(String slotId) =>
      _db.transaction((tx) => _slotInTx(tx, slotId));

  Future<List<ProactiveSlot>> slotsFor(
    String ownerId,
    String aiProfileId,
  ) async {
    final rows = await _db.query(
      '''SELECT * FROM proactive_slots WHERE owner_id=? AND ai_profile_id=?
ORDER BY created_at,slot_id''',
      [ownerId, aiProfileId],
    );
    return [for (final row in rows) ProactiveSlot.fromRow(row)];
  }

  Future<ProactiveReceipt?> receipt(String slotId) =>
      _db.transaction((tx) => _receiptInTx(tx, slotId));

  Future<List<ProactiveReceipt>> receiptsFor(
    String ownerId,
    String aiProfileId,
  ) async {
    final rows = await _db.query(
      '''SELECT * FROM proactive_receipts WHERE owner_id=? AND ai_profile_id=?
ORDER BY created_at,slot_id''',
      [ownerId, aiProfileId],
    );
    return [for (final row in rows) ProactiveReceipt.fromRow(row)];
  }

  Future<Map<String, Object?>> quotaRow(
    String ownerId,
    String billingDay,
    String scope,
    String scopeKey,
  ) async {
    final rows = await _db.query(
      '''SELECT * FROM proactive_quotas
WHERE owner_id=? AND billing_day=? AND scope=? AND scope_key=?''',
      [ownerId, billingDay, scope, scopeKey],
    );
    return rows.isEmpty ? const {} : rows.single;
  }

  // ---------------------------------------------------------------------------
  // Internals
  // ---------------------------------------------------------------------------

  ProactiveChannelAdapter _adapterFor(String channel) {
    final adapter = _adapters[channel];
    if (adapter == null) {
      throw R3Error.unsupported;
    }
    return adapter;
  }

  Future<ProactiveSlot?> _slotInTx(Tx tx, String slotId) async {
    final rows = await tx.query(
      'SELECT * FROM proactive_slots WHERE slot_id=?',
      [slotId],
    );
    return rows.isEmpty ? null : ProactiveSlot.fromRow(rows.single);
  }

  Future<ProactiveReceipt?> _receiptInTx(Tx tx, String slotId) async {
    final rows = await tx.query(
      'SELECT * FROM proactive_receipts WHERE slot_id=?',
      [slotId],
    );
    return rows.isEmpty ? null : ProactiveReceipt.fromRow(rows.single);
  }

  Future<ProactiveSlot> _requireLeaseInTx(Tx tx, Lease lease) async {
    final slot = await _slotInTx(tx, lease.taskId);
    if (slot == null) throw R3Error.staleGeneration;
    if (slot.state != ProactiveSlotState.claimed ||
        slot.leaseGeneration != lease.generation ||
        slot.executor != _executor ||
        slot.leaseUntil == null ||
        !slot.leaseUntil!.isAfter(_now)) {
      throw R3Error.staleGeneration;
    }
    return slot;
  }

  Future<bool> _visiblePlanTakenInTx(Tx tx, ProactiveSlot slot) async {
    final rows = await tx.query(
      '''SELECT slot_id FROM proactive_receipts
WHERE owner_id=? AND ai_profile_id=? AND local_day=? AND plan_slot=?
  AND state='sent' AND slot_id<>? LIMIT 1''',
      [slot.ownerId, slot.aiProfileId, slot.localDay, slot.planSlot, slot.slotId],
    );
    return rows.isNotEmpty;
  }

  Future<void> _terminalizeInTx(
    Tx tx,
    ProactiveSlot slot, {
    required String state,
    required String reason,
  }) async {
    final existing = await _receiptInTx(tx, slot.slotId);
    if (existing != null) return;
    await _releaseClaimInTx(tx, slot, reason: reason);
    final now = _now.millisecondsSinceEpoch;
    await tx.execute(
      '''UPDATE proactive_slots SET state='terminal',executor=NULL,
lease_until=NULL,quota_reserved=0,quota_scopes='',defer_reason=NULL,updated_at=? WHERE slot_id=?''',
      [now, slot.slotId],
    );
    await _writeReceiptInTx(tx, slot.slotId, state: state, reason: reason);
  }

  Future<void> _deferInTx(
    Tx tx,
    ProactiveSlot slot, {
    required DateTime dueAt,
    required String reason,
  }) async {
    // R3/T3: validity is `due + 15 minutes` (capped at the next plan point by
    // the planner). A *quiet* deferral moves the due instant itself, so its
    // catch-up window moves with it: a slow model that crossed into quiet is
    // still delivered at the quiet end, but only within 15 minutes of it.
    // Every other deferral (cooldown, retry, backoff) must fit inside the
    // existing window; nothing else may extend it, and a lease takeover or a
    // restart never refreshes it.
    final quiet = reason == 'quiet';
    final validUntil = quiet && dueAt.add(scheduleCatchUpWindow).isAfter(slot.validUntil)
        ? dueAt.add(scheduleCatchUpWindow)
        : slot.validUntil;
    if (!dueAt.isBefore(validUntil) || !validUntil.isAfter(_now)) {
      await _terminalizeInTx(
        tx,
        slot,
        state: ProactiveReceiptState.expired,
        reason: '$reason:beyond_validity',
      );
      return;
    }
    await _releaseClaimInTx(
      tx,
      slot,
      reason: reason,
      attemptOutcome: ProactiveAttemptOutcome.deferred,
    );
    final now = _now.millisecondsSinceEpoch;
    await tx.execute(
      '''UPDATE proactive_slots SET state='scheduled',due_at=?,valid_until=?,defer_reason=?,executor=NULL,
lease_until=NULL,quota_reserved=0,quota_scopes='',updated_at=? WHERE slot_id=?''',
      [
        dueAt.millisecondsSinceEpoch,
        validUntil.millisecondsSinceEpoch,
        reason,
        now,
        slot.slotId,
      ],
    );
  }

  Future<void> _releaseClaimInTx(
    Tx tx,
    ProactiveSlot slot, {
    required String reason,
    String? attemptOutcome,
    bool keepGenerated = false,
  }) async {
    if (slot.quotaReserved) {
      await _releaseQuotaInTx(tx, slot);
    }
    // A lease that merely elapsed keeps its completed generation attempt (and
    // sealed body) reusable by the next generation; every other release closes
    // both pending and generated attempts with the terminal outcome.
    final closable = keepGenerated
        ? "outcome='pending'"
        : "outcome IN ('pending','generated')";
    await tx.execute(
      '''UPDATE proactive_attempts SET outcome=?,failure_code=COALESCE(?,failure_code),
finished_at=COALESCE(finished_at,?)
WHERE slot_id=? AND lease_generation=? AND $closable''',
      [
        attemptOutcome ?? _attemptOutcomeFor(reason),
        reason,
        _now.millisecondsSinceEpoch,
        slot.slotId,
        slot.leaseGeneration,
      ],
    );
  }

  Future<void> _closeAttemptInTx(
    Tx tx,
    ProactiveSlot slot, {
    required String outcome,
  }) async {
    await tx.execute(
      '''UPDATE proactive_attempts SET outcome=?,finished_at=COALESCE(finished_at,?)
WHERE slot_id=? AND attempt_no=? AND outcome IN ('pending','generated','deferred')''',
      [outcome, _now.millisecondsSinceEpoch, slot.slotId, slot.attemptCount],
    );
  }

  Future<void> _writeReceiptInTx(
    Tx tx,
    String slotId, {
    required String state,
    required String reason,
  }) async {
    final slot = await _slotInTx(tx, slotId);
    if (slot == null) return;
    await tx.execute(
      '''INSERT INTO proactive_receipts
(slot_id,owner_id,ai_profile_id,channel,local_day,plan_slot,client_msg_id,
 message_id,state,reason,created_at,nominal_at)
VALUES(?,?,?,?,?,?,?,NULL,?,?,?,?)
ON CONFLICT(slot_id) DO NOTHING''',
      [
        slot.slotId,
        slot.ownerId,
        slot.aiProfileId,
        slot.channel,
        slot.localDay,
        slot.planSlot,
        proactiveClientMsgId(slot.channel, slot.slotId),
        state,
        reason,
        _now.millisecondsSinceEpoch,
        slot.nominalAt.millisecondsSinceEpoch,
      ],
    );
  }

  // ---------------------------------------------------------------------------
  // Quotas
  // ---------------------------------------------------------------------------

  Future<_QuotaDenial?> _reserveQuotaInTx(
    Tx tx,
    ProactiveSlot slot,
    List<ProactiveQuotaRule> quotas,
  ) async {
    final now = _now;
    for (final rule in quotas) {
      final row = await _quotaInTx(tx, slot, rule);
      final sent = row['sent_count']! as int;
      final reserved = row['reserved_count']! as int;
      final limit = rule.limit;
      if (limit != null && sent + reserved >= limit) {
        return _QuotaDenial(
          terminal: true,
          reason: 'quota_${rule.scope}_daily_cap',
        );
      }
      final cooldown = rule.cooldown;
      if (cooldown != null) {
        // Spacing spans billing days: the newest settled send of the scope,
        // not only today's row, decides whether the cooldown elapsed.
        final recent = await tx.query(
          '''SELECT MAX(last_sent_at) AS last FROM proactive_quotas
WHERE owner_id=? AND scope=? AND scope_key=?''',
          [slot.ownerId, rule.scope, rule.scopeKey],
        );
        final lastSent = _at(recent.single['last']);
        if (lastSent != null) {
          final next = lastSent.add(cooldown);
          if (next.isAfter(now)) {
            return _QuotaDenial(
              terminal: false,
              reason: 'quota_${rule.scope}_cooldown',
              dueAt: next,
            );
          }
        }
      }
    }
    for (final rule in quotas) {
      await tx.execute(
        '''UPDATE proactive_quotas SET reserved_count=reserved_count+1,updated_at=?
WHERE owner_id=? AND billing_day=? AND scope=? AND scope_key=?''',
        [
          _now.millisecondsSinceEpoch,
          slot.ownerId,
          slot.localDay,
          rule.scope,
          rule.scopeKey,
        ],
      );
    }
    return null;
  }

  Future<void> _settleQuotaInTx(Tx tx, ProactiveSlot slot) async {
    final now = _now.millisecondsSinceEpoch;
    for (final key in _reservedScopes(slot)) {
      final parts = key.split(':');
      await tx.execute(
        '''UPDATE proactive_quotas SET
reserved_count=MAX(reserved_count-1,0),sent_count=sent_count+1,
last_sent_at=?,updated_at=?
WHERE owner_id=? AND billing_day=? AND scope=? AND scope_key=?''',
        [now, now, slot.ownerId, slot.localDay, parts[0], parts[1]],
      );
    }
  }

  Future<void> _releaseQuotaInTx(Tx tx, ProactiveSlot slot) async {
    for (final key in _reservedScopes(slot)) {
      final parts = key.split(':');
      await tx.execute(
        '''UPDATE proactive_quotas SET reserved_count=MAX(reserved_count-1,0),updated_at=?
WHERE owner_id=? AND billing_day=? AND scope=? AND scope_key=?''',
        [
          _now.millisecondsSinceEpoch,
          slot.ownerId,
          slot.localDay,
          parts[0],
          parts[1],
        ],
      );
    }
  }

  List<String> _reservedScopes(ProactiveSlot slot) =>
      slot.quotaScopes.isEmpty ? const [] : slot.quotaScopes.split(',');

  Future<Map<String, Object?>> _quotaInTx(
    Tx tx,
    ProactiveSlot slot,
    ProactiveQuotaRule rule,
  ) async {
    await tx.execute(
      '''INSERT INTO proactive_quotas
(owner_id,billing_day,scope,scope_key,reserved_count,sent_count,updated_at)
VALUES(?,?,?,?,0,0,?) ON CONFLICT(owner_id,billing_day,scope,scope_key) DO NOTHING''',
      [
        slot.ownerId,
        slot.localDay,
        rule.scope,
        rule.scopeKey,
        _now.millisecondsSinceEpoch,
      ],
    );
    final rows = await tx.query(
      '''SELECT * FROM proactive_quotas
WHERE owner_id=? AND billing_day=? AND scope=? AND scope_key=?''',
      [slot.ownerId, slot.localDay, rule.scope, rule.scopeKey],
    );
    return rows.single;
  }

  /// Reservations are derived from surviving claims, so a crash between claim
  /// and commit can never leak a reserved slot forever.
  Future<void> _reconcileQuotaInTx(Tx tx) async {
    await tx.execute(
      '''UPDATE proactive_quotas SET reserved_count=(
SELECT COUNT(*) FROM proactive_slots s
WHERE s.owner_id=proactive_quotas.owner_id
  AND s.local_day=proactive_quotas.billing_day
  AND s.state='claimed' AND s.quota_reserved=1
  AND (',' || s.quota_scopes || ',') LIKE
      '%,' || proactive_quotas.scope || ':' || proactive_quotas.scope_key || ',%'
),updated_at=?''',
      [_now.millisecondsSinceEpoch],
    );
  }
}

final class _QuotaDenial {
  const _QuotaDenial({required this.terminal, required this.reason, this.dueAt});
  final bool terminal;
  final String reason;
  final DateTime? dueAt;
}

String _receiptStateFor(String reason) {
  if (ProactiveReceiptState.terminalStates.contains(reason)) return reason;
  if (reason.startsWith('quota')) return ProactiveReceiptState.quota;
  if (reason.startsWith('budget')) return ProactiveReceiptState.budget;
  if (reason.startsWith('model_unavailable')) {
    return ProactiveReceiptState.modelUnavailable;
  }
  if (reason.startsWith('expired') || reason.endsWith('beyond_validity')) {
    return ProactiveReceiptState.expired;
  }
  if (reason.startsWith('superseded')) return ProactiveReceiptState.superseded;
  if (reason.startsWith('cancelled')) return ProactiveReceiptState.cancelled;
  // R3/T3 keeps the revocation reasons distinct (`global_stop`, `level`,
  // `grant_revoked`, `zone_changed`, `plan_changed`) so the settings read can
  // explain *why* a plan was voided; all of them are terminal `revoked`
  // receipts and void any lease.
  if (reason.startsWith('revoked') ||
      reason == 'plan_changed' ||
      reason == 'level_revoked' ||
      reason == 'level' ||
      reason == 'grant_revoked' ||
      reason == 'global_stop' ||
      reason == 'zone_changed') {
    return ProactiveReceiptState.revoked;
  }
  return ProactiveReceiptState.failed;
}

String _attemptOutcomeFor(String reason) {
  const known = <String>{
    ProactiveAttemptOutcome.pending,
    ProactiveAttemptOutcome.generated,
    ProactiveAttemptOutcome.empty,
    ProactiveAttemptOutcome.invalid,
    ProactiveAttemptOutcome.deferred,
    ProactiveAttemptOutcome.expired,
    ProactiveAttemptOutcome.revoked,
    ProactiveAttemptOutcome.superseded,
    ProactiveAttemptOutcome.cancelled,
    ProactiveAttemptOutcome.quota,
    ProactiveAttemptOutcome.budget,
    ProactiveAttemptOutcome.modelUnavailable,
    ProactiveAttemptOutcome.failed,
    ProactiveAttemptOutcome.committed,
  };
  if (known.contains(reason)) return reason;
  if (reason.startsWith('quota')) return ProactiveAttemptOutcome.quota;
  if (reason.startsWith('budget')) return ProactiveAttemptOutcome.budget;
  if (reason.startsWith('model_unavailable')) {
    return ProactiveAttemptOutcome.modelUnavailable;
  }
  if (reason.startsWith('expired') ||
      reason == 'lease_expired' ||
      reason.endsWith('beyond_validity')) {
    return ProactiveAttemptOutcome.expired;
  }
  if (reason.startsWith('superseded')) return ProactiveAttemptOutcome.superseded;
  if (reason.startsWith('cancelled')) return ProactiveAttemptOutcome.cancelled;
  if (reason.startsWith('revoked') ||
      reason == 'plan_changed' ||
      reason == 'level' ||
      reason == 'grant_revoked' ||
      reason == 'global_stop' ||
      reason == 'zone_changed') {
    return ProactiveAttemptOutcome.revoked;
  }
  return ProactiveAttemptOutcome.failed;
}

DateTime? _at(Object? ms) =>
    ms is int ? DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true) : null;
