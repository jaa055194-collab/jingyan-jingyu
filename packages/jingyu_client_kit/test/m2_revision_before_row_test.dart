/// M2 独立复现（verify-m2）：撤回/编辑修订先于原文行到达时，终态不得丢失。
///
/// 覆盖 ticket「撤回早于原文」两条到达路径在 kit 层的契约：
/// * stream-before-original：实时 `message.revision` 先于 `message.event`；
/// * sync revision-before-row：修订页里出现游标尚未覆盖的行（修订在页扫描上界
///   之外），随后该行才到达。当前实现丢弃未知 seq 的修订，却照样推进修订游标，
///   于是后到的原文带着旧正文入缓存，之后按 afterRevision 增量同步永远补不回。
@Timeout(Duration(minutes: 2))
library;

import 'dart:convert';

import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

import 'shell_controller_test.dart' show MemoryPersistence, message;

ClientShellController _shell(MemoryPersistence store) => ClientShellController(
  persistence: store,
  submit: (_) async => throw StateError('no submit'),
  requestSync: (_) async {},
);

MessageEventFrame _recall(MessageEventFrame base, int revision) =>
    MessageEventFrame(
      id: base.id,
      at: base.at,
      conversationId: base.conversationId,
      seq: base.seq,
      messageId: base.messageId,
      senderId: base.senderId,
      kind: base.kind,
      body: const {'recalled': true},
      sentAt: base.sentAt,
      revision: revision,
    );

MessageEventFrame _edit(MessageEventFrame base, int revision) =>
    MessageEventFrame(
      id: base.id,
      at: base.at,
      conversationId: base.conversationId,
      seq: base.seq,
      messageId: base.messageId,
      senderId: base.senderId,
      kind: base.kind,
      body: const {'text': 'edited'},
      sentAt: base.sentAt,
      revision: revision,
    );

Map<String, Object?> _bodyOf(ClientShellController shell, int seq) =>
    shell.messagesFor('c').singleWhere((row) => row.seq == seq).body;

void main() {
  test(
    'stream recall before the original row keeps the recall terminal',
    () async {
      final store = MemoryPersistence();
      final shell = _shell(store);
      await shell.initialize();
      await shell.acceptMessage(message(1));

      // 撤回事件先于原文到达（原文行还不在缓存里）。
      await shell.applyMessageRevisions('c', [_recall(message(2), 3)]);
      // 随后才收到原文（stream 推送携带的是撤回前的正文）。
      await shell.acceptMessage(message(2));

      expect(_bodyOf(shell, 2), {
        'recalled': true,
      }, reason: '先到的撤回不能在原文到达时丢成旧正文');

      // 旧修订/旧正文永远不能复活。
      await shell.applyMessageRevisions('c', [message(2)]);
      expect(_bodyOf(shell, 2), {'recalled': true});
    },
  );

  test('recall before the original row survives a restart', () async {
    final store = MemoryPersistence();
    final first = _shell(store);
    await first.initialize();
    await first.acceptMessage(message(1));
    await first.applyMessageRevisions('c', [_recall(message(2), 3)]);

    // 重启：原文尚未到达，撤回必须先被保留下来。
    final restored = _shell(store);
    await restored.initialize();
    await restored.acceptMessage(message(2));
    expect(_bodyOf(restored, 2), {'recalled': true});

    final snapshot = jsonEncode(store.data);
    expect(snapshot, isNot(contains('leftover')));
  });

  test(
    'sync revision for a row beyond the page bound is not skipped',
    () async {
      final store = MemoryPersistence();
      final shell = _shell(store);
      await shell.initialize();
      await shell.acceptMessage(message(1));
      // 一页只有 seq 2；修订页（afterRevision 增量）同时返回了 seq 3 的撤回，
      // seq 3 在这一页的扫描上界之外，所以行尚未入缓存。
      await shell.applySyncPage('c', [message(2)], nextAfterSeq: 2);
      await shell.applyMessageRevisions('c', [
        _recall(message(3), 5),
      ], revision: 5);
      expect(shell.revisionFor('c'), 5, reason: '修订游标如实记录');

      // 原文随后到达（实时推送/ACK 携带撤回前正文）。
      await shell.acceptMessage(message(3));
      expect(_bodyOf(shell, 3), {
        'recalled': true,
      }, reason: '修订游标已越过，afterRevision 增量补不回被丢弃的撤回');

      // 重启后同样保持终态。
      final restored = _shell(store);
      await restored.initialize();
      expect(_bodyOf(restored, 3), {'recalled': true});
    },
  );

  test('edit revision before the original row is not lost either', () async {
    final store = MemoryPersistence();
    final shell = _shell(store);
    await shell.initialize();
    await shell.acceptMessage(message(1));

    await shell.applyMessageRevisions('c', [_edit(message(2), 2)]);
    await shell.acceptMessage(message(2));
    expect(_bodyOf(shell, 2), {'text': 'edited'});

    // 撤回在编辑之后到达（修订号更大）仍然是终态。
    await shell.applyMessageRevisions('c', [_recall(message(2), 3)]);
    expect(_bodyOf(shell, 2), {'recalled': true});
    await shell.applyMessageRevisions('c', [_edit(message(2), 2)]);
    expect(_bodyOf(shell, 2), {'recalled': true});
  });
}
