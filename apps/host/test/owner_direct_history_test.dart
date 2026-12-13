import 'dart:convert';

import 'package:jingyu_host/src/brain/owner_direct_history.dart';
import 'package:jingyu_host/src/brain/owner_reply_attempts_migration.dart';
import 'package:jingyu_host/src/messages/messages_migrations.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:test/test.dart';

const _owner = 'hist-owner';
const _ai = 'hist-ai';
const _profile = 'hist-profile';
const _conv = 'hist-conv';
const _otherConv = 'hist-other-conv';

void main() {
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late OwnerDirectHistory history;
  var seq = 0;

  setUp(() async {
    db = await SqliteDatabase.open(
      ':memory:',
      migrations: [
        ...allMigrations,
        ...messagesMigrations,
        ownerReplyAttemptsMigration,
      ],
    );
    cipher = AesGcmColumnCipher(List<int>.generate(32, (i) => i));
    history = OwnerDirectHistory(cipher: cipher);
    seq = 0;
  });
  tearDown(() async => db.close());

  Future<String> message(
    String id, {
    required String sender,
    required String text,
    String? clientMsgId,
    String kind = 'text',
    bool recalled = false,
    String conversationId = _conv,
    int? atSeq,
  }) async {
    final used = atSeq ?? ++seq;
    final sealed = cipher.encrypt(
      jsonEncode({'text': text}),
      aad: 'messages:body:$id',
    );
    await db.execute(
      'INSERT INTO messages(message_id,conversation_id,seq,sender_id,client_msg_id,kind,body,sent_at,recalled_at)'
      ' VALUES(?,?,?,?,?,?,?,?,?)',
      [
        id,
        conversationId,
        used,
        sender,
        clientMsgId ?? id,
        kind,
        sealed,
        '2026-12-14T00:00:00.000Z',
        recalled ? '2026-12-14T01:00:00.000Z' : null,
      ],
    );
    return id;
  }

  Future<void> edit(String messageId) => db.execute(
    "INSERT INTO message_edits(edit_id,message_id,conversation_id,editor_id,body,edited_at)"
    " VALUES(?,?,?,?,?,?)",
    [
      'edit-$messageId',
      messageId,
      _conv,
      _owner,
      cipher.encrypt('{"text":"改过"}', aad: 'message_edits:body:edit-$messageId'),
      '2026-12-14T02:00:00.000Z',
    ],
  );

  /// One published reply: attempt row plus the AI reply whose client_msg_id is
  /// the attempt's request_id.
  Future<void> publish(
    String sourceId,
    String replyId, {
    required String requestId,
    String owner = _owner,
    String ai = _ai,
    String profile = _profile,
    String conversationId = _conv,
    String? replyText,
  }) async {
    await message(
      replyId,
      sender: ai,
      text: replyText ?? 'reply-$replyId',
      clientMsgId: requestId,
      conversationId: conversationId,
    );
    await db.execute(
      'INSERT INTO owner_reply_attempts(source_message_id,ai_profile_id,owner_account_id,ai_account_id,'
      'conversation_id,grant_revision,request_id,status,reply_id)'
      " VALUES(?,?,?,?,?,0,?,'completed',?)",
      [sourceId, profile, owner, ai, conversationId, requestId, replyId],
    );
  }

  Future<OwnerDirectHistoryResult> load({
    int beforeSeq = 1 << 30,
    Set<String> exclude = const {},
    int maxPairs = 8,
    int maxBytes = 4096,
  }) => db.transaction(
    (tx) => history.loadInTx(
      tx,
      ownerAccountId: _owner,
      aiProfileId: _profile,
      aiAccountId: _ai,
      conversationId: _conv,
      beforeSeq: beforeSeq,
      excludeMessageIds: exclude,
      maxPairs: maxPairs,
      maxBytes: maxBytes,
    ),
  );

  test('complete turns come back oldest first and the batch is excluded', () async {
    await message('m1', sender: _owner, text: '第一句');
    await publish('m1', 'r1', requestId: 'req-1', replyText: '第一答');
    await message('m2', sender: _owner, text: '第二句');
    await publish('m2', 'r2', requestId: 'req-2', replyText: '第二答');
    // The live batch: both its source and its reply must stay out.
    await message('m3', sender: _owner, text: '当前输入');
    await publish('m3', 'r3', requestId: 'req-3', replyText: '当前回答');

    final result = await load(beforeSeq: 5, exclude: {'m3', 'r3'});
    expect(result.pairs.map((pair) => pair.user), ['第一句', '第二句']);
    expect(result.pairs.map((pair) => pair.assistant), ['第一答', '第二答']);
    expect(result.pairs.first.userSeq, lessThan(result.pairs.last.userSeq));
    expect(result.diagnostics.pairs, 2);
    expect(result.diagnostics.skippedUnpaired, 1);
  });

  test('unpaired, proactive, recalled, edited and foreign rows never pair', () async {
    await message('u1', sender: _owner, text: '没人回答我');
    await message('p1', sender: _ai, text: '我先开口');
    await message('c1', sender: _owner, text: '被撤回');
    await publish('c1', 'cr', requestId: 'req-c', replyText: '撤回答');
    await db.execute(
      'UPDATE messages SET recalled_at=? WHERE message_id=?',
      ['2026-12-14T03:00:00.000Z', 'c1'],
    );
    await message('e1', sender: _owner, text: '被编辑');
    await publish('e1', 'er', requestId: 'req-e', replyText: '编辑答');
    await edit('e1');
    // Wrong sender on the reply side.
    await message('w1', sender: _owner, text: '错发送方');
    await message('wr', sender: 'someone-else', text: '冒充回复');
    await db.execute(
      'INSERT INTO owner_reply_attempts(source_message_id,ai_profile_id,owner_account_id,ai_account_id,'
      "conversation_id,grant_revision,request_id,status,reply_id) VALUES('w1',?,?,?,?,0,'req-w','completed','wr')",
      [_profile, _owner, _ai, _conv],
    );
    // Another owner/AI/conversation must never leak in.
    await message('x1', sender: 'other-owner', text: '别人的话', conversationId: _otherConv);
    await publish(
      'x1',
      'xr',
      requestId: 'req-x',
      owner: 'other-owner',
      ai: 'other-ai',
      profile: 'other-profile',
      conversationId: _otherConv,
    );

    final result = await load();
    expect(result.pairs, isEmpty);
    expect(result.diagnostics.candidates, 3);
  });

  test('interleaved replies never cross-pair', () async {
    await message('a1', sender: _owner, text: 'A 的问题');
    await message('b1', sender: _owner, text: 'B 的问题');
    // The reply to b1 is appended after a1's reply; pairing is by attempt row
    // and request_id only, never by adjacency.
    await publish('a1', 'ar', requestId: 'req-a', replyText: 'A 的回答');
    await publish('b1', 'br', requestId: 'req-b', replyText: 'B 的回答');

    final result = await load();
    expect(result.pairs.length, 2);
    for (final pair in result.pairs) {
      if (pair.user == 'A 的问题') {
        expect(pair.assistant, 'A 的回答');
      } else {
        expect(pair.user, 'B 的问题');
        expect(pair.assistant, 'B 的回答');
      }
    }
  });

  test('over budget drops the oldest complete turns without truncating', () async {
    await message('m1', sender: _owner, text: '一二三四五六七八九十');
    await publish('m1', 'r1', requestId: 'req-1', replyText: '一二三四五六七八九十');
    await message('m2', sender: _owner, text: '甲乙丙丁戊己庚辛壬癸');
    await publish('m2', 'r2', requestId: 'req-2', replyText: '甲乙丙丁戊己庚辛壬癸');

    // Each turn is 10 CJK characters on both sides: 60 UTF-8 bytes per pair.
    final result = await load(maxBytes: 100);
    expect(result.pairs.length, 1);
    expect(result.pairs.single.user, '甲乙丙丁戊己庚辛壬癸');
    expect(result.pairs.single.assistant, '甲乙丙丁戊己庚辛壬癸');
    expect(result.diagnostics.omittedPairs, 1);
    expect(result.diagnostics.bytes, lessThanOrEqualTo(100));
  });

  test('a pair that is no longer visible fails the fence check', () async {
    await message('m1', sender: _owner, text: '第一句');
    await publish('m1', 'r1', requestId: 'req-1', replyText: '第一答');
    final loaded = await load();
    final pair = loaded.pairs.single;

    Future<bool> visible() => db.transaction(
      (tx) => history.pairStillVisibleInTx(
        tx,
        ownerAccountId: _owner,
        aiAccountId: _ai,
        conversationId: _conv,
        pair: pair,
      ),
    );

    expect(await visible(), isTrue);
    await db.execute(
      'UPDATE messages SET recalled_at=? WHERE message_id=?',
      ['2026-12-14T04:00:00.000Z', 'r1'],
    );
    expect(await visible(), isFalse);
  });
}
