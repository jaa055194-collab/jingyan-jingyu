import 'dart:convert';

import 'package:jingyu_core/jingyu_core.dart';

import '../../storage/database.dart';
import '../../storage/owner_ai_time_zones.dart';
import 'proactive_history.dart';
import 'proactive_slots.dart';

/// R3/T3 shared schedule-time helpers for both proactive channels.
///
/// The rule greeting and the model proactive deliberately share these
/// functions: one `(owner, AI)` zone, one DST/quiet/catch-up resolution and one
/// settings read projection, so the settings page can never show two
/// contradicting "next plan" answers for the same zone.

/// Builds the core quiet window from the persisted local minutes.
QuietWindow proactiveQuietWindow(int startMinute, int endMinute) =>
    QuietWindow(startMinute: startMinute, endMinute: endMinute);

/// Maps resolved core plan points to durable slot plan points.
///
/// The logical slot identity is the *requested* local day + plan minute, so a
/// repeated civil hour (fall-back) is one slot and a zone switch cannot invent
/// a second occurrence for an already-sent local day/minute key.
List<ProactivePlanPoint> proactivePlanPoints({
  required ScheduleTimeResolver resolver,
  required String owner,
  required String ai,
  required String channel,
  required int revision,
  required int localMinute,
  required int quietStart,
  required int quietEnd,
  required DateTime from,
  required DateTime through,
  String planId = 'owner_ai',
}) {
  final points = resolver.planPoints(
    fromUtc: from,
    throughUtc: through,
    localMinute: localMinute,
    quiet: proactiveQuietWindow(quietStart, quietEnd),
  );
  return [
    for (final point in points)
      ProactivePlanPoint(
        ownerId: owner,
        aiProfileId: ai,
        channel: channel,
        planId: planId,
        localDay: point.localDay,
        planSlot: point.planSlot,
        nominalAt: point.nominalAtUtc,
        dueAt: point.dueAtUtc,
        validUntil: point.validUntilUtc,
        planRevision: revision,
      ),
  ];
}

/// Reads the shared zone row and resolves it against a plan row's legacy
/// offset in one call (used by the channel gates and append paths).
Future<({ScheduleTimeResolver resolver, OwnerAiTimeZone? zone})>
proactiveResolverInTx(
  Tx tx,
  String owner,
  String ai, {
  int? legacyOffsetMinutes,
}) async {
  final zone = await OwnerAiTimeZones.readInTx(tx, owner, ai);
  return (
    resolver: OwnerAiTimeZones.resolverFor(
      zone,
      legacyOffsetMinutes: legacyOffsetMinutes,
    ),
    zone: zone,
  );
}

/// The next `(nominal, due)` pair persisted on a settings row (legacy cursor
/// fields, kept for compatibility with the existing reads).
({DateTime nominal, DateTime due})? proactiveNextAfter(
  ScheduleTimeResolver resolver,
  DateTime cutoff, {
  required int localMinute,
  required int quietStart,
  required int quietEnd,
}) {
  final next = resolver.nextPlanPoint(
    afterUtc: cutoff,
    localMinute: localMinute,
    quiet: proactiveQuietWindow(quietStart, quietEnd),
  );
  return next == null
      ? null
      : (nominal: next.nominalAtUtc, due: next.dueAtUtc);
}

/// Applies an explicit `timeZoneId` settings write for one `(owner, AI)`.
///
/// In the caller's transaction this:
/// * upserts the shared zone row and increments `zone_revision` on a switch
///   (including clearing back to the legacy offset), storing the switch UTC;
/// * revokes both channels' outstanding slots and leases (`zone_changed`), so
///   only the old *execution right* is voided — sent receipts, their original
///   plan day and the quota/cooldown evidence are preserved;
/// * advances the other channel's scan watermark to [cutoff] and bumps its
///   plan revision, so a switch never replays or backfills a past window and
///   the next point is the first future point in the new zone;
/// * writes an audit row (and the model-proactive history when available).
///
/// The caller updates its own settings row (revision, cursor, history).
/// Returns the stored zone, or null when there is nothing to persist.
Future<OwnerAiTimeZone?> applyOwnerAiTimeZoneInTx(
  Tx tx, {
  required String owner,
  required String ai,
  required String originChannel,
  required String? timeZoneId,
  required int? offsetMinutes,
  required DateTime now,
  required DateTime cutoff,
  required ProactiveSlotEngine engine,
  required String actor,
  ProactiveHistoryStore? history,
}) async {
  final existing = await OwnerAiTimeZones.readInTx(tx, owner, ai);
  if (existing == null && timeZoneId == null) return null;
  final changed = existing?.timeZoneId != timeZoneId;
  final revision = changed
      ? (existing?.zoneRevision ?? 0) + 1
      : existing?.zoneRevision ?? 0;
  final nowMs = now.millisecondsSinceEpoch;
  await tx.execute(
    '''
INSERT INTO owner_ai_time_zones
(owner_id,ai_profile_id,time_zone_id,zone_revision,offset_minutes,switched_at,updated_at)
VALUES(?,?,?,?,?,?,?) ON CONFLICT(owner_id,ai_profile_id) DO UPDATE SET
time_zone_id=excluded.time_zone_id,zone_revision=excluded.zone_revision,
offset_minutes=excluded.offset_minutes,switched_at=excluded.switched_at,
updated_at=excluded.updated_at''',
    [
      owner,
      ai,
      timeZoneId,
      revision,
      offsetMinutes ?? existing?.offsetMinutes,
      changed ? nowMs : existing?.switchedAt?.millisecondsSinceEpoch,
      nowMs,
    ],
  );
  final zone = await OwnerAiTimeZones.readInTx(tx, owner, ai);
  if (!changed) return zone;

  for (final channel in ProactiveChannel.values) {
    await engine.revokePlanInTx(
      tx,
      ownerId: owner,
      aiProfileId: ai,
      channel: channel,
      reason: 'zone_changed',
    );
  }

  final cutoffMs = cutoff.millisecondsSinceEpoch;
  if (originChannel != ProactiveChannel.ruleGreeting) {
    await _retimeGreetingInTx(tx, owner, ai, zone, cutoffMs, nowMs);
  }
  if (originChannel != ProactiveChannel.modelProactive) {
    await _retimeModelInTx(
      tx,
      owner,
      ai,
      zone,
      cutoffMs,
      nowMs,
      history,
      actor,
    );
  }
  await tx.execute(
    'INSERT INTO audit_log (at,actor_id,action,target_kind,target_id,meta) VALUES(?,?,?,?,?,?)',
    [
      now.toIso8601String(),
      actor,
      'owner_ai_time_zone.changed',
      'ai_profile',
      ai,
      jsonEncode({
        'timeZoneId': timeZoneId,
        'previousTimeZoneId': existing?.timeZoneId,
        'zoneRevision': revision,
        'originChannel': originChannel,
      }),
    ],
  );
  return zone;
}

Future<void> _retimeGreetingInTx(
  Tx tx,
  String owner,
  String ai,
  OwnerAiTimeZone? zone,
  int cutoffMs,
  int nowMs,
) async {
  final row = (await tx.query(
    'SELECT * FROM owner_rule_greetings WHERE owner_id=? AND ai_profile_id=?',
    [owner, ai],
  )).singleOrNull;
  if (row == null) return;
  final enabled = row['conversation_id'] != null;
  final resolver = OwnerAiTimeZones.resolverFor(
    zone,
    legacyOffsetMinutes: row['offset_minutes'] as int?,
  );
  final next = enabled
      ? proactiveNextAfter(
          resolver,
          DateTime.fromMillisecondsSinceEpoch(cutoffMs, isUtc: true),
          localMinute: row['local_minute']! as int,
          quietStart: row['quiet_start']! as int,
          quietEnd: row['quiet_end']! as int,
        )
      : null;
  await tx.execute(
    '''UPDATE owner_rule_greetings SET revision=revision+1,nominal_at=?,due_at=?,
observed_through=MAX(COALESCE(observed_through,0),?)
WHERE owner_id=? AND ai_profile_id=?''',
    [
      next?.nominal.millisecondsSinceEpoch,
      next?.due.millisecondsSinceEpoch,
      cutoffMs,
      owner,
      ai,
    ],
  );
}

Future<void> _retimeModelInTx(
  Tx tx,
  String owner,
  String ai,
  OwnerAiTimeZone? zone,
  int cutoffMs,
  int nowMs,
  ProactiveHistoryStore? history,
  String actor,
) async {
  final row = (await tx.query(
    'SELECT * FROM owner_model_proactive WHERE owner_id=? AND ai_profile_id=?',
    [owner, ai],
  )).singleOrNull;
  if (row == null) return;
  final enabled = row['conversation_id'] != null;
  final resolver = OwnerAiTimeZones.resolverFor(
    zone,
    legacyOffsetMinutes: row['offset_minutes'] as int?,
  );
  final next = enabled
      ? proactiveNextAfter(
          resolver,
          DateTime.fromMillisecondsSinceEpoch(cutoffMs, isUtc: true),
          localMinute: row['local_minute']! as int,
          quietStart: row['quiet_start']! as int,
          quietEnd: row['quiet_end']! as int,
        )
      : null;
  final columns = await tx.query('PRAGMA table_info(owner_model_proactive)');
  final modern = columns.any((column) => column['name'] == 'changed_at');
  final revision = row['revision']! as int;
  await tx.execute(
    modern
        ? '''UPDATE owner_model_proactive SET revision=?,nominal_at=?,due_at=?,
observed_through=MAX(COALESCE(observed_through,0),?),changed_at=?,changed_by='owner'
WHERE owner_id=? AND ai_profile_id=?'''
        : '''UPDATE owner_model_proactive SET revision=?,nominal_at=?,due_at=?,
observed_through=MAX(COALESCE(observed_through,0),?)
WHERE owner_id=? AND ai_profile_id=?''',
    [
      revision + 1,
      next?.nominal.millisecondsSinceEpoch,
      next?.due.millisecondsSinceEpoch,
      cutoffMs,
      if (modern) DateTime.fromMillisecondsSinceEpoch(nowMs, isUtc: true).toIso8601String(),
      owner,
      ai,
    ],
  );
  if (history != null && modern) {
    ProactiveSettingsSnapshot snapshot(int rev) => ProactiveSettingsSnapshot(
      revision: rev,
      localMinute: row['local_minute']! as int,
      offsetMinutes: row['offset_reported'] == 0
          ? null
          : row['offset_minutes'] as int?,
      quietStartMinute: row['quiet_start']! as int,
      quietEndMinute: row['quiet_end']! as int,
      intervalMinutes: row['interval_minutes']! as int,
      dailyLimit: row['daily_limit'] as int? ?? 3,
      timeZoneId: zone?.timeZoneId,
    );
    await history.recordInTx(
      tx,
      owner: owner,
      ai: AiId.parse(ai),
      revision: revision + 1,
      actor: actor == owner ? 'owner' : 'self',
      reason: '主人切换时区（规则问候与模型主动共用）',
      before: snapshot(revision),
      after: snapshot(revision + 1),
    );
  }
}

/// R3/T3 settings read projection: next plan point (nominal local, UTC due,
/// quiet deferral, catch-up deadline), the pending state with its machine
/// reason and the last skip explanation. Never invents a local time for an
/// unknown zone and never reports a reply-waiting state.
Future<Map<String, Object?>> proactiveScheduleStatusInTx(
  Tx tx, {
  required String owner,
  required String ai,
  required String channel,
  required Map<String, Object?>? row,
  required OwnerAiTimeZone? zone,
  required DateTime now,
  required bool planOn,
  required bool grantOk,
  required bool globalBlocked,
  required bool levelOk,
  required bool budgetReady,
  bool configured = false,
  bool hasLiveGrant = true,
  int defaultLocalMinute = 540,
  int defaultQuietStart = 1380,
  int defaultQuietEnd = 480,
}) async {
  final resolver = OwnerAiTimeZones.resolverFor(
    zone,
    legacyOffsetMinutes: row?['offset_minutes'] as int?,
  );
  final localMinute = row?['local_minute'] as int? ?? defaultLocalMinute;
  final quietStart = row?['quiet_start'] as int? ?? defaultQuietStart;
  final quietEnd = row?['quiet_end'] as int? ?? defaultQuietEnd;
  final quiet = proactiveQuietWindow(quietStart, quietEnd);
  final source = switch (resolver.source) {
    ScheduleTimeSource.iana => 'iana',
    ScheduleTimeSource.legacyOffset => 'legacy_offset',
    ScheduleTimeSource.unknown => 'unknown',
  };

  String? blockedReason() {
    // Order matters: a global stop and a revoked grant/level clear the plan's
    // conversation pointer too, so they are named before the generic
    // "plan disabled". A never-configured row is simply plan_disabled.
    if (globalBlocked) return 'global_stop';
    if (!configured) return 'plan_disabled';
    if (!planOn) {
      if (!hasLiveGrant) return 'grant_revoked';
      if (!levelOk) return 'level';
      return 'plan_disabled';
    }
    if (!grantOk) return 'grant_revoked';
    if (!levelOk) return 'level';
    if (!budgetReady) return 'budget';
    if (!resolver.isKnown) return 'zone_unknown';
    return null;
  }

  final pendingRows = await tx.query(
    '''SELECT * FROM proactive_slots
WHERE owner_id=? AND ai_profile_id=? AND channel=?
  AND state IN ('scheduled','claimed') AND valid_until>?
ORDER BY due_at,slot_id LIMIT 1''',
    [owner, ai, channel, now.millisecondsSinceEpoch],
  );
  final pending = pendingRows.isEmpty
      ? null
      : ProactiveSlot.fromRow(pendingRows.single);

  String? localLabel(DateTime? instant) {
    if (instant == null) return null;
    final wall = resolver.localWall(instant);
    if (wall == null) return null;
    return '${_dayKey(wall)} ${_two(wall.hour)}:${_two(wall.minute)}';
  }

  String? nextNominalLocal;
  String? nextDueLocal;
  DateTime? nextNominalAt;
  DateTime? nextDueAt;
  DateTime? nextCatchUpUntil;
  String? nextLocalDay;
  int? nextPlanSlot;
  bool? deferredByQuiet;
  var pendingState = 'scheduled';
  String? pendingReason;

  // Cross-field invariants the settings client enforces:
  // `nextDueUtc >= nextNominalAtUtc` and `nextCatchUpUntilUtc >= nextDueUtc`.
  // Rows written by this revision always satisfy both; historical rows are
  // clamped on read instead of breaking the whole settings page.
  DateTime atLeast(DateTime value, DateTime floor) =>
      value.isBefore(floor) ? floor : value;

  final blocked = blockedReason();
  if (pending != null) {
    nextNominalAt = pending.nominalAt;
    nextDueAt = atLeast(pending.dueAt, pending.nominalAt);
    nextCatchUpUntil = atLeast(pending.validUntil, nextDueAt);
    nextLocalDay = pending.localDay;
    nextPlanSlot = pending.planSlot;
    // A quiet deferral either came from the plan point itself (due moved at
    // registration) or from a later `quiet` deferral (slow model). A cooldown
    // deferral is not a quiet deferral.
    deferredByQuiet =
        !pending.dueAt.isAtSameMomentAs(pending.nominalAt) &&
        (pending.deferReason == null || pending.deferReason == 'quiet');
    if (blocked == 'plan_disabled') {
      pendingState = 'disabled';
      pendingReason = blocked;
    } else if (blocked != null) {
      pendingState = 'blocked';
      pendingReason = blocked;
    } else if (pending.state == ProactiveSlotState.claimed) {
      pendingState = 'claimed';
    } else if (!pending.dueAt.isAfter(now)) {
      pendingState = 'due';
    } else if (pending.deferReason != null ||
        !pending.dueAt.isAtSameMomentAs(pending.nominalAt)) {
      pendingState = 'deferred';
      pendingReason = pending.deferReason ?? 'quiet';
    }
  } else if (planOn && resolver.isKnown) {
    // No pending slot: look for the next future plan point. A logical slot
    // that was already sent (possibly under another zone before a switch) is
    // never shown as "next" and never re-sent; a terminal slot is shown as
    // blocked with its receipt's skip reason.
    var probe = now;
    for (var attempt = 0; attempt < 8; attempt++) {
      final next = resolver.nextPlanPoint(
        afterUtc: probe,
        localMinute: localMinute,
        quiet: quiet,
      );
      if (next == null) break;
      final sentRows = await tx.query(
        '''SELECT slot_id FROM proactive_receipts
WHERE owner_id=? AND ai_profile_id=? AND local_day=? AND plan_slot=? AND state='sent'
LIMIT 1''',
        [owner, ai, next.localDay, next.planSlot],
      );
      if (sentRows.isNotEmpty) {
        probe = next.nominalAtUtc;
        continue;
      }
      final slotId = proactiveSlotId(
        ownerId: owner,
        aiProfileId: ai,
        channel: channel,
        planId: 'owner_ai',
        localDay: next.localDay,
        planSlot: next.planSlot,
      );
      final existingRows = await tx.query(
        'SELECT * FROM proactive_slots WHERE slot_id=?',
        [slotId],
      );
      if (existingRows.isNotEmpty) {
        final existing = ProactiveSlot.fromRow(existingRows.single);
        // A terminal slot from an *earlier occurrence* of the same logical
        // key (the same local day/plan minute registered under the previous
        // zone before a switch) is a skipped occurrence, not this zone's next
        // plan: advance to the next distinct point and let `lastSkip*` explain
        // the skip. Only a slot for this exact nominal instant is shown as
        // blocked with its receipt reason.
        if (existing.state == ProactiveSlotState.terminal &&
            !existing.nominalAt.isAtSameMomentAs(next.nominalAtUtc)) {
          probe = next.nominalAtUtc;
          continue;
        }
        nextNominalAt = existing.nominalAt;
        nextDueAt = atLeast(existing.dueAt, existing.nominalAt);
        nextCatchUpUntil = atLeast(existing.validUntil, nextDueAt);
        nextLocalDay = existing.localDay;
        nextPlanSlot = existing.planSlot;
        deferredByQuiet = !existing.dueAt.isAtSameMomentAs(existing.nominalAt);
        if (existing.state == ProactiveSlotState.terminal) {
          final receiptRows = await tx.query(
            'SELECT * FROM proactive_receipts WHERE slot_id=?',
            [slotId],
          );
          final receipt = receiptRows.isEmpty
              ? null
              : ProactiveReceipt.fromRow(receiptRows.single);
          pendingState = 'blocked';
          pendingReason = receipt == null ? 'expired' : _skipReason(receipt);
        }
        break;
      }
      nextNominalAt = next.nominalAtUtc;
      nextDueAt = atLeast(next.dueAtUtc, next.nominalAtUtc);
      nextCatchUpUntil = atLeast(next.validUntilUtc, nextDueAt);
      nextLocalDay = next.localDay;
      nextPlanSlot = next.planSlot;
      deferredByQuiet = next.deferredByQuiet;
      break;
    }
    if (blocked == 'plan_disabled') {
      pendingState = 'disabled';
      pendingReason = blocked;
      deferredByQuiet = null;
    } else if (blocked != null) {
      pendingState = 'blocked';
      pendingReason = blocked;
    }
  } else if (blocked == 'plan_disabled') {
    pendingState = 'disabled';
    pendingReason = blocked;
  } else if (blocked != null) {
    pendingState = 'blocked';
    pendingReason = blocked;
  }
  // The *requested* nominal local wall time (the logical plan minute, e.g.
  // 02:30 on a spring-forward gap day), while `nextNominalAtUtc` is the DST
  // resolved legal instant (03:00 EDT). `nextDueLocal` is the quiet-deferred
  // wall time of the due instant. Keeping nominal-local requested vs resolved
  // UTC separate is exactly what makes a DST gap explainable.
  nextNominalLocal = nextLocalDay == null || nextPlanSlot == null
      ? null
      : '$nextLocalDay ${_two(nextPlanSlot ~/ 60)}:${_two(nextPlanSlot % 60)}';
  nextDueLocal = localLabel(nextDueAt);

  final skipRows = await tx.query(
    '''SELECT * FROM proactive_receipts
WHERE owner_id=? AND ai_profile_id=? AND channel=? AND state<>'sent'
ORDER BY created_at DESC,rowid DESC LIMIT 1''',
    [owner, ai, channel],
  );
  final skip = skipRows.isEmpty ? null : ProactiveReceipt.fromRow(skipRows.single);
  final attemptRows = await tx.query(
    '''SELECT MAX(a.started_at) AS last FROM proactive_attempts a
JOIN proactive_slots s ON s.slot_id=a.slot_id
WHERE s.owner_id=? AND s.ai_profile_id=? AND s.channel=?''',
    [owner, ai, channel],
  );
  final receiptRows = await tx.query(
    '''SELECT MAX(created_at) AS last FROM proactive_receipts
WHERE owner_id=? AND ai_profile_id=? AND channel=?''',
    [owner, ai, channel],
  );
  int? lastAttemptMs;
  for (final value in [
    attemptRows.single['last'],
    receiptRows.single['last'],
  ]) {
    if (value is int && (lastAttemptMs == null || value > lastAttemptMs)) {
      lastAttemptMs = value;
    }
  }

  return <String, Object?>{
    'timeZoneId': resolver.timeZoneId,
    'zoneRevision': zone?.zoneRevision ?? 0,
    'timeZoneSource': source,
    'effectiveOffsetMinutes': resolver.offsetMinutesAt(now),
    'zoneDataVersion': resolver.zoneDataVersion,
    'catchUpMinutes': scheduleCatchUpWindow.inMinutes,
    'nextPlanLocalDay': nextLocalDay,
    'nextPlanSlot': nextPlanSlot,
    'nextNominalLocal': nextNominalLocal,
    'nextDueLocal': nextDueLocal,
    'nextNominalAtUtc': nextNominalAt?.toUtc().toIso8601String(),
    'nextDueUtc': nextDueAt?.toUtc().toIso8601String(),
    'nextCatchUpUntilUtc': nextCatchUpUntil?.toUtc().toIso8601String(),
    'nextDeferredByQuiet': deferredByQuiet,
    'pendingState': pendingState,
    'pendingReason': pendingReason,
    'lastAttemptAt': lastAttemptMs == null
        ? null
        : DateTime.fromMillisecondsSinceEpoch(
            lastAttemptMs,
            isUtc: true,
          ).toIso8601String(),
    'lastSkipReason': skip == null ? null : _skipReason(skip),
    // Same machine vocabulary as `lastSkipReason`, never a Dart enum toString.
    'lastSkipDetail': skip == null ? null : (skip.reason ?? _skipReason(skip)),
    'lastSkipAt': skip?.createdAt.toUtc().toIso8601String(),
    'asOf': now.toUtc().toIso8601String(),
  };
}

/// Closed skip-reason vocabulary for the settings page. There is deliberately
/// no "waiting for a reply" value: T2 removed the unreplied stop/throttle and
/// T3 never reintroduces it.
String _skipReason(ProactiveReceipt receipt) {
  final reason = receipt.reason ?? '';
  if (reason == 'zone_changed') return 'zone_changed';
  if (reason == 'zone_unknown') return 'zone_unknown';
  if (reason == 'global_stop') return 'global_stop';
  if (reason == 'level' || reason == 'level_revoked') return 'level';
  if (reason == 'grant_revoked' || reason == 'revoked') {
    return 'grant_revoked';
  }
  // A plan-revision bump replaced this occurrence; `lastSkipDetail` keeps the
  // raw `plan_changed` reason while the settings vocabulary says superseded.
  if (reason == 'plan_changed') return 'superseded';
  // `*:beyond_validity` terminal receipts keep their terminal state (often
  // `expired`) but the skip *reason* is the gate that could not fit: a 24h
  // cooldown across DST is `quota`, not a mysterious expiry.
  if (reason.startsWith('quiet')) return 'quiet';
  if (reason.startsWith('quota')) return 'quota';
  if (reason.startsWith('budget')) return 'budget';
  if (reason.startsWith('model_unavailable')) return 'model_unavailable';
  if (reason.startsWith('expired')) return 'expired';
  if (reason.startsWith('cancelled')) return 'cancelled';
  if (reason.startsWith('superseded')) return 'superseded';
  switch (receipt.state) {
    case ProactiveReceiptState.expired:
      return 'expired';
    case ProactiveReceiptState.quota:
      return 'quota';
    case ProactiveReceiptState.budget:
      return 'budget';
    case ProactiveReceiptState.modelUnavailable:
      return 'model_unavailable';
    case ProactiveReceiptState.cancelled:
      return 'cancelled';
    case ProactiveReceiptState.superseded:
      return 'superseded';
    case ProactiveReceiptState.revoked:
      return reason == 'level_revoked' ? 'level' : 'grant_revoked';
    default:
      return 'failed';
  }
}

String _dayKey(DateTime wall) {
  final month = wall.month.toString().padLeft(2, '0');
  final day = wall.day.toString().padLeft(2, '0');
  return '${wall.year.toString().padLeft(4, '0')}-$month-$day';
}

String _two(int value) => value.toString().padLeft(2, '0');
