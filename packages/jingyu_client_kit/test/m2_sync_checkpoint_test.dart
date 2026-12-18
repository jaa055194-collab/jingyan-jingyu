/// M2 独立验收（verify-m2）：新页 + 修订页双游标必须落在同一次快照检查点。
///
/// 一页的消息行、删除序号、seq 游标、修订（含未到达行的待合并修订）、修订游标、
/// 可见下界与账号合并已读上界只允许一次落盘；写失败时这些状态一个都不能动。
/// 崩溃发生在"页已提交、修订未提交"之间的窗口因此不存在。
@Timeout(Duration(minutes: 2))
library;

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

Map<String, Object?> _body(ClientShellController shell, int seq) =>
    shell.messagesFor('c').singleWhere((row) => row.seq == seq).body;

void main() {
  test('一页的行、修订与双游标只写一次快照', () async {
    final store = MemoryPersistence();
    final shell = _shell(store);
    await shell.initialize();
    final writesAfterInit = store.writeAttempts;

    await shell.applySyncPage(
      'c',
      [message(1), message(2)],
      nextAfterSeq: 2,
      revisions: [_recall(message(2), 4)],
      revision: 4,
      accountReadSeq: 2,
    );

    expect(
      store.writeAttempts,
      writesAfterInit + 1,
      reason: '新页 + 修订页必须共用一次检查点，而不是页一次、修订一次',
    );
    expect(shell.lastSeqFor('c'), 2);
    expect(shell.revisionFor('c'), 4);
    expect(shell.accountReadSeqFor('c'), 2);
    expect(shell.readSeqFor('c'), 0, reason: '账号合并已读不等于本机已读');
    expect(shell.pendingReadReceiptFor('c'), 0);
    expect(_body(shell, 2), {'recalled': true});

    final restored = _shell(store);
    await restored.initialize();
    expect(restored.lastSeqFor('c'), 2);
    expect(restored.revisionFor('c'), 4);
    expect(restored.accountReadSeqFor('c'), 2);
    expect(_body(restored, 2), {'recalled': true});
  });

  test('写失败：行、seq 游标、修订游标、待合并修订一个都不动', () async {
    final store = MemoryPersistence();
    final shell = _shell(store);
    await shell.initialize();
    await shell.acceptMessage(message(1));
    final before = await store.read();
    final beforeWrites = store.writeAttempts;

    store.fail = true;
    await expectLater(
      shell.applySyncPage(
        'c',
        [message(2)],
        nextAfterSeq: 3,
        deletedSeqs: const [3],
        revisions: [_recall(message(1), 7), _recall(message(9), 8)],
        revision: 8,
        accountReadSeq: 1,
      ),
      throwsStateError,
    );
    expect(store.writeAttempts, beforeWrites + 1);
    expect(await store.read(), before, reason: '失败的检查点不得落盘');
    expect(shell.lastSeqFor('c'), 1);
    expect(shell.revisionFor('c'), 0);
    expect(shell.pendingRevisionCountFor('c'), 0);
    expect(shell.accountReadSeqFor('c'), 0);
    expect(_body(shell, 1), {'text': '1'});
    expect(shell.messagesFor('c').map((row) => row.seq), [1]);

    store.fail = false;
    await shell.applySyncPage(
      'c',
      [message(2)],
      nextAfterSeq: 3,
      deletedSeqs: const [3],
      revisions: [_recall(message(1), 7), _recall(message(9), 8)],
      revision: 8,
      accountReadSeq: 1,
    );
    expect(shell.lastSeqFor('c'), 3);
    expect(shell.revisionFor('c'), 8);
    expect(shell.accountReadSeqFor('c'), 1);
    expect(shell.pendingRevisionCountFor('c'), 1, reason: 'seq 9 尚未到达');
    expect(_body(shell, 1), {'recalled': true});
    expect(_body(shell, 2), {'text': '2'});
  });

  test('待合并撤回在原文带着旧正文到达时生效并在同一检查点清除', () async {
    final store = MemoryPersistence();
    final shell = _shell(store);
    await shell.initialize();
    await shell.acceptMessage(message(1));

    await shell.applySyncPage(
      'c',
      [message(2)],
      nextAfterSeq: 2,
      revisions: [_recall(message(3), 5)],
      revision: 5,
    );
    expect(shell.pendingRevisionCountFor('c'), 1);
    expect(shell.revisionFor('c'), 5);

    // 迟到的原文携带撤回前正文。
    await shell.acceptMessage(message(3));
    expect(_body(shell, 3), {'recalled': true});
    expect(shell.pendingRevisionCountFor('c'), 0);
    expect(shell.lastSeqFor('c'), 3);

    // 更旧的修订/旧正文都不能复活。
    await shell.applyMessageRevisions('c', [message(3)]);
    expect(_body(shell, 3), {'recalled': true});

    final restored = _shell(store);
    await restored.initialize();
    expect(_body(restored, 3), {'recalled': true});
    expect(restored.pendingRevisionCountFor('c'), 0);
    expect(restored.revisionFor('c'), 5);
  });

  test('待合并修订跨重启保留，行在重启后到达仍生效', () async {
    final store = MemoryPersistence();
    final first = _shell(store);
    await first.initialize();
    await first.acceptMessage(message(1));
    await first.applySyncPage(
      'c',
      [message(2)],
      nextAfterSeq: 2,
      revisions: [_recall(message(3), 5)],
      revision: 5,
    );

    final restored = _shell(store);
    await restored.initialize();
    expect(restored.pendingRevisionCountFor('c'), 1);
    await restored.acceptMessage(message(3));
    expect(_body(restored, 3), {'recalled': true});
    expect(restored.pendingRevisionCountFor('c'), 0);
  });

  test('已缓存行上的旧修订与乱序撤回：撤回是终态', () async {
    final store = MemoryPersistence();
    final shell = _shell(store);
    await shell.initialize();
    await shell.acceptMessage(message(1));
    await shell.acceptMessage(message(2));

    await shell.applySyncPage(
      'c',
      const <MessageEventFrame>[],
      nextAfterSeq: 2,
      revisions: [_recall(message(2), 6)],
      revision: 6,
    );
    expect(_body(shell, 2), {'recalled': true});
    expect(shell.revisionFor('c'), 6);

    // 旧的原文页（revision 0）与更旧的修订都不能复活。
    await shell.applyMessageRevisions('c', [message(2)]);
    await shell.applyMessageRevisions('c', [
      MessageEventFrame(
        id: message(2).id,
        at: message(2).at,
        conversationId: 'c',
        seq: 2,
        messageId: message(2).messageId,
        senderId: message(2).senderId,
        kind: message(2).kind,
        body: const {'text': 'edited later but stale'},
        sentAt: message(2).sentAt,
        revision: 3,
      ),
    ]);
    expect(_body(shell, 2), {'recalled': true});
  });
}
