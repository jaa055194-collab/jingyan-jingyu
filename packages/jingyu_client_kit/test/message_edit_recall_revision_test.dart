import 'dart:convert';

import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

import 'shell_controller_test.dart' show MemoryPersistence, message;

MessageEventFrame revision(
  MessageEventFrame base, {
  Map<String, Object?>? body,
  String? messageId,
  int revision = 0,
}) => MessageEventFrame(
  id: base.id,
  at: base.at,
  conversationId: base.conversationId,
  seq: base.seq,
  messageId: messageId ?? base.messageId,
  senderId: base.senderId,
  kind: base.kind,
  body: body ?? base.body,
  sentAt: base.sentAt,
  revision: revision,
);

ClientShellController shellFor(MemoryPersistence store) =>
    ClientShellController(
      persistence: store,
      submit: (_) async => throw StateError('no submit'),
      requestSync: (_) async => throw StateError('no sync'),
    );

void main() {
  test(
    'a confirmed edit replaces the cached body and persists the marker',
    () async {
      final store = MemoryPersistence();
      final shell = shellFor(store);
      await shell.initialize();
      final edited = message(2);
      await shell.acceptMessage(message(1));
      await shell.acceptMessage(edited);

      expect(
        await shell.applyMessageRevisions('c', [
          revision(edited, body: const {'text': '改好的内容'}),
        ], markEdited: edited.messageId),
        1,
      );
      expect(shell.messagesFor('c').last.body, {'text': '改好的内容'});
      expect(shell.isMessageEdited('c', edited.messageId), isTrue);
      expect(shell.isMessageEdited('c', message(1).messageId), isFalse);
      expect(
        shell.lastSeqFor('c'),
        2,
        reason: 'revisions never move the cursor',
      );

      final reopened = shellFor(store);
      await reopened.initialize();
      expect(reopened.messagesFor('c').last.body, {'text': '改好的内容'});
      expect(reopened.isMessageEdited('c', edited.messageId), isTrue);
    },
  );

  test('a confirmed recall becomes a terminal tombstone', () async {
    final store = MemoryPersistence();
    final shell = shellFor(store);
    await shell.initialize();
    final removed = message(2);
    await shell.acceptMessage(message(1));
    await shell.acceptMessage(removed);

    expect(
      await shell.applyMessageRevisions('c', [
        revision(
          removed,
          body: const {'recalled': true, 'text': 'leftover plaintext'},
        ),
      ]),
      1,
    );
    expect(shell.messagesFor('c').last.body, {'recalled': true});

    // A stale page that still carries the old plaintext must not resurrect it.
    expect(await shell.applyMessageRevisions('c', [removed]), 0);
    expect(shell.messagesFor('c').last.body, {'recalled': true});

    final reopened = shellFor(store);
    await reopened.initialize();
    expect(reopened.messagesFor('c').last.body, {'recalled': true});
    expect(jsonEncode(store.data), isNot(contains('leftover plaintext')));
  });

  test('an unknown sequence is ignored, not invented into the cache', () async {
    final store = MemoryPersistence();
    final shell = shellFor(store);
    await shell.initialize();
    await shell.acceptMessage(message(1));
    expect(
      await shell.applyMessageRevisions('c', [
        revision(message(5), body: const {'text': 'future'}),
      ]),
      0,
    );
    expect(shell.messagesFor('c').map((row) => row.seq), [1]);
    expect(shell.lastSeqFor('c'), 1);
    final id = message(5).messageId;
    expect(
      await shell.applyMessageRevisions('c', [message(5)], markEdited: id),
      0,
    );
    expect(shell.isMessageEdited('c', id), isFalse);
    expect(store.writeAttempts, 1, reason: 'only the initial accept wrote');
  });

  test('a conflicting identity or foreign conversation is refused', () async {
    final store = MemoryPersistence();
    final shell = shellFor(store);
    await shell.initialize();
    final second = message(2);
    await shell.acceptMessage(message(1));
    await shell.acceptMessage(second);

    await expectLater(
      shell.applyMessageRevisions('c', [
        revision(second, messageId: 'other-message'),
      ]),
      throwsFormatException,
    );
    await expectLater(
      shell.applyMessageRevisions('c', [message(2, conversationId: 'other')]),
      throwsFormatException,
    );
    expect(shell.messagesFor('c').singleWhere((row) => row.seq == 2), second);
  });

  test(
    'a failed checkpoint leaves the body, marker and cursor unchanged',
    () async {
      final store = MemoryPersistence();
      final shell = shellFor(store);
      await shell.initialize();
      final second = message(2);
      await shell.acceptMessage(message(1));
      await shell.acceptMessage(second);
      store.fail = true;
      await expectLater(
        shell.applyMessageRevisions('c', [
          revision(second, body: const {'text': 'dropped'}),
        ], markEdited: second.messageId),
        throwsStateError,
      );
      expect(shell.messagesFor('c').last.body, {'text': '2'});
      expect(shell.isMessageEdited('c', second.messageId), isFalse);
      expect(shell.lastSeqFor('c'), 2);
    },
  );

  test(
    'a stale older revision never overwrites a newer merged edit',
    () async {
      final store = MemoryPersistence();
      final shell = shellFor(store);
      await shell.initialize();
      final edited = message(2);
      await shell.acceptMessage(message(1));
      await shell.acceptMessage(edited);

      expect(
        await shell.applyMessageRevisions('c', [
          revision(edited, body: const {'text': '第二版'}, revision: 2),
        ], revision: 2),
        1,
      );
      // 乱序到达的旧修订（1）不得覆盖已合并的修订 2。
      expect(
        await shell.applyMessageRevisions('c', [
          revision(edited, body: const {'text': '第一版'}, revision: 1),
        ]),
        0,
      );
      expect(shell.messagesFor('c').last.body, {'text': '第二版'});
      expect(shell.revisionFor('c'), 2);
    },
  );

  test('a recalled row stays terminal against a stale edit event', () async {
    final store = MemoryPersistence();
    final shell = shellFor(store);
    await shell.initialize();
    final target = message(2);
    await shell.acceptMessage(message(1));
    await shell.acceptMessage(target);
    await shell.applyMessageRevisions('c', [
      revision(target, body: const {'text': '改好的内容'}, revision: 4),
    ], revision: 4);
    await shell.applyMessageRevisions('c', [
      revision(
        target,
        body: const {'recalled': true, 'text': '残留正文'},
        revision: 5,
      ),
    ], revision: 5);
    expect(shell.messagesFor('c').last.body, {'recalled': true});

    // 乱序的旧编辑事件（修订 4）绝不能复活已撤回的正文。
    expect(
      await shell.applyMessageRevisions('c', [
        revision(target, body: const {'text': '改好的内容'}, revision: 4),
      ]),
      0,
    );
    expect(shell.messagesFor('c').last.body, {'recalled': true});
    expect(shell.revisionFor('c'), 5);

    final reopened = shellFor(store);
    await reopened.initialize();
    expect(reopened.messagesFor('c').last.body, {'recalled': true});
    expect(reopened.revisionFor('c'), 5);
  });

  test('a same-body newer revision records the revision cursor', () async {
    final store = MemoryPersistence();
    final shell = shellFor(store);
    await shell.initialize();
    final second = message(2);
    await shell.acceptMessage(message(1));
    await shell.acceptMessage(second);
    expect(
      await shell.applyMessageRevisions('c', [revision(second, revision: 3)], revision: 3),
      1,
    );
    expect(shell.messagesFor('c').last.revision, 3);
    expect(shell.revisionFor('c'), 3);

    final reopened = shellFor(store);
    await reopened.initialize();
    expect(reopened.revisionFor('c'), 3);
    expect(reopened.messagesFor('c').last.revision, 3);
  });

  test('deleted sequence holes advance the cursor only when contiguous', () async {
    final store = MemoryPersistence();
    final shell = shellFor(store);
    await shell.initialize();
    await shell.acceptMessage(message(1));
    expect(await shell.skipDeletedSeqs('c', [2]), isTrue);
    expect(shell.lastSeqFor('c'), 2);
    await shell.acceptMessage(message(3));
    expect(shell.lastSeqFor('c'), 3);

    // 重复下发不前进、不写快照。
    final writes = store.writeAttempts;
    expect(await shell.skipDeletedSeqs('c', [2]), isFalse);
    expect(store.writeAttempts, writes);

    // 不是紧邻的下一条：协议错误，游标不变。
    await expectLater(shell.skipDeletedSeqs('c', [5]), throwsFormatException);
    expect(shell.lastSeqFor('c'), 3);

    final reopened = shellFor(store);
    await reopened.initialize();
    expect(reopened.lastSeqFor('c'), 3);
  });

  test('allowGaps crosses a hidden filtered row between recorded deletions', () async {
    final store = MemoryPersistence();
    final shell = shellFor(store);
    await shell.initialize();
    await shell.acceptMessage(message(1));
    // 2 是闪照隐藏行（由扫描游标越过），3 是删除记录；同一页交错时允许跨过。
    expect(
      await shell.skipDeletedSeqs('c', [3], allowGaps: true),
      isTrue,
    );
    expect(shell.lastSeqFor('c'), 3);
    await shell.acceptMessage(message(4));
    expect(shell.lastSeqFor('c'), 4);
  });
}
