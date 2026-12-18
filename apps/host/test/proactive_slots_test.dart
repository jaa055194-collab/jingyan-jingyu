import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_core/request_time.dart';
import 'package:jingyu_host/src/ai/life/proactive_slots.dart';
import 'package:jingyu_host/src/composition/migration_plan.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/database.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:test/test.dart';

/// In-memory channel adapter: gate decisions come from a programmable
/// callback, successful appends are recorded as visible messages.
final class _FakeAdapter implements ProactiveChannelAdapter {
  _FakeAdapter(this.channel, {this.model = false});

  final String channel;
  final bool model;
  final List<String> appended = [];

  ProactiveGateDecision Function(ProactiveSlot slot, int calls, bool commit)
  gate = (slot, calls, commit) => const ProactiveGateAllow();

  int gateCalls = 0;

  @override
  Future<ProactiveGateDecision> gateInTx(
    Tx tx,
    ProactiveSlot slot, {
    required bool commit,
  }) async {
    gateCalls++;
    return gate(slot, gateCalls, commit);
  }

  @override
  Future<ProactiveAppendResult> appendInTx(
    Tx tx,
    ProactiveSlot slot, {
    required String? body,
    required int attemptNo,
  }) async {
    appended.add('${slot.slotId}|${body ?? ''}');
    return ProactiveAppendResult(messageId: 'msg_${appended.length}');
  }

  @override
  String? requestIdFor(ProactiveSlot slot, int attemptNo) =>
      model ? 'req_${slot.slotId}_$attemptNo' : null;
}

void main() {
  late Directory dir;
  late String path;
  late FakeClock clock;
  final opened = <SqliteDatabase>[];

  Future<SqliteDatabase> open() async {
    final db = await SqliteDatabase.open(path, migrations: defaultMigrationPlan());
    opened.add(db);
    return db;
  }

  // 2026-12-17 09:00 Asia/Shanghai == 01:00 UTC.
  DateTime utc(int day, int hour, [int minute = 0]) =>
      DateTime.utc(2026, 12, day, hour, minute);

  ProactivePlanPoint point({
    String owner = 'owner-a',
    String ai = 'ai-1',
    String channel = ProactiveChannel.modelProactive,
    String? planId,
    String day = '2026-12-17',
    int slot = 540,
    DateTime? nominalAt,
    DateTime? dueAt,
    DateTime? validUntil,
    int revision = 1,
  }) {
    final nominal = nominalAt ?? utc(17, 1);
    final due = dueAt ?? nominal;
    return ProactivePlanPoint(
      ownerId: owner,
      aiProfileId: ai,
      channel: channel,
      planId: planId ?? 'conv-$ai',
      localDay: day,
      planSlot: slot,
      nominalAt: nominal,
      dueAt: due,
      validUntil: validUntil ?? due.add(const Duration(hours: 12)),
      planRevision: revision,
    );
  }

  Future<void> seedAccounts(SqliteDatabase db) async {
    for (final owner in ['owner-a', 'owner-b']) {
      await db.execute(
        '''INSERT INTO account(id,display_name,kind,is_admin,disabled,password_hash,failed_passwords,locked_until)
VALUES(?,?,'human',0,0,'hash',0,0)''',
        [owner, owner],
      );
    }
    for (final ai in [
      ('ai-1', 'ai-acc-1', 'owner-a'),
      ('ai-2', 'ai-acc-2', 'owner-a'),
      ('ai-3', 'ai-acc-3', 'owner-b'),
    ]) {
      await db.execute(
        '''INSERT INTO account(id,display_name,kind,is_admin,disabled,password_hash,failed_passwords,locked_until)
VALUES(?,?,'ai',0,0,NULL,0,0)''',
        [ai.$2, ai.$2],
      );
      await db.execute(
        'INSERT INTO ai_profile(id,account_id) VALUES(?,?)',
        [ai.$1, ai.$2],
      );
      await db.execute(
        'INSERT INTO ai_operator(ai_id,operator_id) VALUES(?,?)',
        [ai.$2, ai.$3],
      );
    }
  }

  ProactiveSlotEngine engine(
    SqliteDatabase db, {
    String executor = 'host-a',
    _FakeAdapter? model,
    _FakeAdapter? rule,
    RequestTimeClock? requestClock,
    Duration lease = const Duration(seconds: 60),
  }) => ProactiveSlotEngine(
    database: db,
    clock: clock,
    executor: executor,
    adapters: {
      ProactiveChannel.modelProactive: model ?? _FakeAdapter(ProactiveChannel.modelProactive, model: true),
      ProactiveChannel.ruleGreeting: rule ?? _FakeAdapter(ProactiveChannel.ruleGreeting),
    },
    cipher: AesGcmColumnCipher(List<int>.generate(32, (i) => i)),
    requestClock: requestClock,
    leaseDuration: lease,
  );

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('proactive-slots-');
    path = '${dir.path}/host.sqlite';
    clock = FakeClock(utc(17, 1, 5));
    final db = await open();
    await seedAccounts(db);
  });

  tearDown(() async {
    for (final db in opened.reversed) {
      await db.close();
    }
    opened.clear();
    await dir.delete(recursive: true);
  });

  test('migration 1315 creates the four records and survives restart', () async {
    final db = opened.single;
    expect(await db.schemaVersion(), greaterThanOrEqualTo(1315));
    final tables = (await db.query(
      "SELECT name FROM sqlite_master WHERE type='table'",
    )).map((r) => r['name']).toSet();
    expect(
      tables,
      containsAll([
        'proactive_slots',
        'proactive_attempts',
        'proactive_receipts',
        'proactive_quotas',
      ]),
    );
    final e = engine(db);
    final p = point();
    await e.register([p]);
    expect(await e.slot(p.slotId), isNotNull);
    await opened.removeLast().close();
    final reopened = await open();
    final e2 = engine(reopened);
    final loaded = await e2.slot(p.slotId);
    expect(loaded!.state, ProactiveSlotState.scheduled);
    expect(loaded.planSlot, 540);
    expect(await reopened.integrityCheck(), 'ok');
  });

  test('registration is idempotent and elapses past points directly', () async {
    final db = opened.single;
    final e = engine(db);
    final p = point();
    await e.register([p]);
    await e.register([p]);
    expect((await e.slotsFor('owner-a', 'ai-1')).length, 1);

    // 08:00 slot whose validity ended at 09:00 before the scan at 09:05.
    final past = point(
      slot: 480,
      nominalAt: utc(17, 0),
      dueAt: utc(17, 0),
      validUntil: utc(17, 1),
    );
    await e.register([past]);
    final slot = await e.slot(past.slotId);
    expect(slot!.state, ProactiveSlotState.terminal);
    final receipt = await e.receipt(past.slotId);
    expect(receipt!.state, ProactiveReceiptState.expired);
    expect(receipt.messageId, isNull);

    final claims = await e.claimDueSlots(clock.now().toUtc(), 10);
    expect(claims.map((c) => c.slot.slotId), [p.slotId]);
  });

  test('cross-day rescan keeps only the newest valid slot of a plan', () async {
    final db = opened.single;
    final e = engine(db);
    clock.set(utc(18, 1, 5)); // 09:05 local on 2026-12-18
    // The host slept through two days. The scan covers Dec 16 → Dec 18, each
    // point valid until the next one is due.
    final p16 = point(
      day: '2026-12-16',
      nominalAt: DateTime.utc(2026, 12, 16, 1),
      dueAt: DateTime.utc(2026, 12, 16, 1),
      validUntil: DateTime.utc(2026, 12, 17, 1),
    );
    final p17 = point(
      day: '2026-12-17',
      nominalAt: DateTime.utc(2026, 12, 17, 1),
      dueAt: DateTime.utc(2026, 12, 17, 1),
      validUntil: DateTime.utc(2026, 12, 18, 1),
    );
    final p18 = point(
      day: '2026-12-18',
      nominalAt: DateTime.utc(2026, 12, 18, 1),
      dueAt: DateTime.utc(2026, 12, 18, 1),
      validUntil: DateTime.utc(2026, 12, 19, 1),
    );
    await e.register([p16, p17, p18]);
    final slots = await e.slotsFor('owner-a', 'ai-1');
    final byId = {for (final s in slots) s.slotId: s};
    expect(byId[p16.slotId]!.state, ProactiveSlotState.terminal);
    expect((await e.receipt(p16.slotId))!.state, ProactiveReceiptState.expired);
    expect(byId[p17.slotId]!.state, ProactiveSlotState.terminal);
    expect((await e.receipt(p17.slotId))!.state, ProactiveReceiptState.expired);
    expect(byId[p18.slotId]!.state, ProactiveSlotState.scheduled);
    final claims = await e.claimDueSlots(clock.now().toUtc(), 10);
    expect(claims.map((c) => c.slot.slotId), [p18.slotId]);
  });

  test('two executors racing one slot: exactly one lease, one visible message', () async {
    final db = opened.single;
    final modelA = _FakeAdapter(ProactiveChannel.modelProactive, model: true);
    final modelB = _FakeAdapter(ProactiveChannel.modelProactive, model: true);
    final a = engine(db, executor: 'host-a', model: modelA);
    final b = engine(db, executor: 'host-b', model: modelB);
    final p = point();
    await a.register([p]);

    // Two executors race inside the same host: SQLite serializes the claim
    // transactions and the conditional update lets exactly one in.
    final results = await Future.wait([
      a.claimDueSlots(clock.now().toUtc(), 10),
      b.claimDueSlots(clock.now().toUtc(), 10),
    ]);
    expect(
      results[0].length + results[1].length,
      1,
      reason: 'only one executor may claim the slot',
    );
    final winnerIsA = results[0].isNotEmpty;
    final w = winnerIsA ? a : b;
    final l = winnerIsA ? b : a;
    final winner = (winnerIsA ? results[0] : results[1]).single;
    final attempt = await w.beginAttempt(winner.lease);
    await w.markCallIssued(winner.lease, attempt.attemptNo);
    await w.finishAttempt(
      winner.lease,
      attempt.attemptNo,
      ProactiveAttemptOutcome.generated,
      generatedBody: '早上好',
      usageState: ProactiveUsageState.settled,
    );
    // A separate connection (another process) sees the active claim and does
    // not take the slot over before the lease expires.
    final dbB = await open();
    final b2 = engine(dbB, executor: 'host-c');
    expect(await b2.claimDueSlots(clock.now().toUtc(), 10), isEmpty);

    final receipt = await w.commitDelivery(winner.lease, '早上好');
    expect(receipt.messageId, isNotNull);
    // A stale generation never appends or overwrites; it just learns the
    // already committed receipt.
    final stale = await l.commitDelivery(
      Lease(winner.lease.taskId, winner.lease.generation - 1),
      'x',
    );
    expect(stale.messageId, receipt.messageId);
    final slot = await a.slot(p.slotId);
    expect(slot!.state, ProactiveSlotState.committed);
    expect((await a.receiptsFor('owner-a', 'ai-1')).length, 1);
    expect(modelA.appended.length + modelB.appended.length, 1);
    // A second claim never returns a committed slot.
    expect(await a.claimDueSlots(clock.now().toUtc(), 10), isEmpty);
    expect(await b.claimDueSlots(clock.now().toUtc(), 10), isEmpty);
    expect(await b2.claimDueSlots(clock.now().toUtc(), 10), isEmpty);
  });

  test('account, AI and channel quota limits are intersected atomically', () async {
    final db = opened.single;
    final model = _FakeAdapter(ProactiveChannel.modelProactive, model: true)
      ..gate = (slot, calls, commit) => const ProactiveGateAllow(
        quotas: [
          ProactiveQuotaRule(scope: ProactiveQuotaScope.account, limit: 1),
          ProactiveQuotaRule(scope: ProactiveQuotaScope.ai, scopeKey: 'ai-1', limit: 2),
          ProactiveQuotaRule(
            scope: ProactiveQuotaScope.channel,
            scopeKey: ProactiveChannel.modelProactive,
            limit: 2,
          ),
        ],
      );
    final e = engine(db, model: model);
    final first = point(ai: 'ai-1', slot: 540);
    await e.register([first]);
    final claimed = await e.claimDueSlots(clock.now().toUtc(), 10);
    expect(claimed.length, 1);
    final lease = claimed.single.lease;
    await e.commitDelivery(lease, 'hello');
    final quota = await e.quotaRow('owner-a', '2026-12-17', 'account', '');
    expect(quota['sent_count'], 1);
    expect(quota['reserved_count'], 0);

    // A second AI from the same owner wants the last account slot: denied.
    final second = point(ai: 'ai-2', slot: 600);
    await e.register([second]);
    clock.set(utc(17, 2, 5));
    final denied = await e.claimDueSlots(clock.now().toUtc(), 10);
    expect(denied, isEmpty);
    final receipt = await e.receipt(second.slotId);
    expect(receipt!.state, ProactiveReceiptState.quota);
    expect(receipt.reason, 'quota_account_daily_cap');
    expect(model.appended.length, 1);
  });

  test('two AIs racing for the last quota: one wins, one gets quota terminal', () async {
    final db = opened.single;
    final model = _FakeAdapter(ProactiveChannel.modelProactive, model: true)
      ..gate = (slot, calls, commit) => const ProactiveGateAllow(
        quotas: [
          ProactiveQuotaRule(scope: ProactiveQuotaScope.account, limit: 1),
        ],
      );
    final e = engine(db, model: model);
    final a1 = point(ai: 'ai-1', slot: 540, planId: 'c1');
    final a2 = point(ai: 'ai-2', slot: 540, planId: 'c2');
    await e.register([a1, a2]);
    final claims = await Future.wait([
      e.claimDueSlots(clock.now().toUtc(), 10),
      e.claimDueSlots(clock.now().toUtc(), 10),
    ]);
    final claimed = claims.expand((x) => x).toList();
    expect(claimed.length, 1);
    final winnerSlot = claimed.single.slot;
    final loserSlotId = winnerSlot.slotId == a1.slotId ? a2.slotId : a1.slotId;
    expect((await e.receipt(loserSlotId))!.state, ProactiveReceiptState.quota);
    await e.commitDelivery(claimed.single.lease, 'hi');
    final quota = await e.quotaRow('owner-a', '2026-12-17', 'account', '');
    expect(quota['sent_count'], 1);
    expect(quota['reserved_count'], 0);
  });

  test('cooldown defers within validity and expires beyond it', () async {
    final db = opened.single;
    final model = _FakeAdapter(ProactiveChannel.modelProactive, model: true)
      ..gate = (slot, calls, commit) => const ProactiveGateAllow(
        quotas: [
          ProactiveQuotaRule(
            scope: ProactiveQuotaScope.ai,
            scopeKey: 'ai-1',
            cooldown: Duration(hours: 2),
          ),
        ],
      );
    final e = engine(db, model: model);
    final first = point(slot: 540, nominalAt: utc(17, 1), dueAt: utc(17, 1), validUntil: utc(17, 6));
    await e.register([first]);
    final claim = (await e.claimDueSlots(clock.now().toUtc(), 10)).single;
    await e.commitDelivery(claim.lease, 'one');

    // Second plan point at 10:00 local (02:00 UTC), only one hour after the
    // first send: deferred to 03:05 UTC inside its validity window.
    final second = point(
      slot: 600,
      nominalAt: utc(17, 2),
      dueAt: utc(17, 2),
      validUntil: utc(17, 6),
    );
    await e.register([second]);
    clock.set(utc(17, 2, 5));
    expect(await e.claimDueSlots(clock.now().toUtc(), 10), isEmpty);
    var slot = await e.slot(second.slotId);
    expect(slot!.state, ProactiveSlotState.scheduled);
    expect(slot.dueAt, utc(17, 3, 5));
    expect(await e.receipt(second.slotId), isNull);
    final quota = await e.quotaRow('owner-a', '2026-12-17', 'ai', 'ai-1');
    expect(quota['reserved_count'], 0);
    expect(quota['sent_count'], 1);

    // Before the deferred instant nothing is claimable; after it the same
    // slot sends.
    expect(await e.claimDueSlots(utc(17, 3, 4), 10), isEmpty);
    clock.set(utc(17, 3, 5));
    final retry = await e.claimDueSlots(clock.now().toUtc(), 10);
    expect(retry.single.slot.slotId, second.slotId);
    await e.commitDelivery(retry.single.lease, 'two');

    // A third point whose cooldown end lies beyond valid_until becomes expired.
    final third = point(
      slot: 660,
      nominalAt: utc(17, 3),
      dueAt: utc(17, 3),
      validUntil: utc(17, 4),
    );
    await e.register([third]);
    clock.set(utc(17, 3, 5));
    expect(await e.claimDueSlots(clock.now().toUtc(), 10), isEmpty);
    expect((await e.receipt(third.slotId))!.state, ProactiveReceiptState.expired);
    expect((await e.slot(third.slotId))!.state, ProactiveSlotState.terminal);
  });

  test('lease expiry: new generation wins; old executor only writes usage receipt', () async {
    final dbA = opened.single;
    final dbB = await open();
    final modelA = _FakeAdapter(ProactiveChannel.modelProactive, model: true);
    final modelB = _FakeAdapter(ProactiveChannel.modelProactive, model: true);
    final a = engine(dbA, executor: 'host-a', model: modelA);
    final b = engine(dbB, executor: 'host-b', model: modelB);
    final p = point();
    await a.register([p]);

    final claimA = (await a.claimDueSlots(clock.now().toUtc(), 10)).single;
    final attemptA = await a.beginAttempt(claimA.lease);
    await a.markCallIssued(claimA.lease, attemptA.attemptNo);

    // The lease expires while the slow model is still running.
    clock.advance(const Duration(seconds: 61));
    final claimB = (await b.claimDueSlots(clock.now().toUtc(), 10)).single;
    expect(claimB.lease.generation, claimA.lease.generation + 1);

    // While the new executor holds the slot and has not committed yet, the
    // stale lease can neither send nor overwrite.
    await expectLater(
      a.commitDelivery(claimA.lease, 'late-from-a'),
      throwsA(isA<R3Error>()),
    );
    final attemptB = await b.beginAttempt(claimB.lease);
    await b.markCallIssued(claimB.lease, attemptB.attemptNo);
    await b.finishAttempt(claimB.lease, attemptB.attemptNo, ProactiveAttemptOutcome.generated, generatedBody: 'from-b', usageState: ProactiveUsageState.settled);
    final sent = await b.commitDelivery(claimB.lease, 'from-b');
    expect(sent.messageId, isNotNull);

    // After the commit a retried stale commit only learns the existing receipt.
    final replay = await a.commitDelivery(claimA.lease, 'late-from-a');
    expect(replay.messageId, sent.messageId);
    // The stale executor may still report real usage for its own attempt.
    await a.recordUsage(claimA.lease, attemptA.attemptNo, ProactiveUsageState.unknown);
    final attempts = await a.attemptsOf(p.slotId);
    expect(attempts.length, 2);
    expect(attempts[0].callIssued, isTrue);
    expect(attempts[0].usageState, ProactiveUsageState.unknown);
    expect(attempts[1].outcome, ProactiveAttemptOutcome.committed);
    expect(attempts[1].usageState, ProactiveUsageState.settled);
    expect(modelA.appended, isEmpty);
    expect(modelB.appended.length, 1);
  });

  test('slow model across quiet window defers, reuses sealed body, sends once', () async {
    final db = opened.single;
    final model = _FakeAdapter(ProactiveChannel.modelProactive, model: true);
    var quiet = false;
    model.gate = (slot, calls, commit) => quiet
        ? ProactiveGateDefer(utc(17, 1, 30), 'quiet')
        : const ProactiveGateAllow();
    final e = engine(db, model: model, lease: const Duration(minutes: 5));
    // Due 08:58 local (00:58 UTC), quiet window starts 09:00 local (01:00 UTC).
    final p = point(
      slot: 538,
      nominalAt: utc(17, 0, 58),
      dueAt: utc(17, 0, 58),
      validUntil: utc(17, 12),
    );
    await e.register([p]);
    clock.set(utc(17, 0, 59));
    final claim = (await e.claimDueSlots(clock.now().toUtc(), 10)).single;
    final attempt = await e.beginAttempt(claim.lease);
    await e.markCallIssued(claim.lease, attempt.attemptNo);
    await e.finishAttempt(
      claim.lease,
      attempt.attemptNo,
      ProactiveAttemptOutcome.generated,
      generatedBody: '晚安，早点休息',
      usageState: ProactiveUsageState.settled,
    );

    // Model finished after the quiet window started: the slow request renewed
    // its lease, then the commit is deferred instead of sending into quiet.
    quiet = true;
    clock.set(utc(17, 1, 2));
    expect(await e.renewLease(claim.lease), isTrue);
    final deferred = await e.commitDelivery(claim.lease, '晚安，早点休息');
    expect(deferred.terminal, 'deferred:quiet');
    expect(deferred.messageId, isNull);
    expect(model.appended, isEmpty);
    final slot = await e.slot(p.slotId);
    expect(slot!.state, ProactiveSlotState.scheduled);
    expect(slot.dueAt, utc(17, 1, 30));
    expect(slot.leaseGeneration, claim.lease.generation);
    expect(await e.receipt(p.slotId), isNull);
    final attemptRows = await e.attemptsOf(p.slotId);
    expect(attemptRows.single.outcome, ProactiveAttemptOutcome.deferred);

    // Quiet ends: the slot is claimable again and reuses the sealed body.
    quiet = false;
    clock.set(utc(17, 1, 31));
    final again = (await e.claimDueSlots(clock.now().toUtc(), 10)).single;
    expect(again.lease.generation, claim.lease.generation + 1);
    final reused = await e.reusableBody(again.lease);
    expect(reused, '晚安，早点休息');
    // Raw stored body is sealed, never plaintext.
    final raw = await db.query(
      'SELECT sealed_body FROM proactive_attempts WHERE slot_id=?',
      [p.slotId],
    );
    expect(raw.single['sealed_body'] as String, isNot(contains('晚安')));
    expect(raw.single['sealed_body'] as String, startsWith('v1:'));
    final sent = await e.commitDelivery(again.lease, reused!);
    expect(sent.messageId, isNotNull);
    expect(model.appended.length, 1);
    // beginAttempt after commit must be rejected.
    await expectLater(e.beginAttempt(again.lease), throwsA(isA<R3Error>()));
    final rows = await e.attemptsOf(p.slotId);
    expect(rows.length, 1, reason: 'reused body issues no second generation attempt');
    expect((await e.receiptsFor('owner-a', 'ai-1')).length, 1);
  });

  test('level revoked before the model returns: no message, quota released', () async {
    final db = opened.single;
    var allow = true;
    final model = _FakeAdapter(ProactiveChannel.modelProactive, model: true)
      ..gate = (slot, calls, commit) {
        if (allow) {
          return const ProactiveGateAllow(
            quotas: [
              ProactiveQuotaRule(scope: ProactiveQuotaScope.account, limit: 1),
            ],
          );
        }
        return const ProactiveGateTerminal('revoked');
      };
    final e = engine(db, model: model);
    final p = point();
    await e.register([p]);
    final claim = (await e.claimDueSlots(clock.now().toUtc(), 10)).single;
    final attempt = await e.beginAttempt(claim.lease);
    await e.markCallIssued(claim.lease, attempt.attemptNo);
    await e.finishAttempt(claim.lease, attempt.attemptNo, ProactiveAttemptOutcome.generated, generatedBody: 'hello', usageState: ProactiveUsageState.settled);
    allow = false;
    final receipt = await e.commitDelivery(claim.lease, 'hello');
    expect(receipt.terminal, 'revoked');
    expect(receipt.messageId, isNull);
    expect(model.appended, isEmpty);
    final slot = await e.slot(p.slotId);
    expect(slot!.state, ProactiveSlotState.terminal);
    final stored = await e.receipt(p.slotId);
    expect(stored!.state, ProactiveReceiptState.revoked);
    final quota = await e.quotaRow('owner-a', '2026-12-17', 'account', '');
    expect(quota['reserved_count'], 0);
    expect(quota['sent_count'], 0);
    final rows = await e.attemptsOf(p.slotId);
    expect(rows.single.outcome, ProactiveAttemptOutcome.revoked);
    expect(rows.single.callIssued, isTrue);
    expect(rows.single.usageState, ProactiveUsageState.settled);
  });

  test('append failure before writing rolls back; same lease retry sends once', () async {
    final db = opened.single;
    var fail = true;
    final model = _FakeAdapter(ProactiveChannel.modelProactive, model: true);
    model.gate = (slot, calls, commit) => const ProactiveGateAllow(
      quotas: [
        ProactiveQuotaRule(scope: ProactiveQuotaScope.account, limit: 2),
      ],
    );
    final e = ProactiveSlotEngine(
      database: db,
      clock: clock,
      executor: 'host-a',
      adapters: {
        ProactiveChannel.modelProactive: _ThrowingAdapter(model, () => fail),
        ProactiveChannel.ruleGreeting: _FakeAdapter(ProactiveChannel.ruleGreeting),
      },
      cipher: AesGcmColumnCipher(List<int>.generate(32, (i) => i)),
    );
    final p = point();
    await e.register([p]);
    final claim = (await e.claimDueSlots(clock.now().toUtc(), 10)).single;
    await expectLater(e.commitDelivery(claim.lease, 'hello'), throwsA(isA<StateError>()));
    // Nothing was committed: no receipt, slot still claimed, quota reserved.
    expect(await e.receipt(p.slotId), isNull);
    expect((await e.slot(p.slotId))!.state, ProactiveSlotState.claimed);
    expect((await e.quotaRow('owner-a', '2026-12-17', 'account', ''))['reserved_count'], 1);
    expect(model.appended, isEmpty);

    fail = false;
    final sent = await e.commitDelivery(claim.lease, 'hello');
    expect(sent.messageId, isNotNull);
    expect(model.appended.length, 1);
    final quota = await e.quotaRow('owner-a', '2026-12-17', 'account', '');
    expect(quota['reserved_count'], 0);
    expect(quota['sent_count'], 1);
    // Duplicate commit returns the same receipt and never appends twice.
    final again = await e.commitDelivery(claim.lease, 'hello');
    expect(again.messageId, sent.messageId);
    expect(model.appended.length, 1);
  });

  test('commit before process exit: restart only replays committed receipts', () async {
    final db = opened.single;
    final model = _FakeAdapter(ProactiveChannel.modelProactive, model: true);
    final e = engine(db, model: model);
    final p = point();
    await e.register([p]);
    final claim = (await e.claimDueSlots(clock.now().toUtc(), 10)).single;
    final attempt = await e.beginAttempt(claim.lease);
    await e.markCallIssued(claim.lease, attempt.attemptNo);
    await e.finishAttempt(claim.lease, attempt.attemptNo, ProactiveAttemptOutcome.generated, generatedBody: 'body', usageState: ProactiveUsageState.settled);
    final sent = await e.commitDelivery(claim.lease, 'body');
    expect(sent.messageId, isNotNull);

    // Simulate the process dying right after the transaction committed.
    await opened.removeLast().close();
    final restarted = await open();
    final e2 = engine(restarted, model: model);
    await e2.recover();
    expect((await e2.slot(p.slotId))!.state, ProactiveSlotState.committed);
    expect((await e2.receipt(p.slotId))!.messageId, sent.messageId);
    expect(await e2.claimDueSlots(clock.now().toUtc(), 10), isEmpty);
    // Re-registering the same plan point never reopens the committed slot.
    await e2.register([point(revision: 2)]);
    expect((await e2.slot(p.slotId))!.state, ProactiveSlotState.committed);
    // Replaying the business commit returns the original message id.
    final replay = await e2.commitDelivery(claim.lease, 'body');
    expect(replay.messageId, sent.messageId);
    expect(model.appended.length, 1);
  });

  test('only one channel may produce a visible message for a logical plan slot', () async {
    final db = opened.single;
    final model = _FakeAdapter(ProactiveChannel.modelProactive, model: true);
    final rule = _FakeAdapter(ProactiveChannel.ruleGreeting);
    final e = engine(db, model: model, rule: rule);
    final m = point(channel: ProactiveChannel.modelProactive, slot: 540);
    final r = point(channel: ProactiveChannel.ruleGreeting, slot: 540);
    await e.register([m, r]);
    final claims = await e.claimDueSlots(clock.now().toUtc(), 10);
    expect(claims.length, 2);
    final modelClaim = claims.singleWhere((c) => c.slot.channel == ProactiveChannel.modelProactive);
    final ruleClaim = claims.singleWhere((c) => c.slot.channel == ProactiveChannel.ruleGreeting);
    final first = await e.commitDelivery(modelClaim.lease, 'model wins');
    expect(first.messageId, isNotNull);
    final second = await e.commitDelivery(ruleClaim.lease, '');
    expect(second.messageId, isNull);
    expect(second.terminal, 'superseded_by_channel');
    expect(rule.appended, isEmpty);
    expect(model.appended.length, 1);
    final sent = (await e.receiptsFor('owner-a', 'ai-1'))
        .where((r) => r.state == ProactiveReceiptState.sent)
        .toList();
    expect(sent.length, 1);
  });

  test('a plan revision voids the previous lease', () async {
    final db = opened.single;
    final model = _FakeAdapter(ProactiveChannel.modelProactive, model: true);
    final e = engine(db, model: model);
    final p = point(revision: 3);
    await e.register([p]);
    final claim = (await e.claimDueSlots(clock.now().toUtc(), 10)).single;
    await e.beginAttempt(claim.lease);
    // Settings changed: revision 4 reschedules the same logical slot.
    await e.register([
      point(revision: 4, nominalAt: utc(17, 1, 0), dueAt: utc(17, 1, 0)),
    ]);
    var slot = await e.slot(p.slotId);
    expect(slot!.planRevision, 4);
    expect(slot.state, ProactiveSlotState.scheduled);
    await expectLater(e.commitDelivery(claim.lease, 'stale'), throwsA(isA<R3Error>()));
    final again = (await e.claimDueSlots(clock.now().toUtc(), 10)).single;
    expect(again.lease.generation, claim.lease.generation + 1);
    final sent = await e.commitDelivery(again.lease, 'fresh');
    expect(sent.messageId, isNotNull);
    expect(model.appended.single, endsWith('|fresh'));
  });

  test('recover releases expired claims and reservations without touching committed slots', () async {
    final db = opened.single;
    final model = _FakeAdapter(ProactiveChannel.modelProactive, model: true)
      ..gate = (slot, calls, commit) => const ProactiveGateAllow(
        quotas: [
          ProactiveQuotaRule(scope: ProactiveQuotaScope.account, limit: 2),
        ],
      );
    final e = engine(db, model: model);
    final claimedPoint = point(slot: 540);
    final committedPoint = point(
      slot: 545,
      nominalAt: utc(17, 1),
      dueAt: utc(17, 1),
    );
    await e.register([claimedPoint, committedPoint]);
    // Commit the first slot, then claim the second.
    final first = (await e.claimDueSlots(clock.now().toUtc(), 10));
    final toCommit = first.singleWhere((c) => c.slot.slotId == committedPoint.slotId);
    await e.commitDelivery(toCommit.lease, 'done');
    clock.set(utc(17, 1, 50));
    final second = (await e.claimDueSlots(clock.now().toUtc(), 10)).single;
    expect(second.slot.slotId, claimedPoint.slotId);
    await e.beginAttempt(second.lease);
    expect((await e.quotaRow('owner-a', '2026-12-17', 'account', ''))['reserved_count'], 1);

    // Crash: lease expires, host restarts and recovers.
    clock.advance(const Duration(minutes: 2));
    await e.recover();
    final recovered = await e.slot(claimedPoint.slotId);
    expect(recovered!.state, ProactiveSlotState.scheduled);
    expect(recovered.quotaReserved, isFalse);
    final rows = await e.attemptsOf(claimedPoint.slotId);
    expect(rows.single.outcome, ProactiveAttemptOutcome.expired);
    final quota = await e.quotaRow('owner-a', '2026-12-17', 'account', '');
    expect(quota['reserved_count'], 0);
    expect(quota['sent_count'], 1);
    // The second slot can be claimed again after recovery; the committed one
    // stays committed and is not re-sent.
    final again = (await e.claimDueSlots(clock.now().toUtc(), 10)).single;
    expect(again.slot.slotId, claimedPoint.slotId);
    expect((await e.slot(committedPoint.slotId))!.state, ProactiveSlotState.committed);
  });

  test('attempts and success are separate: failed call stays billed, retry settles', () async {
    final db = opened.single;
    final model = _FakeAdapter(ProactiveChannel.modelProactive, model: true);
    final e = engine(db, model: model);
    final p = point();
    await e.register([p]);
    final claim = (await e.claimDueSlots(clock.now().toUtc(), 10)).single;

    // Attempt 1: model call issued, provider returned unusable output.
    final a1 = await e.beginAttempt(claim.lease);
    await e.markCallIssued(claim.lease, a1.attemptNo);
    await e.finishAttempt(
      claim.lease,
      a1.attemptNo,
      ProactiveAttemptOutcome.invalid,
      failureCode: 'empty_output',
      usageState: ProactiveUsageState.unknown,
    );
    // Still the same lease: a second attempt uses a new request id.
    final a2 = await e.beginAttempt(claim.lease);
    expect(a2.attemptNo, 2);
    expect(a2.requestId, isNot(a1.requestId));
    await e.markCallIssued(claim.lease, a2.attemptNo);
    await e.finishAttempt(
      claim.lease,
      a2.attemptNo,
      ProactiveAttemptOutcome.generated,
      generatedBody: 'ok',
      usageState: ProactiveUsageState.settled,
    );
    final sent = await e.commitDelivery(claim.lease, 'ok');
    expect(sent.messageId, isNotNull);
    final attempts = await e.attemptsOf(p.slotId);
    expect(attempts.length, 2);
    expect(attempts[0].callIssued, isTrue);
    expect(attempts[0].usageState, ProactiveUsageState.unknown);
    expect(attempts[0].outcome, ProactiveAttemptOutcome.invalid);
    expect(attempts[1].callIssued, isTrue);
    expect(attempts[1].usageState, ProactiveUsageState.settled);
    expect(attempts[1].outcome, ProactiveAttemptOutcome.committed);
    // Exactly one success counted, both attempts kept for billing.
    final receipts = await e.receiptsFor('owner-a', 'ai-1');
    expect(receipts.where((r) => r.state == ProactiveReceiptState.sent).length, 1);
    expect(model.appended.length, 1);
  });

  test('ScheduledDelivery contract: claimDue leases, snapshot and terminal commit', () async {
    final db = opened.single;
    final model = _FakeAdapter(ProactiveChannel.modelProactive, model: true);
    final clockForRequests = RequestTimeClock(clock: clock);
    final e = engine(db, model: model, requestClock: clockForRequests);
    final p = point();
    await e.register([p]);

    final snap = await e.snapshotForRequest('scope', 'request-1');
    expect(snap.fixedAtMs, clock.now().toUtc().millisecondsSinceEpoch);
    expect((await e.snapshotForRequest('scope', 'request-1')).snapshotId, snap.snapshotId);

    final leases = await e.claimDue(clock.now().toUtc().millisecondsSinceEpoch, 5);
    expect(leases, hasLength(1));
    expect(leases.single.taskId, p.slotId);
    expect(leases.single.generation, 1);

    final terminal = await e.commitDelivery(leases.single, 'terminal:cancelled');
    expect(terminal.messageId, isNull);
    expect(terminal.terminal, 'cancelled');
    final receipt = await e.receipt(p.slotId);
    expect(receipt!.state, ProactiveReceiptState.cancelled);
    expect(model.appended, isEmpty);
  });

  test('transient failure retries within validity with a new attempt, then fails closed', () async {
    final db = opened.single;
    final model = _FakeAdapter(ProactiveChannel.modelProactive, model: true);
    final e = engine(db, model: model);
    final p = point(validUntil: utc(17, 6));
    await e.register([p]);
    final claim = (await e.claimDueSlots(clock.now().toUtc(), 10)).single;
    final a1 = await e.beginAttempt(claim.lease);
    await e.markCallIssued(claim.lease, a1.attemptNo);
    await e.finishAttempt(
      claim.lease,
      a1.attemptNo,
      ProactiveAttemptOutcome.modelUnavailable,
      failureCode: 'provider_timeout',
      usageState: ProactiveUsageState.unknown,
    );
    // Transient failure: bounded retry at +5 minutes inside the validity.
    expect(await e.retryLater(claim.lease, utc(17, 1, 10), 'model_unavailable'), isTrue);
    var slot = await e.slot(p.slotId);
    expect(slot!.state, ProactiveSlotState.scheduled);
    expect(slot.dueAt, utc(17, 1, 10));
    expect(slot.leaseGeneration, claim.lease.generation);
    expect(await e.receipt(p.slotId), isNull);

    clock.set(utc(17, 1, 11));
    final retry = (await e.claimDueSlots(clock.now().toUtc(), 10)).single;
    expect(retry.lease.generation, claim.lease.generation + 1);
    final a2 = await e.beginAttempt(retry.lease);
    expect(a2.attemptNo, 2);
    expect(a2.requestId, isNot(a1.requestId));
    await e.markCallIssued(retry.lease, a2.attemptNo);
    await e.finishAttempt(
      retry.lease,
      a2.attemptNo,
      ProactiveAttemptOutcome.generated,
      generatedBody: 'recovered',
      usageState: ProactiveUsageState.settled,
    );
    final sent = await e.commitDelivery(retry.lease, 'recovered');
    expect(sent.messageId, isNotNull);

    // A retry beyond validity fails closed into a terminal receipt.
    final late = point(slot: 600, nominalAt: utc(17, 2), dueAt: utc(17, 2), validUntil: utc(17, 2, 30));
    await e.register([late]);
    clock.set(utc(17, 2, 5));
    final c3 = (await e.claimDueSlots(clock.now().toUtc(), 10)).single;
    await e.beginAttempt(c3.lease);
    expect(await e.retryLater(c3.lease, utc(17, 3), 'model_unavailable'), isFalse);
    final receipt = await e.receipt(late.slotId);
    expect(receipt!.state, ProactiveReceiptState.modelUnavailable);
    expect((await e.slot(late.slotId))!.state, ProactiveSlotState.terminal);
    expect(model.appended.length, 1);
  });

  test('cooldown spans billing days for the same scope', () async {
    final db = opened.single;
    final model = _FakeAdapter(ProactiveChannel.modelProactive, model: true)
      ..gate = (slot, calls, commit) => const ProactiveGateAllow(
        quotas: [
          ProactiveQuotaRule(
            scope: ProactiveQuotaScope.channel,
            scopeKey: ProactiveChannel.modelProactive,
            cooldown: Duration(hours: 25),
          ),
        ],
      );
    final e = engine(db, model: model);
    final day1 = point(
      day: '2026-12-17',
      slot: 540,
      nominalAt: utc(17, 1),
      dueAt: utc(17, 1),
      validUntil: utc(18, 1),
    );
    await e.register([day1]);
    final c1 = (await e.claimDueSlots(clock.now().toUtc(), 10)).single;
    await e.commitDelivery(c1.lease, 'day1');
    // Day 2's 09:00 point is only 24h after day 1: defer 1h to 10:00 UTC.
    final day2 = point(
      day: '2026-12-18',
      slot: 540,
      nominalAt: DateTime.utc(2026, 12, 18, 1),
      dueAt: DateTime.utc(2026, 12, 18, 1),
      validUntil: DateTime.utc(2026, 12, 19, 1),
    );
    clock.set(DateTime.utc(2026, 12, 18, 1, 5));
    await e.register([day2]);
    expect(await e.claimDueSlots(clock.now().toUtc(), 10), isEmpty);
    final deferred = await e.slot(day2.slotId);
    expect(deferred!.state, ProactiveSlotState.scheduled);
    expect(deferred.dueAt, DateTime.utc(2026, 12, 18, 2, 5));
    clock.set(DateTime.utc(2026, 12, 18, 2, 5));
    final c2 = (await e.claimDueSlots(clock.now().toUtc(), 10)).single;
    final sent = await e.commitDelivery(c2.lease, 'day2');
    expect(sent.messageId, isNotNull);
    expect(model.appended.length, 2);
  });

  test('claimChannels scopes an executor while receipts and quotas stay shared', () async {
    final db = opened.single;
    final model = _FakeAdapter(ProactiveChannel.modelProactive, model: true);
    final rule = _FakeAdapter(ProactiveChannel.ruleGreeting);
    final shared = engine(db, model: model, rule: rule);
    final m = point(channel: ProactiveChannel.modelProactive, slot: 540);
    final r = point(channel: ProactiveChannel.ruleGreeting, slot: 545);
    await shared.register([m, r]);

    final ruleOnly = ProactiveSlotEngine(
      database: db,
      clock: clock,
      executor: 'rule-worker',
      adapters: {
        ProactiveChannel.ruleGreeting: rule,
        ProactiveChannel.modelProactive: model,
      },
      claimChannels: const {ProactiveChannel.ruleGreeting},
    );
    final ruleClaims = await ruleOnly.claimDueSlots(clock.now().toUtc(), 10);
    expect(ruleClaims.map((c) => c.slot.channel), [ProactiveChannel.ruleGreeting]);
    final modelOnly = ProactiveSlotEngine(
      database: db,
      clock: clock,
      executor: 'model-worker',
      adapters: {
        ProactiveChannel.ruleGreeting: rule,
        ProactiveChannel.modelProactive: model,
      },
      claimChannels: const {ProactiveChannel.modelProactive},
    );
    final modelClaims = await modelOnly.claimDueSlots(clock.now().toUtc(), 10);
    expect(modelClaims.map((c) => c.slot.channel), [ProactiveChannel.modelProactive]);
    expect(await ruleOnly.commitDelivery(ruleClaims.single.lease, ''), isA<DeliveryReceipt>());
    expect(await modelOnly.commitDelivery(modelClaims.single.lease, 'm'), isA<DeliveryReceipt>());
  });

  test('register runs the coverage watermark in the same transaction', () async {
    final db = opened.single;
    final e = engine(db);
    final p = point();
    var marked = false;
    await e.register([p], inSameTx: (tx) async {
      // The callback sees the slot rows written by this transaction.
      final rows = await tx.query('SELECT slot_id FROM proactive_slots');
      expect(rows.single['slot_id'], p.slotId);
      await tx.execute(
        "UPDATE proactive_slots SET plan_id='watermarked' WHERE slot_id=?",
        [p.slotId],
      );
      marked = true;
    });
    expect(marked, isTrue);
    expect((await e.slot(p.slotId))!.planId, 'watermarked');

    // A throwing callback rolls the registration back together.
    final q = point(slot: 600, planId: 'other');
    await expectLater(
      e.register([q], inSameTx: (tx) async => throw StateError('watermark failed')),
      throwsA(isA<StateError>()),
    );
    expect(await e.slot(q.slotId), isNull);
  });

  test('revokePlanInTx terminalizes a plan and voids active leases inside the caller tx', () async {
    final db = opened.single;
    final model = _FakeAdapter(ProactiveChannel.modelProactive, model: true);
    final e = engine(db, model: model);
    final p = point();
    await e.register([p]);
    final claim = (await e.claimDueSlots(clock.now().toUtc(), 10)).single;
    await e.beginAttempt(claim.lease);
    // Settings change transaction: revoke the plan in the same tx.
    final revoked = await db.transaction(
      (tx) => e.revokePlanInTx(
        tx,
        ownerId: 'owner-a',
        aiProfileId: 'ai-1',
        channel: ProactiveChannel.modelProactive,
        reason: 'plan_changed',
      ),
    );
    expect(revoked, 1);
    final slot = await e.slot(p.slotId);
    expect(slot!.state, ProactiveSlotState.terminal);
    expect((await e.receipt(p.slotId))!.state, ProactiveReceiptState.revoked);
    expect((await e.attemptsOf(p.slotId)).single.outcome, ProactiveAttemptOutcome.revoked);
    // The revoked lease only learns the terminal receipt; it cannot append.
    final late = await e.commitDelivery(claim.lease, 'late');
    expect(late.messageId, isNull);
    expect(late.terminal, 'plan_changed');
    expect(model.appended, isEmpty);
  });

  test('a quiet deferral keeps the follow-up reference with the sealed body', () async {
    final db = opened.single;
    final model = _FakeAdapter(ProactiveChannel.modelProactive, model: true);
    var quiet = false;
    model.gate = (slot, calls, commit) => quiet
        ? ProactiveGateDefer(utc(17, 1, 30), 'quiet')
        : const ProactiveGateAllow();
    final e = engine(db, model: model, lease: const Duration(minutes: 5));
    final p = point(
      slot: 538,
      nominalAt: utc(17, 0, 58),
      dueAt: utc(17, 0, 58),
      validUntil: utc(17, 12),
    );
    await e.register([p]);
    clock.set(utc(17, 0, 59));
    final claim = (await e.claimDueSlots(clock.now().toUtc(), 10)).single;
    final a = await e.beginAttempt(claim.lease);
    await e.markCallIssued(claim.lease, a.attemptNo);
    await e.finishAttempt(
      claim.lease,
      a.attemptNo,
      ProactiveAttemptOutcome.generated,
      generatedBody: 'body',
      followupRef: 'fu-1',
      usageState: ProactiveUsageState.settled,
    );
    quiet = true;
    clock.set(utc(17, 1, 2));
    await e.renewLease(claim.lease);
    final deferred = await e.commitDelivery(claim.lease, 'body');
    expect(deferred.terminal, 'deferred:quiet');
    quiet = false;
    clock.set(utc(17, 1, 31));
    final again = (await e.claimDueSlots(clock.now().toUtc(), 10)).single;
    expect(await e.reusableBody(again.lease), 'body');
    expect((await e.reusableAttempt(again.lease))!.followupRef, 'fu-1');
    await e.commitDelivery(again.lease, 'body');
    expect((await e.receipt(p.slotId))!.state, ProactiveReceiptState.sent);
  });

  test('slot and client message ids fit protocol limits and are stable', () async {
    final p = point();
    final id = p.slotId;
    expect(id.length, lessThanOrEqualTo(64));
    expect(id, p.slotId);
    final clientId = proactiveClientMsgId(p.channel, id);
    expect(clientId.length, lessThanOrEqualTo(64));
    expect(clientId, startsWith('mp_'));
    expect(
      proactiveClientMsgId(ProactiveChannel.ruleGreeting, id),
      startsWith('rg_'),
    );
    // A repeated civil hour maps onto the same logical slot.
    expect(
      proactiveSlotId(
        ownerId: p.ownerId,
        aiProfileId: p.aiProfileId,
        channel: p.channel,
        planId: p.planId,
        localDay: p.localDay,
        planSlot: p.planSlot,
      ),
      id,
    );
  });
}

class _ThrowingAdapter implements ProactiveChannelAdapter {
  _ThrowingAdapter(this.inner, this.shouldThrow);
  final _FakeAdapter inner;
  final bool Function() shouldThrow;

  @override
  Future<ProactiveGateDecision> gateInTx(
    Tx tx,
    ProactiveSlot slot, {
    required bool commit,
  }) => inner.gateInTx(tx, slot, commit: commit);

  @override
  Future<ProactiveAppendResult> appendInTx(
    Tx tx,
    ProactiveSlot slot, {
    required String? body,
    required int attemptNo,
  }) async {
    if (shouldThrow()) throw StateError('disk full');
    return inner.appendInTx(tx, slot, body: body, attemptNo: attemptNo);
  }

  @override
  String? requestIdFor(ProactiveSlot slot, int attemptNo) =>
      inner.requestIdFor(slot, attemptNo);
}
