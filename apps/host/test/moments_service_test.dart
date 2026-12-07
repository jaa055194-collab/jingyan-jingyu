import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/moments/moments_migration.dart';
import 'package:jingyu_host/src/moments/moments_service.dart';
import 'package:jingyu_host/src/messages/messages_migrations.dart';
import 'package:jingyu_host/src/social/friendship_migrations.dart';
import 'package:jingyu_host/src/social/social_migrations.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_audit_log.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:test/test.dart';

const migrations = [
  ...allMigrations,
  ...accountsMigrations,
  ...messagesMigrations,
  ...socialMigrations,
  friendshipMigration,
  momentsMigration,
  momentsIdempotencyMigration,
  momentsImageMigration,
];

List<Map<String, Object?>> rowsOf(Map<String, Object?> feed) => [
  for (final row in feed['moments']! as List)
    (row as Map).cast<String, Object?>(),
];

void main() {
  late Directory directory;
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late FakeClock clock;
  var nextId = 0;

  MomentService service() => MomentService(
    database: db,
    cipher: cipher,
    clock: clock,
    writeAudit: SqliteAuditLog.recordInTransaction,
    newId: () => 'fixture${++nextId}',
  );

  Future<void> seedAccount(
    String id, {
    required String kind,
    String? operator,
    bool disabled = false,
  }) async {
    await db.execute(
      'INSERT INTO account '
      '(id,display_name,kind,is_admin,disabled,password_hash,failed_passwords,locked_until) '
      'VALUES (?,?,?,0,?,?,0,0)',
      [
        id,
        id.toUpperCase(),
        kind,
        disabled ? 1 : 0,
        kind == 'ai' ? null : 'hash',
      ],
    );
    if (operator != null) {
      await db.execute(
        'INSERT INTO ai_operator(ai_id,operator_id) VALUES (?,?)',
        [id, operator],
      );
    }
  }

  Future<void> befriend(String a, String b) async {
    final pair = a.compareTo(b) < 0 ? [a, b] : [b, a];
    await db.execute(
      'INSERT INTO friendships(account_low,account_high,created_at) VALUES (?,?,?)',
      [...pair, clock.now().millisecondsSinceEpoch],
    );
  }

  Future<void> block(String blocker, String target) async {
    await db.execute(
      'INSERT INTO account_blocks(blocker,target,created_at) VALUES (?,?,?)',
      [blocker, target, clock.now().millisecondsSinceEpoch],
    );
  }

  Future<String> publish(
    String author,
    String visibility, {
    String text = '正文',
    List<String> topics = const [],
  }) async {
    final result = await service().publish(
      authorAccountId: author,
      text: text,
      visibility: visibility,
      topics: topics,
    );
    expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
    return result.value['id']! as String;
  }

  Future<void> seedAttachment(
    String id,
    String owner, {
    String kind = 'image',
    String mime = 'image/png',
  }) => db.execute(
    'INSERT INTO attachments('
    'id,owner_account_id,conversation_id,kind,mime,size,sha256,rel_path,'
    'width,height,duration_ms,extracted_text,extraction_status,created_at'
    ') VALUES(?,?,NULL,?,?,1,?,?,NULL,NULL,NULL,NULL,?,?)',
    [
      id,
      owner,
      kind,
      mime,
      'a' * 64,
      '$owner/$id',
      'unsupported',
      clock.now().toUtc().toIso8601String(),
    ],
  );

  Future<Result<Map<String, Object?>>> publishGenerated({
    String ownerAccountId = 'a',
    String aiAccountId = 'ai_a',
    String text = '她想分享这一刻',
    String visibility = 'friends',
    List<String> topics = const ['日常'],
    String attachmentId = 'att_ai',
    String generationId = 'gen_1',
  }) => db.transaction(
    (tx) => service().publishGeneratedInTransaction(
      tx,
      ownerAccountId: ownerAccountId,
      aiAccountId: aiAccountId,
      text: text,
      visibility: visibility,
      topics: topics,
      attachmentId: attachmentId,
      generationId: generationId,
    ),
  );

  setUp(() async {
    nextId = 0;
    directory = await Directory.systemTemp.createTemp('moments-service-');
    db = await SqliteDatabase.open(
      '${directory.path}/host.sqlite',
      migrations: migrations,
    );
    cipher = AesGcmColumnCipher(List<int>.generate(32, (index) => index + 1));
    clock = FakeClock(DateTime.utc(2026, 11, 20, 8));
    for (final name in ['a', 'b', 'c']) {
      await seedAccount(name, kind: 'human');
    }
    await seedAccount('d', kind: 'human', disabled: true);
    await seedAccount('ai_a', kind: 'ai', operator: 'a');
    await seedAccount('ai_b', kind: 'ai', operator: 'b');
    await seedAccount('ai_d', kind: 'ai', operator: 'd');
  });

  tearDown(() async {
    cipher.dispose();
    await db.close();
    await directory.delete(recursive: true);
  });

  group('publish', () {
    test(
      'human author publishes encrypted content with topics and seq 1',
      () async {
        final result = await service().publish(
          authorAccountId: 'a',
          text: '今天很好',
          visibility: 'friends',
          topics: ['旅行', '日常'],
        );
        expect(result.isOk, isTrue);
        final moment = result.value;
        expect(moment['authorId'], 'a');
        expect(moment['authorName'], 'A');
        expect(moment['visibility'], 'friends');
        expect(moment['text'], '今天很好');
        expect(moment['topics'], ['旅行', '日常']);
        expect(moment['seq'], 1);
        expect(moment['likeCount'], 0);
        expect(moment['commentCount'], 0);
        expect(moment['likedByMe'], isFalse);
        expect(moment['attachmentId'], isNull);
        expect(moment['generated'], isFalse);
        expect(moment['generatedLabel'], isNull);
        final createdAt = DateTime.parse(moment['createdAt']! as String);
        expect(createdAt.isUtc, isTrue);
        expect(createdAt, DateTime.utc(2026, 11, 20, 8));
      },
    );

    test('non-human author is rejected fail-closed', () async {
      final result = await service().publish(
        authorAccountId: 'ai_a',
        text: 'AI 想自己发动态',
        visibility: 'all',
      );
      expect(result.failureOrNull?.code, FailureCode.forbidden);
      // An AI whose operator is disabled is not an eligible author either.
      final inactive = await service().publish(
        authorAccountId: 'ai_d',
        text: '停用的 AI',
        visibility: 'all',
      );
      expect(inactive.isErr, isTrue);
      expect(await db.query('SELECT * FROM moments'), isEmpty);
    });

    test(
      'missing or disabled authors and malformed input are rejected',
      () async {
        for (final (future, code) in [
          (
            service().publish(
              authorAccountId: 'ghost',
              text: 'x',
              visibility: 'all',
            ),
            FailureCode.notFound,
          ),
          (
            service().publish(
              authorAccountId: 'd',
              text: 'x',
              visibility: 'all',
            ),
            FailureCode.notFound,
          ),
          (
            service().publish(
              authorAccountId: 'bad!id',
              text: 'x',
              visibility: 'all',
            ),
            FailureCode.invalidArgument,
          ),
          (
            service().publish(
              authorAccountId: 'a',
              text: '',
              visibility: 'all',
            ),
            FailureCode.invalidArgument,
          ),
          (
            service().publish(
              authorAccountId: 'a',
              text: '   ',
              visibility: 'all',
            ),
            FailureCode.invalidArgument,
          ),
          (
            service().publish(
              authorAccountId: 'a',
              text: 'x' * 2001,
              visibility: 'all',
            ),
            FailureCode.invalidArgument,
          ),
          (
            service().publish(
              authorAccountId: 'a',
              text: 'x',
              visibility: 'public',
            ),
            FailureCode.invalidArgument,
          ),
          (
            service().publish(
              authorAccountId: 'a',
              text: 'x',
              visibility: 'self',
              topics: ['1', '2', '3', '4', '5', '6'],
            ),
            FailureCode.invalidArgument,
          ),
          (
            service().publish(
              authorAccountId: 'a',
              text: 'x',
              visibility: 'all',
              topics: ['x' * 31],
            ),
            FailureCode.invalidArgument,
          ),
          (
            service().publish(
              authorAccountId: 'a',
              text: 'x',
              visibility: 'all',
              topics: ['  '],
            ),
            FailureCode.invalidArgument,
          ),
          (
            service().publish(
              authorAccountId: 'a',
              text: 'x',
              visibility: 'all',
              topics: ['旅行', '旅行'],
            ),
            FailureCode.invalidArgument,
          ),
        ]) {
          final result = await future;
          expect(result.failureOrNull?.code, code);
        }
        expect(await db.query('SELECT * FROM moments'), isEmpty);
        expect(await db.query('SELECT * FROM audit_log'), isEmpty);
      },
    );

    test('topic trimming is stored encrypted', () async {
      final id = await publish('a', 'all', topics: [' 旅行 ', '日常']);
      final stored = await db.query(
        'SELECT topic FROM moment_topics WHERE moment_id=? ORDER BY ordinal',
        [id],
      );
      expect(stored, hasLength(2));
      for (final row in stored) {
        expect(row['topic'], isNot(contains('旅行')));
        expect(row['topic'], isNot(contains('日常')));
      }
    });
  });

  group('generated image moments', () {
    test(
      'trusted composition publishes an AI-owned image with generated labels',
      () async {
        await seedAttachment('att_ai', 'ai_a');
        final result = await publishGenerated();
        expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
        final moment = result.value;
        expect(moment['authorId'], 'ai_a');
        expect(moment['attachmentId'], 'att_ai');
        expect(moment['generated'], isTrue);
        expect(moment['generatedLabel'], '生成');
        expect(moment['text'], '她想分享这一刻');
        expect(moment['topics'], ['日常']);

        final stored = (await db.query(
          'SELECT attachment_id,generation_id,generated,generated_label '
          'FROM moments WHERE id=?',
          [moment['id']],
        )).single;
        expect(stored, {
          'attachment_id': 'att_ai',
          'generation_id': 'gen_1',
          'generated': 1,
          'generated_label': '生成',
        });
        final feed = (await service().feed(viewerAccountId: 'ai_a')).value;
        final projected = rowsOf(feed).single;
        expect(projected['attachmentId'], 'att_ai');
        expect(projected['generated'], isTrue);
        expect(projected['generatedLabel'], '生成');
        final audit = await db.query('SELECT action FROM audit_log');
        expect(audit.map((row) => row['action']), ['moment.publishGenerated']);
        expect(await db.schemaVersion(), greaterThanOrEqualTo(312));
      },
    );

    test(
      'generated publication rejects wrong operator, inactive AI and non-AI attachments',
      () async {
        await seedAttachment('att_ai', 'ai_a');
        await seedAttachment('att_b', 'ai_b');
        await seedAttachment('att_file', 'ai_a', kind: 'file');
        await seedAttachment('att_text', 'ai_a', mime: 'text/plain');
        final cases = <(Future<Result<Map<String, Object?>>>, FailureCode)>[
          (publishGenerated(ownerAccountId: 'b'), FailureCode.notFound),
          (publishGenerated(aiAccountId: 'ai_d'), FailureCode.notFound),
          (publishGenerated(attachmentId: 'att_b'), FailureCode.notFound),
          (publishGenerated(attachmentId: 'att_file'), FailureCode.notFound),
          (publishGenerated(attachmentId: 'att_text'), FailureCode.notFound),
          (publishGenerated(attachmentId: 'missing'), FailureCode.notFound),
          (publishGenerated(text: ''), FailureCode.invalidArgument),
          (publishGenerated(visibility: 'public'), FailureCode.invalidArgument),
        ];
        for (final (future, code) in cases) {
          expect((await future).failureOrNull?.code, code);
        }
        expect(await db.query('SELECT * FROM moments'), isEmpty);
        expect(await db.query('SELECT * FROM audit_log'), isEmpty);
      },
    );

    test(
      'attachment lookup inherits moment visibility and never bypasses blocks',
      () async {
        await seedAttachment('att_ai', 'ai_a');
        await befriend('ai_a', 'b');
        final published = await publishGenerated();
        final momentId = published.value['id']! as String;
        final byAuthor = await service().attachmentForViewer(
          viewerAccountId: 'ai_a',
          momentId: momentId,
        );
        expect(byAuthor.isOk, isTrue);
        expect(byAuthor.value.attachmentId, 'att_ai');
        expect(byAuthor.value.authorAccountId, 'ai_a');
        final byFriend = await service().attachmentForViewer(
          viewerAccountId: 'b',
          momentId: momentId,
        );
        expect(byFriend.isOk, isTrue);
        expect(
          (await service().attachmentForViewer(
            viewerAccountId: 'c',
            momentId: momentId,
          )).failureOrNull?.code,
          FailureCode.notFound,
        );
        await block('b', 'ai_a');
        expect(
          (await service().attachmentForViewer(
            viewerAccountId: 'b',
            momentId: momentId,
          )).failureOrNull?.code,
          FailureCode.notFound,
        );
        expect(
          (await service().attachmentForViewer(
            viewerAccountId: 'ai_a',
            momentId: momentId,
          )).isOk,
          isTrue,
        );
        final withoutImage = await publish('a', 'all');
        expect(
          (await service().attachmentForViewer(
            viewerAccountId: 'a',
            momentId: withoutImage,
          )).failureOrNull?.code,
          FailureCode.notFound,
        );
      },
    );
  });

  group('feed visibility', () {
    test('self/friends/all matrix with author and active viewers', () async {
      await befriend('a', 'b');
      final self = await publish('a', 'self', text: '只给自己');
      final friends = await publish('a', 'friends', text: '给好友');
      final all = await publish('a', 'all', text: '给所有人');

      final byA = await service().feed(viewerAccountId: 'a');
      expect(byA.isOk, isTrue);
      expect(rowsOf(byA.value).map((row) => row['id']), [all, friends, self]);
      final byB = await service().feed(viewerAccountId: 'b');
      expect(rowsOf(byB.value).map((row) => row['id']), [all, friends]);
      final byC = await service().feed(viewerAccountId: 'c');
      expect(rowsOf(byC.value).map((row) => row['id']), [all]);
      final byAi = await service().feed(viewerAccountId: 'ai_a');
      expect(rowsOf(byAi.value).map((row) => row['id']), [all]);
      expect(byA.value['hasMore'], isFalse);
    });

    test('either-direction block excludes friends and all moments', () async {
      await befriend('a', 'b');
      await publish('a', 'friends');
      await publish('a', 'all');
      await block('a', 'b');
      expect(
        rowsOf((await service().feed(viewerAccountId: 'b')).value),
        isEmpty,
      );
      // b blocking a (without the friendship being deleted) still hides content.
      await db.execute('DELETE FROM account_blocks');
      await block('b', 'a');
      expect(
        rowsOf((await service().feed(viewerAccountId: 'b')).value),
        isEmpty,
      );
      // The author still sees their own posts; a third account is unaffected.
      expect(
        rowsOf((await service().feed(viewerAccountId: 'a')).value),
        hasLength(2),
      );
      expect(
        rowsOf((await service().feed(viewerAccountId: 'c')).value),
        hasLength(1),
      );
    });

    test('disabled author is hidden and inactive viewer is rejected', () async {
      await publish('a', 'all');
      final disabledViewer = await service().feed(viewerAccountId: 'd');
      expect(disabledViewer.failureOrNull?.code, FailureCode.notFound);
      final aiInactive = await service().feed(viewerAccountId: 'ai_d');
      expect(aiInactive.failureOrNull?.code, FailureCode.notFound);
      final missing = await service().feed(viewerAccountId: 'ghost');
      expect(missing.failureOrNull?.code, FailureCode.notFound);
      await db.execute('UPDATE account SET disabled=1 WHERE id=?', ['a']);
      expect(
        rowsOf((await service().feed(viewerAccountId: 'b')).value),
        isEmpty,
      );
    });

    test('feed paging is newest-first with a bounded cursor', () async {
      for (var index = 0; index < 3; index++) {
        await publish('a', 'all', text: '动态$index');
      }
      final first = (await service().feed(
        viewerAccountId: 'b',
        limit: 2,
      )).value;
      expect(rowsOf(first).map((row) => row['seq']), [3, 2]);
      expect(first['hasMore'], isTrue);
      expect(first['nextAfterSeq'], 2);
      final second = (await service().feed(
        viewerAccountId: 'b',
        limit: 2,
        afterSeq: first['nextAfterSeq']! as int,
      )).value;
      expect(rowsOf(second).map((row) => row['seq']), [1]);
      expect(second['hasMore'], isFalse);
      expect(second['nextAfterSeq'], 1);
      final empty = (await service().feed(
        viewerAccountId: 'b',
        afterSeq: 1,
      )).value;
      expect(rowsOf(empty), isEmpty);
      expect(empty['nextAfterSeq'], isNull);
      for (final bad in [
        service().feed(viewerAccountId: 'b', limit: 0),
        service().feed(viewerAccountId: 'b', limit: 51),
        service().feed(viewerAccountId: 'b', afterSeq: -1),
        service().feed(viewerAccountId: 'b', topic: ''),
        service().feed(viewerAccountId: 'b', topic: 'x' * 31),
      ]) {
        expect((await bad).failureOrNull?.code, FailureCode.invalidArgument);
      }
    });

    test('topic filter applies after visibility and stays bounded', () async {
      await befriend('a', 'b');
      final travel = await publish('a', 'friends', topics: ['旅行']);
      final selfTravel = await publish('a', 'self', topics: ['旅行']);
      final food = await publish('a', 'all', topics: ['美食']);
      final byB = (await service().feed(
        viewerAccountId: 'b',
        topic: '旅行',
      )).value;
      expect(rowsOf(byB).map((row) => row['id']), [travel]);
      final byA = (await service().feed(
        viewerAccountId: 'a',
        topic: '旅行',
      )).value;
      expect(rowsOf(byA).map((row) => row['id']), [selfTravel, travel]);
      expect(
        rowsOf(
          (await service().feed(viewerAccountId: 'b', topic: '美食')).value,
        ).map((row) => row['id']),
        [food],
      );
      expect(
        rowsOf(
          (await service().feed(viewerAccountId: 'b', topic: '不存在')).value,
        ),
        isEmpty,
      );
    });
  });

  group('likes and comments', () {
    test('likes inherit visibility and are idempotent', () async {
      await befriend('a', 'b');
      final id = await publish('a', 'friends');
      final cDenied = await service().like(actorAccountId: 'c', momentId: id);
      expect(cDenied.failureOrNull?.code, FailureCode.notFound);
      final first = await service().like(actorAccountId: 'b', momentId: id);
      expect(first.value, {'liked': true, 'duplicate': false, 'likeCount': 1});
      final again = await service().like(actorAccountId: 'b', momentId: id);
      expect(again.value, {'liked': true, 'duplicate': true, 'likeCount': 1});
      final feed = (await service().feed(viewerAccountId: 'b')).value;
      expect(rowsOf(feed).single['likeCount'], 1);
      expect(rowsOf(feed).single['likedByMe'], isTrue);
      final removed = await service().unlike(actorAccountId: 'b', momentId: id);
      expect(removed.value, {'liked': false, 'removed': true, 'likeCount': 0});
      final repeated = await service().unlike(
        actorAccountId: 'b',
        momentId: id,
      );
      expect(repeated.value, {
        'liked': false,
        'removed': false,
        'likeCount': 0,
      });
      expect(
        (await service().like(
          actorAccountId: 'ai_a',
          momentId: id,
        )).failureOrNull?.code,
        FailureCode.forbidden,
      );
      final blocked = await publish('a', 'all');
      await block('b', 'a');
      expect(
        (await service().like(
          actorAccountId: 'b',
          momentId: blocked,
        )).failureOrNull?.code,
        FailureCode.notFound,
      );
    });

    test(
      'comments inherit visibility; only the comment author may delete',
      () async {
        final id = await publish('a', 'all');
        final cComment = await service().addComment(
          actorAccountId: 'c',
          momentId: id,
          text: 'c 的评论',
        );
        expect(cComment.isOk, isTrue);
        expect(cComment.value['authorId'], 'c');
        expect(cComment.value['text'], 'c 的评论');
        expect(cComment.value['commentCount'], 1);
        clock.advance(const Duration(minutes: 1));
        final bComment = await service().addComment(
          actorAccountId: 'b',
          momentId: id,
          text: 'b 的评论',
        );
        expect(bComment.value['commentCount'], 2);
        final listed = await service().listComments(
          actorAccountId: 'b',
          momentId: id,
        );
        final comments = [
          for (final row in listed.value['comments']! as List)
            (row as Map).cast<String, Object?>(),
        ];
        expect(comments.map((row) => row['text']), ['c 的评论', 'b 的评论']);
        expect(comments.first['authorName'], 'C');
        // A cannot delete another author's comment even though it owns the post.
        expect(
          (await service().deleteComment(
            actorAccountId: 'b',
            momentId: id,
            commentId: cComment.value['id']! as String,
          )).failureOrNull?.code,
          FailureCode.notFound,
        );
        expect(
          (await service().deleteComment(
            actorAccountId: 'a',
            momentId: id,
            commentId: cComment.value['id']! as String,
          )).failureOrNull?.code,
          FailureCode.notFound,
        );
        expect(
          (await service().deleteComment(
            actorAccountId: 'c',
            momentId: id,
            commentId: cComment.value['id']! as String,
          )).isOk,
          isTrue,
        );
        expect(
          (await service().deleteComment(
            actorAccountId: 'c',
            momentId: id,
            commentId: cComment.value['id']! as String,
          )).failureOrNull?.code,
          FailureCode.notFound,
        );
        final feed = (await service().feed(viewerAccountId: 'b')).value;
        expect(rowsOf(feed).single['commentCount'], 1);
      },
    );

    test(
      'disabled comment authors are hidden from both the count and the list',
      () async {
        final id = await publish('a', 'all');
        final cComment = await service().addComment(
          actorAccountId: 'c',
          momentId: id,
          text: 'c 的评论',
        );
        expect(cComment.value['commentCount'], 1);
        await db.execute('UPDATE account SET disabled=1 WHERE id=?', ['c']);
        final listed = await service().listComments(
          actorAccountId: 'b',
          momentId: id,
        );
        expect(listed.value['comments'], isEmpty);
        final feed = (await service().feed(viewerAccountId: 'b')).value;
        // The feed count must match the visible list, otherwise the client's
        // strict `commentCount == comments.length` parser fails permanently.
        expect(rowsOf(feed).single['commentCount'], 0);
      },
    );

    test(
      'non-friend cannot like, comment or read comments on a friends moment',
      () async {
        await befriend('a', 'b');
        final id = await publish('a', 'friends');
        expect(
          (await service().listComments(
            actorAccountId: 'c',
            momentId: id,
          )).failureOrNull?.code,
          FailureCode.notFound,
        );
        expect(
          (await service().addComment(
            actorAccountId: 'c',
            momentId: id,
            text: 'x',
          )).failureOrNull?.code,
          FailureCode.notFound,
        );
        final blockedComment = await publish('a', 'self');
        expect(
          (await service().addComment(
            actorAccountId: 'b',
            momentId: blockedComment,
            text: 'x',
          )).failureOrNull?.code,
          FailureCode.notFound,
        );
        for (final bad in [
          service().addComment(actorAccountId: 'b', momentId: id, text: ''),
          service().addComment(
            actorAccountId: 'b',
            momentId: id,
            text: 'x' * 501,
          ),
          service().addComment(
            actorAccountId: 'b',
            momentId: 'bad!id',
            text: 'x',
          ),
          service().listComments(actorAccountId: 'b', momentId: 'missing'),
        ]) {
          expect((await bad).isErr, isTrue);
        }
        expect(
          (await service().addComment(
            actorAccountId: 'b',
            momentId: id,
            text: 'x' * 500,
          )).isOk,
          isTrue,
        );
      },
    );
  });

  group('deletion and sequence', () {
    test('only the author may delete; dependent rows cascade', () async {
      final id = await publish('a', 'all', topics: ['旅行']);
      await service().like(actorAccountId: 'b', momentId: id);
      await service().addComment(actorAccountId: 'b', momentId: id, text: '评论');
      expect(
        (await service().deleteMoment(
          actorAccountId: 'b',
          momentId: id,
        )).failureOrNull?.code,
        FailureCode.notFound,
      );
      expect(
        (await service().deleteMoment(actorAccountId: 'a', momentId: id)).isOk,
        isTrue,
      );
      expect(await db.query('SELECT * FROM moments'), isEmpty);
      expect(await db.query('SELECT * FROM moment_topics'), isEmpty);
      expect(await db.query('SELECT * FROM moment_likes'), isEmpty);
      expect(await db.query('SELECT * FROM moment_comments'), isEmpty);
      expect(
        (await service().deleteMoment(
          actorAccountId: 'a',
          momentId: id,
        )).failureOrNull?.code,
        FailureCode.notFound,
      );
      final audit = await db.query('SELECT action FROM audit_log ORDER BY id');
      expect(audit.map((row) => row['action']), contains('moment.delete'));
    });

    test('seq keeps increasing after deletion and never repeats', () async {
      final first = await publish('a', 'all');
      final second = await publish('a', 'all');
      final third = await publish('a', 'all');
      await service().deleteMoment(actorAccountId: 'a', momentId: second);
      final fourth = await publish('a', 'all');
      final feed = (await service().feed(viewerAccountId: 'b')).value;
      expect(rowsOf(feed).map((row) => row['id']), [fourth, third, first]);
      expect(rowsOf(feed).map((row) => row['seq']), [4, 3, 1]);
      final stored = await db.query('SELECT seq FROM moments ORDER BY seq');
      expect(stored.map((row) => row['seq']), [1, 3, 4]);
    });
  });

  group('storage boundaries', () {
    test('database stores no plaintext body or topic', () async {
      const body = '这是一段不该出现在库里的秘密正文';
      const commentText = '这是不该出现在库里的评论';
      const topic = '秘密话题';
      final id = await publish('a', 'all', text: body, topics: [topic]);
      await service().addComment(
        actorAccountId: 'b',
        momentId: id,
        text: commentText,
      );
      final moments = await db.query('SELECT body FROM moments');
      final comments = await db.query('SELECT body FROM moment_comments');
      final topics = await db.query('SELECT topic FROM moment_topics');
      final raw = jsonEncode([...moments, ...comments, ...topics]);
      for (final secret in [body, commentText, topic]) {
        expect(raw, isNot(contains(secret)));
      }
      for (final row in moments) {
        expect(row['body'], startsWith('v1:'));
      }
      for (final row in comments) {
        expect(row['body'], startsWith('v1:'));
      }
    });

    test(
      'tampered ciphertext fails closed instead of exposing partial data',
      () async {
        final id = await publish('a', 'all', text: '正常正文');
        await db.execute('UPDATE moments SET body=? WHERE id=?', [
          cipher.encrypt('替换的正文', aad: 'moments:body:attacker:$id'),
          id,
        ]);
        final feed = await service().feed(viewerAccountId: 'b');
        expect(feed.failureOrNull?.code, FailureCode.internal);
        expect(feed.failureOrNull!.message, isNot(contains('正文')));
      },
    );

    test('audit rows contain actions and ids but no content', () async {
      const body = '审计不得出现的正文';
      const commentText = '审计不得出现的评论';
      final id = await publish('a', 'friends', text: body);
      await service().like(actorAccountId: 'a', momentId: id);
      final comment = await service().addComment(
        actorAccountId: 'a',
        momentId: id,
        text: commentText,
      );
      await service().deleteComment(
        actorAccountId: 'a',
        momentId: id,
        commentId: comment.value['id']! as String,
      );
      await service().deleteMoment(actorAccountId: 'a', momentId: id);
      final audit = await db.query('SELECT * FROM audit_log ORDER BY id');
      expect(audit.map((row) => row['action']), [
        'moment.publish',
        'moment.like',
        'moment.comment.add',
        'moment.comment.delete',
        'moment.delete',
      ]);
      expect(audit.first['actor_id'], 'a');
      expect(audit.first['target_kind'], 'moment');
      expect(audit.first['target_id'], id);
      final encoded = jsonEncode(audit);
      for (final secret in [body, commentText]) {
        expect(encoded, isNot(contains(secret)));
      }
      expect(jsonDecode(audit.first['meta']! as String), {
        'visibility': 'friends',
      });
    });
  });
}
