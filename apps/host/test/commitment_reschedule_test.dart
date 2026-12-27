/// PR-1 约定改期（`reschedule`）与提醒代次回执测试（task-5）。
///
/// 固定时钟（FakeClock）、真实 SQLite（`defaultMigrationPlan()`，含迁移 1330）与
/// 真实 AES 列加密，直接驱动 `CommitmentService`，覆盖方案 §11 裁决 1 的必测项：
/// * A→B→A 改期：稳定根 id、排期代次链、starts_at/ends_at/utc_offset 同步、
///   提醒按代次重建、改期不计为取消或失约；
/// * 旧提醒迟到回执：按代次拒绝且不报错，新提醒仍正常待展示；旧到期不再展示；
/// * 改期与取消并发：后到者按 CAS 冲突或明确终态，不出现两个有效排期；
/// * 相同命令 ID 重试幂等：返回首次结果，不产生第二条排期；
/// * 改期后旧排期/旧提醒只作历史，当前视图与到期列表只暴露有效代次；
/// * 迁移 1330：旧库升级回填为代次 1，重复启动不重跑，回填数据可继续改期。
library;

import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/ai/companion/commitments.dart';
import 'package:jingyu_host/src/ai/companion/companion_support.dart';
import 'package:jingyu_host/src/composition/migration_plan.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/sqlite_audit_log.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:test/test.dart';

const _owner = 'owner-1';
const _aiAccount = 'ai-account-1';

/// A：2026-12-05 10:00–12:00（+08:00）。
const _aStart = '2026-12-05T02:00:00.000Z';
const _aEnd = '2026-12-05T04:00:00.000Z';

/// B：2026-12-08 10:00–12:00（+08:00）。
const _bStart = '2026-12-08T02:00:00.000Z';
const _bEnd = '2026-12-08T04:00:00.000Z';

/// C：2026-12-12 19:00–21:00（+08:00）。
const _cStart = '2026-12-12T11:00:00.000Z';
const _cEnd = '2026-12-12T13:00:00.000Z';

/// 本地 09:00（+08:00）提醒时刻。
const _aThreeDays = '2026-12-02T01:00:00.000Z';
const _aSameDay = '2026-12-05T01:00:00.000Z';
const _bThreeDays = '2026-12-05T01:00:00.000Z';
const _bSameDay = '2026-12-08T01:00:00.000Z';

void main() {
  late Directory directory;
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late FakeClock clock;
  late CommitmentService service;

  /// 创建一条已确认约定并返回其根 id。
  Future<String> createConfirmed({
    String title = '一起看晚场电影',
    String startsAt = _aStart,
    String? endsAt = _aEnd,
  }) async {
    final created = await service.createConfirmed(
      ownerAccountId: _owner,
      aiAccountId: _aiAccount,
      title: title,
      startsAt: startsAt,
      utcOffsetMinutes: 480,
      endsAt: endsAt,
    );
    expect(created.isOk, isTrue, reason: '${created.failureOrNull}');
    final view = created.value['commitment']! as Map<String, Object?>;
    expect(view['status'], 'confirmed');
    return view['id']! as String;
  }

  Future<Result<Map<String, Object?>>> reschedule(
    String commitmentId, {
    required String startsAt,
    String? endsAt,
    required int expectedRevision,
    required String commandId,
    int utcOffsetMinutes = 480,
  }) => service.reschedule(
    ownerAccountId: _owner,
    aiAccountId: _aiAccount,
    commitmentId: commitmentId,
    startsAt: startsAt,
    endsAt: endsAt,
    utcOffsetMinutes: utcOffsetMinutes,
    expectedRevision: expectedRevision,
    commandId: commandId,
  );

  Future<Map<String, Object?>> view(String commitmentId) async {
    final row = (await db.query(
      'SELECT id, status, starts_at, ends_at, utc_offset_minutes, revision, '
      'schedule_generation FROM companion_commitments WHERE id = ?',
      [commitmentId],
    )).single;
    return row;
  }

  Future<List<Map<String, Object?>>> schedules(String commitmentId) => db.query(
    'SELECT id, generation, starts_at, ends_at, utc_offset_minutes, '
    'status, superseded_at FROM companion_commitment_schedules '
    'WHERE commitment_id = ? ORDER BY generation',
    [commitmentId],
  );

  Future<List<Map<String, Object?>>> reminders(String commitmentId) => db.query(
    'SELECT schedule_generation, reminder_kind, due_at, delivered_at '
    'FROM companion_commitment_reminders WHERE commitment_id = ? '
    'ORDER BY schedule_generation, reminder_kind',
    [commitmentId],
  );

  Future<int> count(String table, String commitmentId) async =>
      (await db.query(
            'SELECT COUNT(*) AS c FROM $table WHERE commitment_id = ?',
            [commitmentId],
          )).single['c']
          as int;

  Future<int> auditCount(String commitmentId, String action) async =>
      (await db.query(
            'SELECT COUNT(*) AS c FROM audit_log WHERE target_id = ? '
            'AND action = ?',
            [commitmentId, action],
          )).single['c']
          as int;

  Future<List<Map<String, Object?>>> dueItems() async {
    final due = await service.dueReminders(
      ownerAccountId: _owner,
      aiAccountId: _aiAccount,
    );
    expect(due.isOk, isTrue, reason: '${due.failureOrNull}');
    return (due.value['items']! as List).cast<Map<String, Object?>>();
  }

  Future<Map<String, Object?>> ack(
    String commitmentId,
    String kind, {
    int? scheduleGeneration,
  }) async {
    final result = await service.acknowledgeReminder(
      ownerAccountId: _owner,
      aiAccountId: _aiAccount,
      commitmentId: commitmentId,
      kind: kind,
      scheduleGeneration: scheduleGeneration,
    );
    expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
    return result.value;
  }

  Future<int> activeSchedules(String commitmentId) async =>
      (await db.query(
            "SELECT COUNT(*) AS c FROM companion_commitment_schedules "
            "WHERE commitment_id = ? AND status = 'active'",
            [commitmentId],
          )).single['c']
          as int;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('commitment-reschedule-');
    db = await SqliteDatabase.open(
      '${directory.path}/host.sqlite',
      migrations: defaultMigrationPlan(),
    );
    cipher = AesGcmColumnCipher(List<int>.generate(32, (i) => i));
    // 2026-11-29 10:00（+08:00）：A、B、C 都在未来，提醒尚未到点。
    clock = FakeClock(DateTime.utc(2026, 11, 29, 2));
    await db.execute(
      "INSERT INTO account VALUES ('$_owner', 'Owner', 'human', 0, 0, 'hash', 0, 0)",
    );
    await db.execute(
      "INSERT INTO account VALUES "
      "('$_aiAccount', '小鲸', 'ai', 0, 0, NULL, 0, 0)",
    );
    await db.execute(
      "INSERT INTO ai_operator VALUES ('$_aiAccount', '$_owner')",
    );
    var ids = 0;
    service = CommitmentService(
      database: db,
      cipher: cipher,
      clock: clock,
      writeAudit: SqliteAuditLog.recordInTransaction,
      newId: () => 'commitment-${++ids}',
    );
  });

  tearDown(() async {
    await db.close();
    await directory.delete(recursive: true);
  });

  test('A→B→A 改期：根 id 稳定、代次递增、时间字段同步、提醒按代次重建，'
      '且不计为取消或失约', () async {
    final id = await createConfirmed();
    expect((await view(id)), containsPair('revision', 1));
    expect((await view(id))['schedule_generation'], 1);

    // A → B
    final toB = await reschedule(
      id,
      startsAt: _bStart,
      endsAt: _bEnd,
      expectedRevision: 1,
      commandId: 'cmd-a-to-b',
    );
    expect(toB.isOk, isTrue, reason: '${toB.failureOrNull}');
    expect(toB.value['applied'], isTrue);
    expect(toB.value['replayed'], isFalse);
    expect(toB.value['commandKind'], 'reschedule');
    expect(toB.value['rootCommitmentId'], id);
    expect(toB.value['previousScheduleId'], '$id-g1');
    expect(toB.value['previousScheduleGeneration'], 1);
    expect(toB.value['scheduleId'], '$id-g2');
    expect(toB.value['scheduleGeneration'], 2);
    expect(toB.value['revision'], 2);
    expect(toB.value['confirmedAt'], isNotNull);
    final afterB = toB.value['commitment']! as Map<String, Object?>;
    expect(afterB['id'], id, reason: '改期保留稳定的约定根 id');
    expect(afterB['status'], 'confirmed', reason: '改期不改 status');
    expect(afterB['startsAt'], _bStart);
    expect(afterB['endsAt'], _bEnd);
    expect(afterB['utcOffsetMinutes'], 480);
    expect(afterB['revision'], 2);
    expect(afterB['scheduleGeneration'], 2);
    expect(afterB['scheduleId'], '$id-g2');

    // B → A（改回原时间；改期次数不重新发放任何"已追问"配额，见下方断言）
    final backToA = await reschedule(
      id,
      startsAt: _aStart,
      endsAt: _aEnd,
      expectedRevision: 2,
      commandId: 'cmd-b-to-a',
    );
    expect(backToA.isOk, isTrue, reason: '${backToA.failureOrNull}');
    expect(backToA.value['scheduleGeneration'], 3);
    expect(backToA.value['previousScheduleId'], '$id-g2');
    expect(backToA.value['previousScheduleGeneration'], 2);
    expect(backToA.value['scheduleId'], '$id-g3');
    final afterA = backToA.value['commitment']! as Map<String, Object?>;
    expect(afterA['startsAt'], _aStart);
    expect(afterA['endsAt'], _aEnd);
    expect(afterA['status'], 'confirmed');

    // 排期代次链：1、2 代 superseded，第 3 代 active；每代的三个时间字段各自独立。
    final rows = await schedules(id);
    expect(rows.map((r) => r['id']), ['$id-g1', '$id-g2', '$id-g3']);
    expect(rows.map((r) => r['generation']), [1, 2, 3]);
    expect(rows.map((r) => r['status']), [
      'superseded',
      'superseded',
      'active',
    ]);
    expect(rows[0]['starts_at'], _aStart);
    expect(rows[1]['starts_at'], _bStart);
    expect(rows[2]['starts_at'], _aStart);
    expect(rows[0]['ends_at'], _aEnd);
    expect(rows[1]['ends_at'], _bEnd);
    expect(rows[2]['ends_at'], _aEnd);
    expect(rows[0]['superseded_at'], isNotNull);
    expect(rows[2]['superseded_at'], isNull);
    // 约定行只保留当前有效代次的三个时间字段：旧 ends_at 不残留在有效代次上。
    final current = await view(id);
    expect(current['starts_at'], _aStart);
    expect(current['ends_at'], _aEnd);
    expect(current['utc_offset_minutes'], 480);
    expect(current['schedule_generation'], 3);
    expect(current['revision'], 3);
    expect(current['status'], 'confirmed');

    // 提醒：3 代 × 2 条 = 6 行；每代 due 按该代时间重算。
    final all = await reminders(id);
    expect(all.length, 6);
    String? dueOf(int generation, String kind) {
      for (final row in all) {
        if (row['schedule_generation'] == generation &&
            row['reminder_kind'] == kind) {
          return row['due_at'] as String;
        }
      }
      return null;
    }

    expect(dueOf(1, 'three_days_before'), _aThreeDays);
    expect(dueOf(1, 'same_day'), _aSameDay);
    expect(dueOf(2, 'three_days_before'), _bThreeDays);
    expect(dueOf(2, 'same_day'), _bSameDay);
    expect(dueOf(3, 'three_days_before'), _aThreeDays);
    expect(dueOf(3, 'same_day'), _aSameDay);
    // 旧代次提醒原样保留为历史，但都没有被回执。
    expect(all.every((r) => r['delivered_at'] == null), isTrue);

    // 对外视图只暴露当前有效代次的提醒。
    final listed = await service.list(
      ownerAccountId: _owner,
      aiAccountId: _aiAccount,
    );
    final item =
        (listed.value['items']! as List).single as Map<String, Object?>;
    expect(item['id'], id);
    expect(item['scheduleGeneration'], 3);
    expect(item['revision'], 3);
    final viewReminders = (item['reminders']! as List)
        .cast<Map<String, Object?>>();
    expect(viewReminders.length, 2);
    expect(viewReminders.every((r) => r['scheduleGeneration'] == 3), isTrue);

    // 审计：只有 create + 两次 reschedule；没有任何 cancelled/completed 记录。
    final audit = await db.query(
      'SELECT action, meta FROM audit_log WHERE target_id = ? ORDER BY id',
      [id],
    );
    expect(audit.map((r) => r['action']), [
      'commitment.create',
      'commitment.reschedule',
      'commitment.reschedule',
    ]);
    final firstMeta = (jsonDecode(audit[1]['meta'] as String) as Map)
        .cast<String, Object?>();
    expect(firstMeta['rootCommitmentId'], id);
    expect(firstMeta['commandId'], 'cmd-a-to-b');
    expect(firstMeta['previousScheduleId'], '$id-g1');
    expect(firstMeta['scheduleId'], '$id-g2');
    expect(firstMeta['scheduleGeneration'], 2);
    expect(firstMeta['revision'], 2);
    expect(firstMeta['confirmedAt'], isNotNull);
    expect(firstMeta.containsKey('title'), isFalse, reason: '审计不含正文');
    // 幂等账本：两条命令。
    expect(await count('companion_commitment_commands', id), 2);
  });

  test('旧提醒迟到回执：按代次拒绝且不报错，新提醒仍待展示；旧到期不再展示', () async {
    final id = await createConfirmed();
    // 旧代次（第 1 代）的提前 3 天提醒到点并展示给客户端。
    clock.set(DateTime.utc(2026, 12, 2, 1));
    final shown = await dueItems();
    expect(shown.length, 1);
    expect(shown.single['kind'], 'three_days_before');
    expect(shown.single['scheduleGeneration'], 1);

    // 客户端看到旧提醒之后、回执到达之前，主人把约定改到 B。
    final toB = await reschedule(
      id,
      startsAt: _bStart,
      endsAt: _bEnd,
      expectedRevision: 1,
      commandId: 'cmd-late-ack',
    );
    expect(toB.isOk, isTrue, reason: '${toB.failureOrNull}');

    // 1) 新客户端带回旧代次的迟到回执：无效，不确认新代次提醒，也不报错。
    final stale = await ack(id, 'three_days_before', scheduleGeneration: 1);
    expect(stale['acknowledged'], isFalse);
    expect(stale['staleSchedule'], isTrue);
    expect(stale['scheduleGeneration'], 1);
    expect(stale['currentScheduleGeneration'], 2);
    // 2) 旧客户端不带代次的迟到回执：约定已经改期 → scheduleGenerationRequired，
    //    零写入；新代次的提醒不能被提前确认，也不会被误确认。
    final legacyLate = await ack(id, 'three_days_before');
    expect(legacyLate['acknowledged'], isFalse);
    expect(legacyLate['staleSchedule'], isFalse);
    expect(legacyLate['scheduleGenerationRequired'], isTrue);
    final newReminder = (await reminders(id)).singleWhere(
      (r) =>
          r['schedule_generation'] == 2 &&
          r['reminder_kind'] == 'three_days_before',
    );
    expect(newReminder['delivered_at'], isNull, reason: '新提醒仍待展示');

    // 3) 旧代次提醒即使到期也不再展示（旧到期失效）。
    expect(await dueItems(), isEmpty);

    // 4) 新代次提醒到点后正常展示，带回执代次即可确认。
    clock.set(DateTime.utc(2026, 12, 5, 1));
    final dueNow = await dueItems();
    expect(dueNow.length, 1);
    expect(dueNow.single['kind'], 'three_days_before');
    expect(dueNow.single['scheduleGeneration'], 2);
    expect(dueNow.single['dueAt'], _bThreeDays);
    final acked = await ack(id, 'three_days_before', scheduleGeneration: 2);
    expect(acked['acknowledged'], isTrue);
    expect(acked['staleSchedule'], isFalse);
    expect(await dueItems(), isEmpty);
    // 重复回执与旧代次回执都保持"不确认、不报错"。
    expect(
      (await ack(
        id,
        'three_days_before',
        scheduleGeneration: 2,
      ))['acknowledged'],
      isFalse,
    );
    expect(
      (await ack(
        id,
        'three_days_before',
        scheduleGeneration: 1,
      ))['acknowledged'],
      isFalse,
    );

    // 5) 旧客户端（不带代次）在改期之后即使提醒已到期也不能确认：
    //    scheduleGenerationRequired=true，零写入；带回当前代次才可确认。
    clock.set(DateTime.utc(2026, 12, 8, 1));
    final sameDay = await dueItems();
    expect(sameDay.single['kind'], 'same_day');
    final legacyAck = await ack(id, 'same_day');
    expect(legacyAck['acknowledged'], isFalse);
    expect(legacyAck['scheduleGenerationRequired'], isTrue);
    expect((await dueItems()).single['kind'], 'same_day', reason: '旧回执零写入');
    final genAck = await ack(id, 'same_day', scheduleGeneration: 2);
    expect(genAck['acknowledged'], isTrue);
    expect(genAck['scheduleGeneration'], 2);
    expect(await dueItems(), isEmpty);
  });

  // GPT 2026-12-24 收口点 2 的关键回归：A→B→A 连续改期，第三代提醒已到期时
  // 第一代 ACK 与无代次 ACK 都必须影响 0 行；第三代提醒仍可见；只有携带第三代
  // 的 ACK 才能成功确认。
  test('A→B→A 改期后旧代次与无代次 ACK 均零写入，第三代 ACK 才可确认', () async {
    final id = await createConfirmed();
    final toB = await reschedule(
      id,
      startsAt: _bStart,
      endsAt: _bEnd,
      expectedRevision: 1,
      commandId: 'cmd-aba-1',
    );
    expect(toB.isOk, isTrue, reason: '${toB.failureOrNull}');
    final backToA = await reschedule(
      id,
      startsAt: _aStart,
      endsAt: _aEnd,
      expectedRevision: 2,
      commandId: 'cmd-aba-2',
    );
    expect(backToA.isOk, isTrue, reason: '${backToA.failureOrNull}');
    expect((await view(id))['schedule_generation'], 3);
    expect((await view(id))['starts_at'], _aStart);

    // 第三代的三天前提醒（12-02 01:00Z）到点可展示。
    clock.set(DateTime.utc(2026, 12, 2, 1));
    final shown = await dueItems();
    expect(shown.length, 1);
    expect(shown.single['scheduleGeneration'], 3);
    expect(shown.single['dueAt'], _aThreeDays);

    Future<void> expectZeroRows() async {
      final row = (await reminders(id)).singleWhere(
        (r) =>
            r['schedule_generation'] == 3 &&
            r['reminder_kind'] == 'three_days_before',
      );
      expect(row['delivered_at'], isNull, reason: '第三代提醒仍可见');
      expect((await dueItems()).length, 1, reason: '第三代提醒仍待展示');
    }

    // 第一代 ACK：staleSchedule=true，0 行受影响。
    final firstGen = await ack(id, 'three_days_before', scheduleGeneration: 1);
    expect(firstGen['acknowledged'], isFalse);
    expect(firstGen['staleSchedule'], isTrue);
    expect(firstGen['currentScheduleGeneration'], 3);
    await expectZeroRows();

    // 无代次 ACK：约定已改期 → scheduleGenerationRequired=true，0 行受影响。
    final legacy = await ack(id, 'three_days_before');
    expect(legacy['acknowledged'], isFalse);
    expect(legacy['scheduleGenerationRequired'], isTrue);
    expect(legacy['scheduleGeneration'], isNull);
    expect(legacy['currentScheduleGeneration'], 3);
    await expectZeroRows();

    // 只有携带第三代代次的 ACK 才能确认。
    final thirdGen = await ack(
      id,
      'three_days_before',
      scheduleGeneration: 3,
    );
    expect(thirdGen['acknowledged'], isTrue);
    expect(thirdGen['scheduleGeneration'], 3);
    expect(await dueItems(), isEmpty);
    // 幂等重放：再次确认返回 acknowledged=false，不影响其他代次。
    expect(
      (await ack(
        id,
        'three_days_before',
        scheduleGeneration: 3,
      ))['acknowledged'],
      isFalse,
    );
  });

  test('改期与取消并发：后到者按 CAS 冲突或明确终态，不出现两个有效排期', () async {
    // 场景一：改期先提交。
    final id = await createConfirmed();
    final toB = await reschedule(
      id,
      startsAt: _bStart,
      expectedRevision: 1,
      commandId: 'cmd-race-1',
    );
    expect(toB.isOk, isTrue, reason: '${toB.failureOrNull}');
    // 带旧修订号的取消被 CAS 拒绝。
    final staleCancel = await service.transition(
      ownerAccountId: _owner,
      aiAccountId: _aiAccount,
      commitmentId: id,
      status: 'cancelled',
      expectedRevision: 1,
    );
    expect(staleCancel.isErr, isTrue);
    expect(staleCancel.failureOrNull!.code, FailureCode.conflict);
    expect((await view(id))['status'], 'confirmed');
    // 旧客户端不带修订号的取消照常生效（最新意图优先），并关闭约定。
    final cancel = await service.transition(
      ownerAccountId: _owner,
      aiAccountId: _aiAccount,
      commitmentId: id,
      status: 'cancelled',
    );
    expect(cancel.isOk, isTrue, reason: '${cancel.failureOrNull}');
    final cancelled = cancel.value['commitment']! as Map<String, Object?>;
    expect(cancelled['status'], 'cancelled');
    expect(cancelled['revision'], 3);
    // 关闭后的改期即使带最新修订号也被明确终态拒绝。
    final afterClose = await reschedule(
      id,
      startsAt: _cStart,
      expectedRevision: 3,
      commandId: 'cmd-after-close',
    );
    expect(afterClose.isErr, isTrue);
    expect(afterClose.failureOrNull!.code, FailureCode.conflict);
    expect(await activeSchedules(id), 1);
    expect(await count('companion_commitment_schedules', id), 2);
    expect(await count('companion_commitment_commands', id), 1);
    expect(await auditCount(id, 'commitment.cancelled'), 1);
    expect(await auditCount(id, 'commitment.reschedule'), 1);

    // 场景二：取消先提交，后到的改期按 CAS 冲突（旧修订号）被拒。
    final second = await createConfirmed(title: '周六下午整理房间');
    final cancelledFirst = await service.transition(
      ownerAccountId: _owner,
      aiAccountId: _aiAccount,
      commitmentId: second,
      status: 'cancelled',
      expectedRevision: 1,
    );
    expect(cancelledFirst.isOk, isTrue);
    final staleReschedule = await reschedule(
      second,
      startsAt: _bStart,
      expectedRevision: 1,
      commandId: 'cmd-stale-after-cancel',
    );
    expect(staleReschedule.failureOrNull!.code, FailureCode.conflict);
    // 带最新修订号也被"已关闭"终态拒绝。
    final freshReschedule = await reschedule(
      second,
      startsAt: _bStart,
      expectedRevision: 2,
      commandId: 'cmd-fresh-after-cancel',
    );
    expect(freshReschedule.failureOrNull!.code, FailureCode.conflict);
    expect(await activeSchedules(second), 1);
    expect(await count('companion_commitment_schedules', second), 1);
    expect(await count('companion_commitment_commands', second), 0);

    // 场景三：两个改期用同一修订号竞争，只有先提交者生效。
    final third = await createConfirmed(title: '一起去吃火锅');
    final winner = await reschedule(
      third,
      startsAt: _bStart,
      expectedRevision: 1,
      commandId: 'cmd-race-winner',
    );
    expect(winner.isOk, isTrue);
    final loser = await reschedule(
      third,
      startsAt: _cStart,
      expectedRevision: 1,
      commandId: 'cmd-race-loser',
    );
    expect(loser.isErr, isTrue);
    expect(loser.failureOrNull!.code, FailureCode.conflict);
    expect((await view(third))['schedule_generation'], 2);
    expect(await activeSchedules(third), 1);
    expect(await count('companion_commitment_schedules', third), 2);

    // 完成同样与改期互斥：完成后不可改期。
    final fourth = await createConfirmed(title: '一起散步');
    final completed = await service.transition(
      ownerAccountId: _owner,
      aiAccountId: _aiAccount,
      commitmentId: fourth,
      status: 'completed',
      expectedRevision: 1,
    );
    expect(completed.isOk, isTrue);
    final afterComplete = await reschedule(
      fourth,
      startsAt: _bStart,
      expectedRevision: 2,
      commandId: 'cmd-after-complete',
    );
    expect(afterComplete.failureOrNull!.code, FailureCode.conflict);
    expect(await activeSchedules(fourth), 1);
  });

  test('相同命令 ID 重试幂等：返回首次结果，不产生第二条排期；失败命令不落账', () async {
    final id = await createConfirmed();
    final first = await reschedule(
      id,
      startsAt: _bStart,
      endsAt: _bEnd,
      expectedRevision: 1,
      commandId: 'cmd-retry',
    );
    expect(first.isOk, isTrue, reason: '${first.failureOrNull}');
    final snapshot = Map<String, Object?>.from(first.value);
    expect(snapshot['applied'], isTrue);

    // 同一命令重放：返回首次结果，applied=false。
    final replay = await reschedule(
      id,
      startsAt: _bStart,
      endsAt: _bEnd,
      expectedRevision: 1,
      commandId: 'cmd-retry',
    );
    expect(replay.isOk, isTrue, reason: '${replay.failureOrNull}');
    expect(replay.value['applied'], isFalse);
    expect(replay.value['replayed'], isTrue);
    for (final key in const [
      'commandId',
      'commandKind',
      'rootCommitmentId',
      'previousScheduleId',
      'previousScheduleGeneration',
      'scheduleId',
      'scheduleGeneration',
      'revision',
      'confirmedAt',
      'startsAt',
      'endsAt',
      'utcOffsetMinutes',
      'appliedAt',
    ]) {
      expect(replay.value[key], snapshot[key], reason: '$key 应与首次结果一致');
    }
    // 幂等优先于 CAS：修订号已过时也不影响重放返回首次结果。
    final replayStale = await reschedule(
      id,
      startsAt: _bStart,
      expectedRevision: 99,
      commandId: 'cmd-retry',
    );
    expect(replayStale.value['applied'], isFalse);
    expect(replayStale.value['scheduleGeneration'], 2);

    // 排期、提醒、账本、审计都没有新增。
    expect(await count('companion_commitment_schedules', id), 2);
    expect(await count('companion_commitment_reminders', id), 4);
    expect(await count('companion_commitment_commands', id), 1);
    expect(await auditCount(id, 'commitment.reschedule'), 1);
    expect(await activeSchedules(id), 1);

    // 同一命令 ID 指向别的约定 → 冲突，不改动任何一方。
    final other = await createConfirmed(title: '另一条约定');
    final reused = await reschedule(
      other,
      startsAt: _cStart,
      expectedRevision: 1,
      commandId: 'cmd-retry',
    );
    expect(reused.isErr, isTrue);
    expect(reused.failureOrNull!.code, FailureCode.conflict);
    expect(await count('companion_commitment_schedules', other), 1);

    // 新命令但修订号过时 → CAS 冲突，且不落账（可修正修订号后复用该命令 ID）。
    final stale = await reschedule(
      id,
      startsAt: _cStart,
      expectedRevision: 1,
      commandId: 'cmd-stale',
    );
    expect(stale.failureOrNull!.code, FailureCode.conflict);
    expect(await count('companion_commitment_schedules', id), 2);
    expect(await count('companion_commitment_commands', id), 1);
    final retry = await reschedule(
      id,
      startsAt: _cStart,
      expectedRevision: 2,
      commandId: 'cmd-stale',
    );
    expect(retry.isOk, isTrue, reason: '${retry.failureOrNull}');
    expect(retry.value['applied'], isTrue);
    expect(retry.value['scheduleGeneration'], 3);
    expect(await count('companion_commitment_schedules', id), 3);
    expect(await count('companion_commitment_commands', id), 2);
  });

  test('改期校验：候选不可直接改期；非法参数与越界时间被拒且不产生排期', () async {
    final candidate = await service.createCandidate(
      ownerAccountId: _owner,
      aiAccountId: _aiAccount,
      title: '周六下午整理房间',
      startsAt: _aStart,
      utcOffsetMinutes: 480,
      evidenceLevel: 'user_stated',
    );
    final candidateId =
        (candidate.value['commitment']! as Map<String, Object?>)['id']!
            as String;
    final rejected = await reschedule(
      candidateId,
      startsAt: _bStart,
      expectedRevision: 1,
      commandId: 'cmd-candidate',
    );
    expect(rejected.isErr, isTrue);
    expect(rejected.failureOrNull!.code, FailureCode.conflict);
    expect(await count('companion_commitment_schedules', candidateId), 1);

    // 确认候选后（收件箱事务内入口）修订号 +1，提醒落在第 1 代。
    await db.transaction(
      (tx) => service.confirmCandidateInTransaction(
        tx,
        ownerAccountId: _owner,
        aiAccountId: _aiAccount,
        commitmentId: candidateId,
        now: clock.now().toUtc(),
      ),
    );
    expect((await view(candidateId))['revision'], 2);
    expect(
      (await reminders(candidateId)).map((r) => r['schedule_generation']),
      [1, 1],
    );
    final confirmed = await reschedule(
      candidateId,
      startsAt: _bStart,
      expectedRevision: 2,
      commandId: 'cmd-candidate-reschedule',
    );
    expect(confirmed.isOk, isTrue, reason: '${confirmed.failureOrNull}');
    expect(confirmed.value['scheduleGeneration'], 2);

    final id = await createConfirmed();
    Future<FailureCode?> fail({
      required String startsAt,
      String? endsAt,
      required int expectedRevision,
      required String commandId,
      int utcOffsetMinutes = 480,
    }) async {
      final result = await reschedule(
        id,
        startsAt: startsAt,
        endsAt: endsAt,
        expectedRevision: expectedRevision,
        commandId: commandId,
        utcOffsetMinutes: utcOffsetMinutes,
      );
      return result.isErr ? result.failureOrNull!.code : null;
    }

    expect(
      await fail(startsAt: _bStart, expectedRevision: 0, commandId: 'cmd-x'),
      FailureCode.invalidArgument,
    );
    expect(
      await fail(startsAt: _bStart, expectedRevision: 1, commandId: '   '),
      FailureCode.invalidArgument,
    );
    expect(
      await fail(
        startsAt: 'not-a-time',
        expectedRevision: 1,
        commandId: 'cmd-x',
      ),
      FailureCode.invalidArgument,
    );
    expect(
      await fail(
        startsAt: _bStart,
        endsAt: _bStart,
        expectedRevision: 1,
        commandId: 'cmd-x',
      ),
      FailureCode.invalidArgument,
      reason: 'ends_at 必须晚于 starts_at',
    );
    expect(
      await fail(
        startsAt: _bStart,
        expectedRevision: 1,
        commandId: 'cmd-x',
        utcOffsetMinutes: 900,
      ),
      FailureCode.invalidArgument,
    );
    expect(
      await fail(
        startsAt: '2020-01-01T00:00:00.000Z',
        expectedRevision: 1,
        commandId: 'cmd-x',
      ),
      FailureCode.invalidArgument,
      reason: '过早的 startsAt 越界',
    );
    // 失败不落账、不产生排期，修订号不变。
    expect(await count('companion_commitment_schedules', id), 1);
    expect(await count('companion_commitment_commands', id), 0);
    expect((await view(id))['revision'], 1);
    // 不存在的约定与越权 owner 都是 notFound。
    final missing = await service.reschedule(
      ownerAccountId: _owner,
      aiAccountId: _aiAccount,
      commitmentId: 'missing-commitment',
      startsAt: _bStart,
      utcOffsetMinutes: 480,
      expectedRevision: 1,
      commandId: 'cmd-missing',
    );
    expect(missing.failureOrNull!.code, FailureCode.notFound);
  });

  test('改期后旧排期与旧提醒只作历史：当前视图/到期列表只暴露有效代次，'
      '不带 endsAt 的改期会清空结束时间', () async {
    final id = await createConfirmed();
    // 改到 B 且不提供 endsAt：新排期没有结束时间，旧 ends_at 不残留。
    final toB = await reschedule(
      id,
      startsAt: _bStart,
      expectedRevision: 1,
      commandId: 'cmd-no-end',
    );
    expect(toB.isOk, isTrue, reason: '${toB.failureOrNull}');
    final current = toB.value['commitment']! as Map<String, Object?>;
    expect(current['endsAt'], isNull);
    expect((await view(id))['ends_at'], isNull);
    final rows = await schedules(id);
    expect(rows[1]['ends_at'], isNull);
    expect(rows[0]['ends_at'], _aEnd, reason: '旧排期的历史时间字段保留');

    // 时区偏移随排期同步：改到 C 并切到 +09:00。
    clock.set(DateTime.utc(2026, 12, 6, 2));
    final toC = await reschedule(
      id,
      startsAt: _cStart,
      endsAt: _cEnd,
      utcOffsetMinutes: 540,
      expectedRevision: 2,
      commandId: 'cmd-tz',
    );
    expect(toC.isOk, isTrue, reason: '${toC.failureOrNull}');
    expect(toC.value['utcOffsetMinutes'], 540);
    expect((await view(id))['utc_offset_minutes'], 540);
    expect((await schedules(id))[2]['utc_offset_minutes'], 540);
    // 第 3 代提醒按 +09:00 的 09:00 计算：2026-12-12 00:00Z 与 12-09 00:00Z。
    final gen3 = (await reminders(
      id,
    )).where((r) => r['schedule_generation'] == 3);
    expect(gen3.map((r) => r['due_at']), [
      '2026-12-12T00:00:00.000Z',
      '2026-12-09T00:00:00.000Z',
    ]);

    // 旧代次（1、2）提醒即使到期也不展示；当前代次到期才展示。
    clock.set(DateTime.utc(2026, 12, 9, 0));
    final due = await dueItems();
    expect(due.length, 1);
    expect(due.single['scheduleGeneration'], 3);
    expect(due.single['kind'], 'three_days_before');
    // 旧代次回执无效，当前代次回执有效。
    expect(
      (await ack(
        id,
        'three_days_before',
        scheduleGeneration: 2,
      ))['acknowledged'],
      isFalse,
    );
    expect(
      (await ack(
        id,
        'three_days_before',
        scheduleGeneration: 3,
      ))['acknowledged'],
      isTrue,
    );
    // 历史里旧代次提醒仍是未回执状态，可供投影核对"旧提醒已失效"。
    final oldUndelivered = (await reminders(id)).where(
      (r) => (r['schedule_generation'] as int) < 3 && r['delivered_at'] == null,
    );
    expect(oldUndelivered.length, 4);
  });

  test('迁移 1330：旧库升级回填为代次 1，重复启动不重跑，回填数据可继续改期', () async {
    final path = '${directory.path}/legacy.sqlite';
    final legacyPlan = defaultMigrationPlan()
        .where((m) => m.version <= 1329)
        .toList();
    final legacy = await SqliteDatabase.open(path, migrations: legacyPlan);
    await legacy.execute(
      "INSERT INTO account VALUES ('$_owner', 'Owner', 'human', 0, 0, 'hash', 0, 0)",
    );
    await legacy.execute(
      "INSERT INTO account VALUES "
      "('$_aiAccount', '小鲸', 'ai', 0, 0, NULL, 0, 0)",
    );
    await legacy.execute(
      "INSERT INTO ai_operator VALUES ('$_aiAccount', '$_owner')",
    );
    const legacyId = 'legacy-commitment-1';
    final sealedTitle = cipher.encrypt(
      '旧库里的约定',
      aad: companionAad('companion_commitments', 'title', [
        _owner,
        _aiAccount,
        legacyId,
      ]),
    );
    // 1330 之前的列布局（无 revision / schedule_generation）。
    await legacy.execute(
      'INSERT INTO companion_commitments '
      '(id, ai_account_id, owner_account_id, title, detail, starts_at, '
      'ends_at, utc_offset_minutes, status, evidence_level, source, '
      'confidence, quote, source_message_ids, dedupe_key, '
      'reminder_offsets_minutes, created_at, updated_at, decided_at, '
      'completed_at, candidate_expires_at) '
      "VALUES (?, ?, ?, ?, NULL, ?, ?, 480, 'confirmed', 'user_stated', "
      "'owner_manual', 100, NULL, '[]', 'manual:legacy', '[4320,0]', ?, ?, ?, "
      'NULL, NULL)',
      [
        legacyId,
        _aiAccount,
        _owner,
        sealedTitle,
        _aStart,
        _aEnd,
        '2026-11-29T02:00:00.000Z',
        '2026-11-29T02:00:00.000Z',
        '2026-11-29T02:00:00.000Z',
      ],
    );
    // 旧主键 (commitment_id, reminder_kind)；其中一条已被回执。
    await legacy.execute(
      'INSERT INTO companion_commitment_reminders '
      '(commitment_id, reminder_kind, due_at, delivered_at) '
      'VALUES (?, ?, ?, ?)',
      [legacyId, 'three_days_before', _aThreeDays, '2026-12-02T01:00:05.000Z'],
    );
    await legacy.execute(
      'INSERT INTO companion_commitment_reminders '
      '(commitment_id, reminder_kind, due_at, delivered_at) '
      'VALUES (?, ?, ?, NULL)',
      [legacyId, 'same_day', _aSameDay],
    );
    expect(await legacy.schemaVersion(), 1329);
    await legacy.close();

    // 升级：首次打开即应用 1330/1331/1332/1333/1334/1337 及后续追加迁移并回填。
    var upgraded = await SqliteDatabase.open(
      path,
      migrations: defaultMigrationPlan(),
    );
    expect(await upgraded.schemaVersion(), 1338);
    final row = (await upgraded.query(
      'SELECT revision, schedule_generation, starts_at, ends_at '
      'FROM companion_commitments WHERE id = ?',
      [legacyId],
    )).single;
    expect(row['revision'], 1);
    expect(row['schedule_generation'], 1);
    expect(row['starts_at'], _aStart);
    expect(row['ends_at'], _aEnd);
    final backfilled = await upgraded.query(
      'SELECT id, generation, starts_at, ends_at, utc_offset_minutes, status, '
      'superseded_at FROM companion_commitment_schedules WHERE commitment_id = ?',
      [legacyId],
    );
    expect(backfilled.length, 1);
    expect(backfilled.single['id'], '$legacyId-g1');
    expect(backfilled.single['generation'], 1);
    expect(backfilled.single['starts_at'], _aStart);
    expect(backfilled.single['ends_at'], _aEnd);
    expect(backfilled.single['utc_offset_minutes'], 480);
    expect(backfilled.single['status'], 'active');
    expect(backfilled.single['superseded_at'], isNull);
    final migratedReminders = await upgraded.query(
      'SELECT schedule_generation, reminder_kind, due_at, delivered_at '
      'FROM companion_commitment_reminders WHERE commitment_id = ? '
      'ORDER BY reminder_kind',
      [legacyId],
    );
    expect(migratedReminders.length, 2);
    expect(
      migratedReminders.every((r) => r['schedule_generation'] == 1),
      isTrue,
    );
    final threeDays = migratedReminders.singleWhere(
      (r) => r['reminder_kind'] == 'three_days_before',
    );
    expect(threeDays['delivered_at'], '2026-12-02T01:00:05.000Z');
    // 旧表已删除，不留残余。
    final leftovers = await upgraded.query(
      "SELECT name FROM sqlite_master WHERE type = 'table' "
      "AND name LIKE 'companion_commitment_reminders_legacy%'",
    );
    expect(leftovers, isEmpty);
    // 回填数据可以继续改期：旧客户端回执路径仍可用。
    final migrated = CommitmentService(
      database: upgraded,
      cipher: cipher,
      clock: clock,
      writeAudit: SqliteAuditLog.recordInTransaction,
    );
    final rescheduled = await migrated.reschedule(
      ownerAccountId: _owner,
      aiAccountId: _aiAccount,
      commitmentId: legacyId,
      startsAt: _bStart,
      endsAt: _bEnd,
      utcOffsetMinutes: 480,
      expectedRevision: 1,
      commandId: 'cmd-after-upgrade',
    );
    expect(rescheduled.isOk, isTrue, reason: '${rescheduled.failureOrNull}');
    expect(rescheduled.value['scheduleGeneration'], 2);
    expect(rescheduled.value['previousScheduleId'], '$legacyId-g1');
    final migratedView =
        rescheduled.value['commitment']! as Map<String, Object?>;
    expect(migratedView['title'], '旧库里的约定');
    await upgraded.close();

    // 再次启动：1330/1331/1332/1333/1334/1337 及后续迁移已记录，不重跑；回填不会重复、代次链完好。
    final reopened = await SqliteDatabase.open(
      path,
      migrations: defaultMigrationPlan(),
    );
    addTearDown(reopened.close);
    expect(await reopened.schemaVersion(), 1338);
    expect(
      await reopened.query(
        'SELECT version FROM schema_migrations WHERE version = 1330',
      ),
      hasLength(1),
    );
    final chain = await reopened.query(
      'SELECT generation, status FROM companion_commitment_schedules '
      'WHERE commitment_id = ? ORDER BY generation',
      [legacyId],
    );
    expect(chain.map((r) => r['generation']), [1, 2]);
    expect(chain.map((r) => r['status']), ['superseded', 'active']);
  });
}
