/// P2-01：账号+会话合并已读上界与待补送回执（内核层）。
///
/// 未读上界来自两个独立来源：本机用户的显式阅读（`markRead`）与宿主下发的
/// 账号合并读位点（`applyAccountRead`）。同步接收/实时事件不会写入任何阅读
/// 位点；待补送回执按会话取最大值，确认只清掉已确认的值。
library;

import 'dart:convert';

import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

class _MemoryPersistence implements ClientPersistence {
  Map<String, Object?>? data;
  bool fail = false;
  int writeAttempts = 0;

  @override
  Future<Map<String, Object?>?> read() async => data == null
      ? null
      : Map<String, Object?>.from(jsonDecode(jsonEncode(data)) as Map);

  @override
  Future<void> write(Map<String, Object?> snapshot) async {
    writeAttempts++;
    if (fail) throw StateError('disk full');
    data = Map<String, Object?>.from(jsonDecode(jsonEncode(snapshot)) as Map);
  }
}

MessageEventFrame _message(int seq, {String conversationId = 'c'}) =>
    MessageEventFrame(
      id: '$conversationId-e$seq',
      at: DateTime.utc(2026),
      conversationId: conversationId,
      seq: seq,
      messageId: '$conversationId-m$seq',
      senderId: 'u',
      kind: MessageKind.text,
      body: {'text': '$seq'},
      sentAt: DateTime.utc(2026),
    );

ClientShellController _shell(_MemoryPersistence store) => ClientShellController(
  persistence: store,
  submit: (_) async => throw StateError('read state must not submit'),
  requestSync: (_) async => throw StateError('Unexpected sync request'),
);

Map<String, Object?> _shellSection(_MemoryPersistence store) =>
    Map<String, Object?>.from(store.data!['shell']! as Map);

void main() {
  test('同步页与实时行不推进任何阅读位点，也不产生待补送回执', () async {
    final store = _MemoryPersistence();
    final shell = _shell(store);
    await shell.initialize();
    await shell.applySyncPage('c', [
      _message(1),
      _message(2),
    ], nextAfterSeq: null);
    expect(await shell.acceptMessage(_message(3)), MergeOutcome.applied);

    expect(shell.lastSeqFor('c'), 3);
    expect(shell.readSeqFor('c'), 0);
    expect(shell.accountReadSeqFor('c'), 0);
    expect(shell.pendingReadReceiptFor('c'), 0);
    expect(shell.pendingReadReceipts, isEmpty);
  });

  test('显式阅读与待补送回执同一次检查点落盘，合并取最大且不倒退', () async {
    final store = _MemoryPersistence();
    final shell = _shell(store);
    await shell.initialize();
    for (final seq in [1, 2, 3]) {
      await shell.acceptMessage(_message(seq));
    }

    await shell.markRead('c', 2, queueReceipt: true);
    expect(shell.readSeqFor('c'), 2);
    expect(shell.pendingReadReceiptFor('c'), 2);
    expect((_shellSection(store)['pendingReadReceipts']! as Map)['c'], 2);

    // 更低的重复阅读既不后退也不重写。
    final writes = store.writeAttempts;
    await shell.markRead('c', 1, queueReceipt: true);
    await shell.markRead('c', 0);
    expect(shell.readSeqFor('c'), 2);
    expect(shell.pendingReadReceiptFor('c'), 2);
    expect(store.writeAttempts, writes);

    // 再次读到更高位置：本地读位点与待送回执一起前进到最大值。
    await shell.markRead('c', 3, queueReceipt: true);
    expect(shell.readSeqFor('c'), 3);
    expect(shell.pendingReadReceiptFor('c'), 3);
    expect(shell.readSeqFor('other'), 0);

    // 失败的检查点同时保留旧读位点和旧待送回执。
    await shell.acceptMessage(_message(4));
    store.fail = true;
    await expectLater(
      shell.markRead('c', 4, queueReceipt: true),
      throwsStateError,
    );
    expect(shell.readSeqFor('c'), 3);
    expect(shell.pendingReadReceiptFor('c'), 3);
    store.fail = false;
  });

  test('确认回执只清掉已确认的值，更新中的待送位点保持', () async {
    final store = _MemoryPersistence();
    final shell = _shell(store);
    await shell.initialize();
    for (final seq in [1, 2, 3]) {
      await shell.acceptMessage(_message(seq));
    }
    await shell.markRead('c', 2, queueReceipt: true);
    await shell.markRead('c', 3, queueReceipt: true);
    expect(shell.pendingReadReceiptFor('c'), 3);

    // 旧请求（seq 2）迟到成功：更新的待送位点 3 仍需补送。
    await shell.confirmReadReceipt('c', 2);
    expect(shell.pendingReadReceiptFor('c'), 3);

    await shell.confirmReadReceipt('c', 3);
    expect(shell.pendingReadReceiptFor('c'), 0);
    expect(shell.pendingReadReceipts, isEmpty);
    expect(shell.readSeqFor('c'), 3, reason: '确认回执不改变本机阅读位点');

    // 没有待送回执时确认是空操作，不产生写入。
    final writes = store.writeAttempts;
    await shell.confirmReadReceipt('c', 3);
    await shell.confirmReadReceipt('unknown', 1);
    expect(store.writeAttempts, writes);
  });

  test('账号合并读位点单调前进并跨重启保持，不写本机阅读与待送回执', () async {
    final store = _MemoryPersistence();
    final shell = _shell(store);
    await shell.initialize();
    for (final seq in [1, 2, 3, 4, 5]) {
      await shell.acceptMessage(_message(seq));
    }

    await shell.applyAccountRead('c', 2);
    expect(shell.accountReadSeqFor('c'), 2);
    final writes = store.writeAttempts;
    await shell.applyAccountRead('c', 1);
    await shell.applyAccountRead('c', 0);
    expect(shell.accountReadSeqFor('c'), 2);
    expect(store.writeAttempts, writes);

    await shell.applyAccountRead('c', 5);
    expect(shell.accountReadSeqFor('c'), 5);
    expect(shell.readSeqFor('c'), 0, reason: '别处设备读过不等于本机用户读过');
    expect(shell.pendingReadReceiptFor('c'), 0);

    final restart = _shell(store);
    await restart.initialize();
    expect(restart.accountReadSeqFor('c'), 5);
    expect(restart.readSeqFor('c'), 0);
    expect(restart.pendingReadReceiptFor('c'), 0);
    expect(restart.accountReadSeqFor('unknown'), 0);
  });

  test('待补送回执跨重启保留，并按最大值合并本机读位点', () async {
    final store = _MemoryPersistence();
    final shell = _shell(store);
    await shell.initialize();
    for (final seq in [1, 2, 3]) {
      await shell.acceptMessage(_message(seq));
    }
    await shell.markRead('c', 2, queueReceipt: true);

    // 离线读完再连上：本地已读到头时待送回执仍必须补送。
    final restart = _shell(store);
    await restart.initialize();
    expect(restart.readSeqFor('c'), 2);
    expect(restart.pendingReadReceiptFor('c'), 2);

    // 重启后读到更高位置：待送回执合并到 3。
    await restart.markRead('c', 3, queueReceipt: true);
    expect(restart.pendingReadReceiptFor('c'), 3);
    await restart.confirmReadReceipt('c', 3);
    final settled = _shell(store);
    await settled.initialize();
    expect(settled.pendingReadReceiptFor('c'), 0);
  });

  test('阅读位点夹在已缓存的头部，回执也按夹紧值登记', () async {
    final store = _MemoryPersistence();
    final shell = _shell(store);
    await shell.initialize();
    await shell.acceptMessage(_message(1));
    await shell.acceptMessage(_message(2));

    await shell.markRead('c', 999, queueReceipt: true);
    expect(shell.readSeqFor('c'), 2);
    expect(shell.pendingReadReceiptFor('c'), 2);
  });

  test('旧快照没有新键时读位点、账号位点与待送回执都从 0 开始', () async {
    final store = _MemoryPersistence();
    final shell = _shell(store);
    await shell.initialize();
    await shell.acceptMessage(_message(1));
    await shell.markRead('c', 1);
    final section = _shellSection(store)
      ..remove('accountReadSeq')
      ..remove('pendingReadReceipts');
    store.data = <String, Object?>{...store.data!, 'shell': section};

    final restart = _shell(store);
    await restart.initialize();
    expect(restart.readSeqFor('c'), 1);
    expect(restart.accountReadSeqFor('c'), 0);
    expect(restart.pendingReadReceiptFor('c'), 0);
  });
}
