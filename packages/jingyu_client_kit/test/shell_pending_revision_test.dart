import 'dart:convert';

import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:test/test.dart';

import 'message_edit_recall_revision_test.dart' show revision;
import 'shell_controller_test.dart'
    show MemoryPersistence, historyShell, message;

/// M2「撤回早于原文」：修订（编辑/撤回）可能先于原文到达本机。未知 seq 的
/// 修订必须持久化为 pending，在原文经同步页、实时事件或旧库补拉到达时原子
/// 合并；撤回是终态，旧修订永远不能复活正文，pending 有界但不能丢撤回。
List<Map<String, Object?>> _pendingRows(MemoryPersistence store) {
  final shell = store.data!['shell'] as Map?;
  final raw = shell?['pendingRevisions'];
  if (raw is! List) return const [];
  return [for (final row in raw) Map<String, Object?>.from(row as Map)];
}

int _pendingSeq(Map<String, Object?> envelope) =>
    (envelope['payload'] as Map)['seq'] as int;

Map<String, Object?> _pendingBody(Map<String, Object?> envelope) =>
    Map<String, Object?>.from((envelope['payload'] as Map)['body'] as Map);

void main() {
  test(
    'a recall before its row survives a restart and wins over the page row',
    () async {
      final store = MemoryPersistence();
      final shell = historyShell(store);
      await shell.initialize();
      await shell.acceptMessage(message(1));

      // The host's revision page includes seq 4, whose row is not cached yet.
      await shell.applyMessageRevisions('c', [
        revision(
          message(4),
          body: const {'recalled': true, 'text': '残留正文'},
          revision: 2,
        ),
      ], revision: 2);
      expect(shell.messagesFor('c').map((row) => row.seq), [1]);
      expect(shell.revisionFor('c'), 2);

      // Restart: the pending recall must still be durable.
      final restored = historyShell(store);
      await restored.initialize();
      expect(restored.revisionFor('c'), 2);

      await restored.applySyncPage('c', [
        message(2),
        message(3),
        message(4),
      ], nextAfterSeq: 4);
      expect(restored.messagesFor('c').map((row) => row.seq), [1, 2, 3, 4]);
      expect(restored.messagesFor('c').last.body, {'recalled': true});
      expect(restored.lastSeqFor('c'), 4);

      final again = historyShell(store);
      await again.initialize();
      expect(again.messagesFor('c').last.body, {'recalled': true});
      expect(jsonEncode(store.data), isNot(contains('残留正文')));
    },
  );

  test('a stale live append cannot resurrect a recalled row', () async {
    final store = MemoryPersistence();
    final shell = historyShell(store);
    await shell.initialize();

    // message.revision arrives before the original message.event.
    await shell.applyMessageRevisions('c', [
      revision(message(1), body: const {'recalled': true}, revision: 3),
    ], revision: 3);
    expect(shell.messagesFor('c'), isEmpty);

    expect(await shell.acceptMessage(message(1)), MergeOutcome.applied);
    expect(shell.messagesFor('c').single.body, {'recalled': true});
    expect(shell.revisionFor('c'), 3);

    // A duplicate/stale append and an older edit cannot bring the text back.
    expect(await shell.acceptMessage(message(1)), MergeOutcome.duplicate);
    expect(
      await shell.applyMessageRevisions('c', [
        revision(message(1), body: const {'text': 'old'}, revision: 2),
      ]),
      0,
    );
    expect(shell.messagesFor('c').single.body, {'recalled': true});

    final restored = historyShell(store);
    await restored.initialize();
    expect(restored.messagesFor('c').single.body, {'recalled': true});
  });

  test(
    'a pending edit applies to a backfilled row without moving the cursor',
    () async {
      final store = MemoryPersistence();
      final shell = historyShell(store);
      await shell.initialize();
      await shell.applySyncPage('c', [message(1), message(3)], nextAfterSeq: 3);

      await shell.applyMessageRevisions('c', [
        revision(message(2), body: const {'text': 'edited'}, revision: 4),
      ], revision: 4);
      expect(shell.messagesFor('c').map((row) => row.seq), [1, 3]);

      expect(await shell.mergeBackfilledRows('c', [message(2)]), 1);
      expect(shell.messagesFor('c').map((row) => row.seq), [1, 2, 3]);
      expect(shell.messagesFor('c')[1].body, {'text': 'edited'});
      expect(shell.lastSeqFor('c'), 3);
      expect(shell.revisionFor('c'), 4);

      // Applied pending entries are pruned from the durable map.
      expect(_pendingRows(store), isEmpty);
    },
  );

  test('a newer pending edit wins, an older one is ignored', () async {
    final store = MemoryPersistence();
    final shell = historyShell(store);
    await shell.initialize();
    await shell.applyMessageRevisions('c', [
      revision(message(2), body: const {'text': 'v1'}, revision: 2),
    ], revision: 2);
    await shell.applyMessageRevisions('c', [
      revision(message(2), body: const {'text': 'stale'}, revision: 1),
    ]);
    await shell.applyMessageRevisions('c', [
      revision(message(2), body: const {'text': 'v2'}, revision: 3),
    ], revision: 3);

    await shell.applySyncPage('c', [message(1), message(2)], nextAfterSeq: 2);
    expect(shell.messagesFor('c').last.body, {'text': 'v2'});
    expect(shell.messagesFor('c').last.revision, 3);
  });

  test('a pending recall is terminal against a later edit', () async {
    final store = MemoryPersistence();
    final shell = historyShell(store);
    await shell.initialize();
    await shell.applyMessageRevisions('c', [
      revision(message(2), body: const {'recalled': true}, revision: 5),
    ], revision: 5);
    // Even a higher-numbered edit cannot reopen a recall.
    await shell.applyMessageRevisions('c', [
      revision(message(2), body: const {'text': 'reopened'}, revision: 6),
    ], revision: 6);

    await shell.applySyncPage('c', [message(1), message(2)], nextAfterSeq: 2);
    expect(shell.messagesFor('c').last.body, {'recalled': true});
  });

  test(
    'pending revisions are bounded, evicting lowest-seq non-recall rows',
    () async {
      final store = MemoryPersistence();
      final shell = historyShell(store);
      await shell.initialize();

      // 300 edits for rows that have not arrived yet.
      await shell.applyMessageRevisions('c', [
        for (var seq = 1; seq <= 300; seq++)
          revision(message(seq), body: {'text': 'edit-$seq'}, revision: seq),
      ], revision: 300);
      var pending = _pendingRows(store);
      expect(pending.length, 256);
      expect(_pendingSeq(pending.first), 45);
      expect(_pendingSeq(pending.last), 300);

      // A recall for the lowest seq is never the eviction victim: the cap drops
      // the lowest-seq *non-recall* pending entry instead.
      await shell.applyMessageRevisions('c', [
        revision(message(1), body: const {'recalled': true}, revision: 301),
      ], revision: 301);
      pending = _pendingRows(store);
      expect(pending.length, 256);
      final bySeq = {for (final row in pending) _pendingSeq(row): row};
      expect(bySeq.containsKey(1), isTrue);
      expect(_pendingBody(bySeq[1]!), {'recalled': true});
      expect(bySeq.containsKey(45), isFalse);

      // The recall is applied when its row finally arrives.
      await shell.applySyncPage('c', [message(1)], nextAfterSeq: 1);
      expect(shell.messagesFor('c').single.body, {'recalled': true});
    },
  );

  test('unapplied recalls are never evicted, even past the cap', () async {
    final store = MemoryPersistence();
    final shell = historyShell(store);
    await shell.initialize();
    await shell.applyMessageRevisions('c', [
      for (var seq = 1; seq <= 300; seq++)
        revision(message(seq), body: const {'recalled': true}, revision: seq),
    ], revision: 300);
    final pending = _pendingRows(store);
    expect(pending.length, 300);
    expect(
      pending.every((row) => _pendingBody(row)['recalled'] == true),
      isTrue,
    );
  });

  test(
    'a conflicting pending identity is refused without moving the cursor',
    () async {
      final store = MemoryPersistence();
      final shell = historyShell(store);
      await shell.initialize();
      await shell.applyMessageRevisions('c', [
        revision(message(4), body: const {'text': 'edit'}, revision: 2),
      ], revision: 2);

      await expectLater(
        shell.applyMessageRevisions('c', [
          revision(message(4), messageId: 'other-message', revision: 3),
        ], revision: 3),
        throwsFormatException,
      );
      expect(shell.revisionFor('c'), 2);

      // A row whose identity conflicts with the pending revision is refused too.
      await expectLater(
        shell.applySyncPage('c', [
          message(1),
          revision(message(4), messageId: 'other-message'),
        ], nextAfterSeq: 4),
        throwsFormatException,
      );
      expect(shell.messagesFor('c'), isEmpty);
      expect(shell.lastSeqFor('c'), 0);
    },
  );

  test(
    'a sync page commits rows, revisions and both cursors in one checkpoint',
    () async {
      final store = MemoryPersistence();
      final shell = historyShell(store);
      await shell.initialize();
      await shell.acceptMessage(message(1));
      final writes = store.writeAttempts;

      final applied = await shell.applySyncPage(
        'c',
        [message(2), message(3)],
        nextAfterSeq: 3,
        revisions: [
          // seq 2 is edited in this page; seq 5 is recalled before its row.
          revision(message(2), body: const {'text': 'edited'}, revision: 2),
          revision(message(5), body: const {'recalled': true}, revision: 3),
        ],
        revision: 3,
        accountReadSeq: 1,
      );

      expect(
        store.writeAttempts,
        writes + 1,
        reason: 'one checkpoint per page',
      );
      expect(applied.map((row) => row.seq), [2, 3]);
      expect(shell.messagesFor('c')[1].body, {'text': 'edited'});
      expect(shell.lastSeqFor('c'), 3);
      expect(shell.revisionFor('c'), 3);
      expect(shell.accountReadSeqFor('c'), 1);
      expect(shell.pendingRevisionCountFor('c'), 1);

      // A restart sees one consistent checkpoint: the seq cursor, the revision
      // cursor, the merged rows and the pending recall all agree.
      final restored = historyShell(store);
      await restored.initialize();
      expect(restored.lastSeqFor('c'), 3);
      expect(restored.revisionFor('c'), 3);
      expect(restored.accountReadSeqFor('c'), 1);
      expect(restored.pendingRevisionCountFor('c'), 1);

      await restored.applySyncPage('c', [
        message(4),
        message(5),
      ], nextAfterSeq: 5);
      expect(restored.messagesFor('c').last.body, {'recalled': true});
      expect(restored.pendingRevisionCountFor('c'), 0);
    },
  );

  test('the history floor joins the same page checkpoint', () async {
    final store = MemoryPersistence();
    final shell = historyShell(store);
    await shell.initialize();
    await shell.applySyncPage('c', [
      message(1),
      message(2),
      message(3),
    ], nextAfterSeq: 3);
    final writes = store.writeAttempts;

    await shell.applySyncPage(
      'c',
      [message(4)],
      nextAfterSeq: 4,
      firstVisibleSeq: 3,
    );
    expect(store.writeAttempts, writes + 1);
    expect(shell.messagesFor('c').map((row) => row.seq), [3, 4]);
    expect(shell.lastSeqFor('c'), 4);

    final restored = historyShell(store);
    await restored.initialize();
    expect(restored.messagesFor('c').map((row) => row.seq), [3, 4]);
  });

  test(
    'a failed page checkpoint leaves both cursors and pending unchanged',
    () async {
      final store = MemoryPersistence();
      final shell = historyShell(store);
      await shell.initialize();
      await shell.acceptMessage(message(1));
      store.fail = true;

      await expectLater(
        shell.applySyncPage(
          'c',
          [message(2)],
          nextAfterSeq: 2,
          revisions: [
            revision(message(5), body: const {'recalled': true}, revision: 3),
          ],
          revision: 3,
        ),
        throwsStateError,
      );
      expect(shell.lastSeqFor('c'), 1);
      expect(shell.revisionFor('c'), 0);
      expect(shell.pendingRevisionCountFor('c'), 0);
      expect(shell.messagesFor('c').map((row) => row.seq), [1]);

      store.fail = false;
      await shell.applySyncPage(
        'c',
        [message(2)],
        nextAfterSeq: 2,
        revisions: [
          revision(message(5), body: const {'recalled': true}, revision: 3),
        ],
        revision: 3,
      );
      expect(shell.lastSeqFor('c'), 2);
      expect(shell.revisionFor('c'), 3);
      expect(shell.pendingRevisionCountFor('c'), 1);
    },
  );

  test(
    'an old snapshot without revision keys restores empty revision state',
    () async {
      final store = MemoryPersistence();
      final shell = historyShell(store);
      await shell.initialize();
      await shell.acceptMessage(message(1));
      final section = Map<String, Object?>.from(store.data!['shell'] as Map)
        ..remove('revisions')
        ..remove('pendingRevisions');
      store.data = <String, Object?>{...store.data!, 'shell': section};

      final restored = historyShell(store);
      await restored.initialize();
      expect(restored.revisionFor('c'), 0);
      expect(restored.pendingRevisionCountFor('c'), 0);
      expect(restored.messagesFor('c').map((row) => row.seq), [1]);
      expect(_pendingRows(store), isEmpty);
    },
  );

  test('a revision below the history floor is pruned, not cached', () async {
    final store = MemoryPersistence();
    final shell = historyShell(store);
    await shell.initialize();
    await shell.applyMessageRevisions('c', [
      revision(message(2), body: const {'recalled': true}, revision: 2),
    ], revision: 2);

    await shell.applySyncHistoryFloor('c', 5);
    await shell.applySyncPage('c', [message(5)], nextAfterSeq: 5);
    expect(shell.messagesFor('c').map((row) => row.seq), [5]);
    expect(shell.lastSeqFor('c'), 5);
    expect(_pendingRows(store), isEmpty);
  });
}
