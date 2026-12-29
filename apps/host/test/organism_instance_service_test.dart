/// 有机体 O6：实例身份解析、幂等初始化、persona_rev 与对账测试。
library;

import 'package:jingyu_host/src/ai/organism/organism_state_head_store.dart';
import 'package:test/test.dart';

import 'organism_o6_support.dart';

void main() {
  late O6Harness h;

  setUp(() async {
    h = await O6Harness.open();
    await h.seedDefaultInstance();
    await h.seedSecondInstance();
  });

  tearDown(() async {
    await h.dispose();
  });

  test('resolveInstance 只做 canonical 归属映射，拒绝非本人/歧义/停用', () async {
    final byProfile = await h.instances.resolveInstance(
      ownerId: o6Owner,
      aiProfileId: o6Profile,
    );
    expect(byProfile.isOk, isTrue, reason: '${byProfile.failureOrNull}');
    expect(byProfile.value.aiAccountId, o6Ai);

    final byAccount = await h.instances.resolveInstance(
      ownerId: o6Owner,
      aiAccountId: o6Ai,
    );
    expect(byAccount.isOk, isTrue);
    expect(byAccount.value.aiProfileId, o6Profile);

    final bothOk = await h.instances.resolveInstance(
      ownerId: o6Owner,
      aiProfileId: o6Profile,
      aiAccountId: o6Ai,
    );
    expect(bothOk.isOk, isTrue);

    final mismatchedBoth = await h.instances.resolveInstance(
      ownerId: o6Owner,
      aiProfileId: o6ProfileB,
      aiAccountId: o6Ai,
    );
    expect(mismatchedBoth.failureOrNull?.code.name, 'notFound');

    final wrongOwner = await h.instances.resolveInstance(
      ownerId: o6OwnerB,
      aiProfileId: o6Profile,
    );
    expect(wrongOwner.failureOrNull?.code.name, 'notFound');

    // 管理员/其他账号也不是本人 AI 的主人：principal 只能是所属人类账号。
    final adminPretend = await h.instances.resolveInstance(
      ownerId: o6OwnerB,
      aiAccountId: o6Ai,
    );
    expect(adminPretend.failureOrNull?.code.name, 'notFound');

    await h.db.execute('UPDATE account SET disabled = 1 WHERE id = ?', [o6Ai]);
    final disabledAi = await h.instances.resolveInstance(
      ownerId: o6Owner,
      aiProfileId: o6Profile,
    );
    expect(disabledAi.failureOrNull?.code.name, 'notFound');
    await h.db.execute('UPDATE account SET disabled = 0 WHERE id = ?', [o6Ai]);

    await h.db.execute('UPDATE account SET disabled = 1 WHERE id = ?', [
      o6Owner,
    ]);
    final disabledHuman = await h.instances.resolveInstance(
      ownerId: o6Owner,
      aiProfileId: o6Profile,
    );
    expect(disabledHuman.failureOrNull?.code.name, 'notFound');
  });

  test('初始化同事务写 head 与回执；同 requestId 幂等，不重复建状态', () async {
    await h.recordLedgerEvent(sourceId: 'm-1');
    await h.recordLedgerEvent(sourceId: 'm-2');

    final first = await h.instances.initializeInstance(
      ownerId: o6Owner,
      aiProfileId: o6Profile,
      requestId: 'req-1',
    );
    expect(first.isOk, isTrue, reason: '${first.failureOrNull}');
    expect(first.value.created, isTrue);
    expect(first.value.replayed, isFalse);
    expect(first.value.head.initReceiptId, first.value.receipt.receiptId);
    expect(first.value.head.sourceCursors['organism_events'], 2);
    expect(first.value.head.viewRev, 1);
    expect(first.value.head.revision, 1);

    // 表被写入：heads/receipts 各一行。
    expect(await h.tableCount('ai_state_heads'), 1);
    expect(await h.tableCount('ai_instance_init_receipts'), 1);

    final replay = await h.instances.initializeInstance(
      ownerId: o6Owner,
      aiProfileId: o6Profile,
      requestId: 'req-1',
    );
    expect(replay.isOk, isTrue);
    expect(replay.value.replayed, isTrue);
    expect(replay.value.created, isFalse);
    expect(replay.value.receipt.receiptId, first.value.receipt.receiptId);
    expect(replay.value.head.revision, 1);
    expect(await h.tableCount('ai_state_heads'), 1);
    expect(await h.tableCount('ai_instance_init_receipts'), 1);

    // 不同 requestId 对同一实例再次初始化：回执 created=false，head 不重置。
    final secondReq = await h.instances.initializeInstance(
      ownerId: o6Owner,
      aiProfileId: o6Profile,
      requestId: 'req-2',
    );
    expect(secondReq.isOk, isTrue);
    expect(secondReq.value.created, isFalse);
    expect(secondReq.value.receipt.requestId, 'req-2');
    expect(secondReq.value.head.initReceiptId, first.value.head.initReceiptId);
    expect(secondReq.value.head.revision, 1);
    expect(await h.tableCount('ai_state_heads'), 1);
    expect(await h.tableCount('ai_instance_init_receipts'), 2);

    // 失败路径：非本人 requestId 不留半截回执或 head。
    final bad = await h.instances.initializeInstance(
      ownerId: o6OwnerB,
      aiProfileId: o6Profile,
      requestId: 'req-bad',
    );
    expect(bad.failureOrNull?.code.name, 'notFound');
    expect(await h.tableCount('ai_state_heads'), 1);
  });

  test('并发初始化同一实例只产生一份状态（一份 head，至多一个 created=true）', () async {
    final results = await Future.wait([
      for (var i = 0; i < 16; i++)
        h.instances.initializeInstance(
          ownerId: o6Owner,
          aiProfileId: o6Profile,
          requestId: 'concurrent-$i',
        ),
    ]);
    for (final result in results) {
      expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
    }
    expect(await h.tableCount('ai_state_heads'), 1);
    expect(results.where((r) => r.value.created).length, 1);
    final headIds = results.map((r) => r.value.head.initReceiptId).toSet();
    expect(headIds, hasLength(1));
    // 每个 requestId 的回执存在且重放一致。
    for (var i = 0; i < results.length; i++) {
      final again = await h.instances.initializeInstance(
        ownerId: o6Owner,
        aiProfileId: o6Profile,
        requestId: 'concurrent-$i',
      );
      expect(again.value.receipt.receiptId, results[i].value.receipt.receiptId);
      expect(again.value.replayed, isTrue);
    }
  });

  test('persona_rev 只计 P0/P1 身份版本，P2 selfIterate 单独变化不推进', () async {
    await h.openGrant(expectedRevision: 0);
    await h.seedPersonaHistory(kind: 'initialize', version: 1);
    await h.instances.initializeInstance(
      ownerId: o6Owner,
      aiProfileId: o6Profile,
      requestId: 'p-1',
    );
    var head = (await h.heads.read(ownerId: o6Owner, aiProfileId: o6Profile))!;
    expect(head.personaRev, 1);

    // P2 心跳自迭代：persona_cards.version 与 persona_history 都变，但身份版本不变。
    await h.db.execute(
      'UPDATE persona_cards SET version = 2 WHERE ai_profile_id = ?',
      [o6Profile],
    );
    await h.seedPersonaHistory(
      kind: 'selfIterate',
      version: 2,
      lockedBefore: 0,
    );
    final afterP2 = await h.heads.reconcile(
      ownerId: o6Owner,
      aiProfileId: o6Profile,
    );
    expect(afterP2.reason, 'unchanged');
    expect(afterP2.changed, isFalse);
    expect(afterP2.head!.personaRev, 1);
    expect(afterP2.head!.viewRev, head.viewRev);

    // P0/P1 edit：身份版本推进，reconcile 提升 view_rev。
    await h.seedPersonaHistory(kind: 'edit', version: 3, lockedBefore: 0);
    final afterEdit = await h.heads.reconcile(
      ownerId: o6Owner,
      aiProfileId: o6Profile,
    );
    expect(afterEdit.reason, 'reconciled');
    expect(afterEdit.head!.personaRev, 3);
    expect(afterEdit.head!.viewRev, head.viewRev + 1);
  });

  test('updateHead 双版本 CAS：冲突返回最新值（有权限时），撤权后拒绝且不外泄', () async {
    final opened = await h.openGrant(expectedRevision: 0);
    expect(opened, greaterThan(0));
    await h.instances.initializeInstance(
      ownerId: o6Owner,
      aiProfileId: o6Profile,
      requestId: 'cas-1',
    );
    final head = (await h.heads.read(
      ownerId: o6Owner,
      aiProfileId: o6Profile,
    ))!;
    expect(head.authEpoch, opened);

    final updated = await h.heads.updateHead(
      ownerId: o6Owner,
      aiProfileId: o6Profile,
      expectedRevision: head.revision,
      expectedAuthEpoch: head.authEpoch,
      sourceCursors: const <String, Object?>{'organism_events': 9, 'world': 4},
      bumpViewRev: true,
    );
    expect(updated.isOk, isTrue, reason: '${updated.failureOrNull}');
    expect(updated.value.revision, head.revision + 1);
    expect(updated.value.viewRev, head.viewRev + 1);
    expect(updated.value.sourceCursors['world'], 4);

    // 旧 revision 冲突 → 返回最新值。
    final conflict = await h.heads.updateHead(
      ownerId: o6Owner,
      aiProfileId: o6Profile,
      expectedRevision: head.revision,
      expectedAuthEpoch: opened,
      sourceCursors: const <String, Object?>{'world': 99},
    );
    expect(conflict.failureOrNull?.code.name, 'conflict');
    expect(
      conflict.failureOrNull?.details['latestRevision'],
      updated.value.revision,
    );
    expect(
      (conflict.failureOrNull?.details['latestSourceCursors'] as Map)['world'],
      4,
    );

    // 撤权后：冲突路径不再外带最新值。
    await h.revokeGrant(expectedRevision: opened);
    final afterRevoke = await h.heads.updateHead(
      ownerId: o6Owner,
      aiProfileId: o6Profile,
      expectedRevision: head.revision,
      expectedAuthEpoch: opened,
      sourceCursors: const <String, Object?>{'world': 100},
    );
    expect(afterRevoke.failureOrNull?.code.name, 'notFound');
    expect(afterRevoke.failureOrNull?.details, isEmpty);

    // 撤权时 reconcile 不写、不复活。
    final rec = await h.heads.reconcile(
      ownerId: o6Owner,
      aiProfileId: o6Profile,
    );
    expect(rec.reason, 'revoked');
    expect(rec.head!.sourceCursors['world'], 4);
  });

  test('head 不能跨实例读取（owner 不匹配）', () async {
    await h.instances.initializeInstance(
      ownerId: o6Owner,
      aiProfileId: o6Profile,
      requestId: 'own',
    );
    final leaked = await h.heads.read(
      ownerId: o6OwnerB,
      aiProfileId: o6Profile,
    );
    expect(leaked, isNull);
    final head2 = await h.heads.read(ownerId: o6Owner, aiProfileId: o6Profile);
    expect(head2, isA<OrganismStateHead>());
  });
}
