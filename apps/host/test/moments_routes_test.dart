import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/jingyu_host.dart';
import 'package:jingyu_host/src/storage/database.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

/// Boots the real default host assembly (defaultModules + every migration) and
/// exercises the moments routes over a real loopback HTTP listener.
class _Host {
  _Host(this.host, this.server, this.serving);

  final Host host;
  final HttpServer server;
  final Future<void> serving;

  static Future<_Host> boot(
    HostConfig config,
    Clock clock, {
    List<HostModule>? modules,
  }) async {
    final host = await buildHost(
      config: config,
      clock: clock,
      modules: modules,
    );
    try {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      return _Host(host, server, serve(server, host.pipeline));
    } catch (_) {
      await host.shutdown();
      rethrow;
    }
  }

  Future<(int, Object?)> call(
    String method,
    String path, {
    Object? body,
    String? bearer,
    bool authenticated = true,
    String? rawQuery,
  }) async {
    final client = HttpClient()..findProxy = ((_) => 'DIRECT');
    try {
      final uri = Uri.parse(
        'http://127.0.0.1:${server.port}$path${rawQuery == null ? '' : '?$rawQuery'}',
      );
      final request = await client.openUrl(method, uri);
      request.followRedirects = false;
      if (authenticated && bearer != null) {
        request.headers.set('authorization', 'Bearer $bearer');
      }
      if (body != null) {
        request.headers.contentType = ContentType.json;
        request.add(utf8.encode(jsonEncode(body)));
      }
      final response = await request.close();
      final text = await utf8.decoder.bind(response).join();
      Object? decoded;
      if (text.isNotEmpty) {
        try {
          decoded = jsonDecode(text);
        } on FormatException {
          decoded = text;
        }
      }
      return (response.statusCode, decoded);
    } finally {
      client.close(force: true);
    }
  }

  Future<void> close() async {
    try {
      await server.close(force: true);
      await serving;
    } finally {
      final errors = await host.shutdown();
      expect(errors, isEmpty, reason: 'host shutdown');
    }
  }
}

void main() {
  late Directory directory;
  late _Host listener;
  late Database db;
  late FakeClock clock;
  late Map<String, String> tokens;
  const password = 'unused-seed-password';

  Future<(int, Object?)> call(
    String method,
    String route, {
    Object? body,
    String actor = 'a',
    bool authenticated = true,
    Map<String, String> params = const {},
    String? rawQuery,
  }) {
    var filled = route;
    params.forEach((key, value) {
      filled = filled.replaceFirst('{$key}', value);
    });
    return listener.call(
      method,
      filled,
      body: body,
      authenticated: authenticated,
      bearer: authenticated ? tokens[actor] : null,
      rawQuery: rawQuery,
    );
  }

  Future<Map<String, Object?>> publish(
    String actor,
    String text, {
    String visibility = 'all',
    List<String> topics = const [],
  }) async {
    final body = <String, Object?>{
      'text': text,
      'visibility': visibility,
      if (topics.isNotEmpty) 'topics': topics,
    };
    final (status, json) = await call(
      'POST',
      Routes.moments,
      actor: actor,
      body: body,
    );
    expect(status, 200, reason: '$json');
    return (json! as Map).cast<String, Object?>();
  }

  Future<Map<String, Object?>> feed(
    String actor, {
    String query = '',
    int? expectedStatus,
  }) async {
    final (status, json) = await call(
      'GET',
      Routes.moments,
      actor: actor,
      rawQuery: query,
    );
    if (expectedStatus != null) {
      expect(status, expectedStatus);
      return <String, Object?>{};
    }
    expect(status, 200, reason: '$json');
    return (json! as Map).cast<String, Object?>();
  }

  List<Map<String, Object?>> moments(Map<String, Object?> payload) => [
    for (final row in payload['moments']! as List)
      (row as Map).cast<String, Object?>(),
  ];

  Future<void> seed(
    String id, {
    String kind = 'human',
    String? operator,
  }) async {
    final token = tokens[id]!;
    String digest(String value) =>
        sha256.convert(utf8.encode(value)).toString();
    final now = clock.now().millisecondsSinceEpoch;
    await db.transaction((tx) async {
      await tx.execute(
        'INSERT INTO account '
        '(id,display_name,kind,is_admin,disabled,password_hash,failed_passwords,locked_until) '
        'VALUES (?,?,?,0,0,?,0,0)',
        [id, id.toUpperCase(), kind, kind == 'ai' ? null : password],
      );
      if (operator != null) {
        await tx.execute(
          'INSERT INTO ai_operator(ai_id,operator_id) VALUES (?,?)',
          [id, operator],
        );
      }
      await tx.execute(
        'INSERT INTO device '
        '(id,account_id,device_name,access_hash,access_expires,last_used_at) '
        'VALUES (?,?,?,?,?,?)',
        ['$id-device', id, '$id device', digest(token), now + 3600000, now],
      );
      await tx.execute(
        'INSERT INTO refresh_token(device_id,token_hash,expires_at) VALUES (?,?,?)',
        ['$id-device', digest('refresh-$token'), now + 86400000],
      );
    });
  }

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('moments-routes-');
    // The accounts domain requires exactly 22-character opaque bearer tokens.
    String token(String name) {
      final digest = sha256.convert(
        utf8.encode('$name-${Random.secure().nextInt(1 << 31)}'),
      );
      return base64UrlEncode(digest.bytes).substring(0, 22);
    }

    tokens = {
      for (final name in ['a', 'b', 'c', 'ai']) name: token(name),
    };
    clock = FakeClock(DateTime.utc(2026, 11, 20, 8));
    final config = HostConfig(dataDir: directory.path);
    final modules = defaultModules(config, clock);
    final momentsIndex = modules.indexWhere(
      (module) => module.name == 'moments',
    );
    final original = modules[momentsIndex] as MomentsModule;
    final moments = original.moments;
    modules[momentsIndex] = MomentsModule(
      moments: moments,
      accounts: original.accounts,
      imageBytes: ({required viewerAccountId, required momentId}) async {
        final visible = await moments.attachmentForViewer(
          viewerAccountId: viewerAccountId,
          momentId: momentId,
        );
        if (visible.isErr) return Err(visible.failureOrNull!);
        return Ok((
          mime: 'image/png',
          size: 3,
          sha256: 'a' * 64,
          bytes: const <int>[1, 2, 3],
        ));
      },
    );
    listener = await _Host.boot(config, clock, modules: modules);
    db = listener.host.registry.services.get<Database>();
    for (final name in ['a', 'b', 'c']) {
      await seed(name);
    }
    await seed('ai', kind: 'ai', operator: 'a');
    final pair = ['a', 'b'];
    await db.execute(
      'INSERT INTO friendships(account_low,account_high,created_at) VALUES (?,?,?)',
      [...pair, clock.now().millisecondsSinceEpoch],
    );
  });

  tearDown(() async {
    await listener.close();
    await directory.delete(recursive: true);
  });

  test(
    'anonymous and invalid bearers are rejected with 401',
    timeout: const Timeout(Duration(seconds: 90)),
    () async {
      for (final (method, route) in [
        ('GET', Routes.moments),
        ('POST', Routes.moments),
        ('DELETE', Routes.moment),
        ('POST', Routes.momentLikes),
        ('DELETE', Routes.momentLikes),
        ('GET', Routes.momentComments),
        ('GET', Routes.momentAttachment),
        ('POST', Routes.momentComments),
        ('DELETE', Routes.momentComment),
      ]) {
        final filled = route
            .replaceFirst('{momentId}', 'moment')
            .replaceFirst('{commentId}', 'comment');
        final anonymous = await listener.call(
          method,
          filled,
          authenticated: false,
          body: method == 'GET' ? null : const {},
        );
        expect(anonymous.$1, 401, reason: '$method $route anonymous');
        final bad = await listener.call(
          method,
          filled,
          bearer: 'invalid-token',
          body: method == 'GET' ? null : const {},
        );
        expect(bad.$1, 401, reason: '$method $route bad bearer');
      }
    },
  );

  test('real HTTP CRUD round trip keeps visibility server-side', () async {
    final self = await publish('a', '只给自己的正文', visibility: 'self');
    final friends = await publish(
      'a',
      '好友可见的正文',
      visibility: 'friends',
      topics: ['旅行'],
    );
    final all = await publish('a', '所有人可见的正文', visibility: 'all');

    final feedC = await feed('c');
    expect(moments(feedC).map((row) => row['id']), [all['id']]);
    final encodedC = jsonEncode(feedC);
    expect(encodedC, isNot(contains('只给自己的正文')));
    expect(encodedC, isNot(contains('好友可见的正文')));
    expect(encodedC, contains('所有人可见的正文'));

    final feedB = await feed('b');
    expect(moments(feedB).map((row) => row['id']), [all['id'], friends['id']]);
    expect(jsonEncode(feedB), isNot(contains('只给自己的正文')));
    expect(jsonEncode(feedB), contains('好友可见的正文'));

    final feedA = await feed('a');
    expect(moments(feedA).map((row) => row['id']), [
      all['id'],
      friends['id'],
      self['id'],
    ]);
    final first = moments(feedA).first;
    expect(first['authorId'], 'a');
    expect(first['authorName'], 'A');
    expect(first['likeCount'], 0);
    expect(first['commentCount'], 0);
    expect(first['likedByMe'], isFalse);
    expect(first['attachmentId'], isNull);
    expect(first['generated'], isFalse);
    expect(first['generatedLabel'], isNull);
    expect(DateTime.parse(first['createdAt']! as String).isUtc, isTrue);

    // Like/unlike is idempotent and returns the fresh count.
    final liked = await call(
      'POST',
      Routes.momentLikes,
      actor: 'b',
      params: {'momentId': all['id']! as String},
      body: const {},
    );
    expect(liked.$1, 200, reason: '${liked.$2}');
    expect(liked.$2, {'liked': true, 'duplicate': false, 'likeCount': 1});
    final likedAgain = await call(
      'POST',
      Routes.momentLikes,
      actor: 'b',
      params: {'momentId': all['id']! as String},
    );
    expect(likedAgain.$2, {'liked': true, 'duplicate': true, 'likeCount': 1});
    final unliked = await call(
      'DELETE',
      Routes.momentLikes,
      actor: 'b',
      params: {'momentId': all['id']! as String},
    );
    expect(unliked.$2, {'liked': false, 'removed': true, 'likeCount': 0});

    // Comment add/list/delete over real HTTP.
    final added = await call(
      'POST',
      Routes.momentComments,
      actor: 'b',
      params: {'momentId': all['id']! as String},
      body: {'text': '真不错'},
    );
    expect(added.$1, 200, reason: '${added.$2}');
    final comment = (added.$2! as Map).cast<String, Object?>();
    expect(comment['text'], '真不错');
    expect(comment['commentCount'], 1);
    final listed = await call(
      'GET',
      Routes.momentComments,
      actor: 'b',
      params: {'momentId': all['id']! as String},
    );
    expect(listed.$1, 200);
    final comments = [
      for (final row in (listed.$2! as Map)['comments']! as List)
        (row as Map).cast<String, Object?>(),
    ];
    expect(comments.single['text'], '真不错');
    final deletedComment = await call(
      'DELETE',
      Routes.momentComment,
      actor: 'b',
      params: {
        'momentId': all['id']! as String,
        'commentId': comment['id']! as String,
      },
    );
    expect(deletedComment.$1, 200);

    // The non-friend cannot read or add comments on the friends-only moment.
    expect(
      (await call(
        'GET',
        Routes.momentComments,
        actor: 'c',
        params: {'momentId': friends['id']! as String},
      )).$1,
      404,
    );
    expect(
      (await call(
        'POST',
        Routes.momentComments,
        actor: 'c',
        params: {'momentId': friends['id']! as String},
        body: {'text': '越权评论'},
      )).$1,
      404,
    );

    // Only the author may delete; the delete cascades and hides the moment.
    expect(
      (await call(
        'DELETE',
        Routes.moment,
        actor: 'b',
        params: {'momentId': all['id']! as String},
      )).$1,
      404,
    );
    expect(
      (await call(
        'DELETE',
        Routes.moment,
        actor: 'a',
        params: {'momentId': all['id']! as String},
      )).$1,
      200,
    );
    expect(moments(await feed('c')), isEmpty);
    expect(
      (await call(
        'DELETE',
        Routes.moment,
        actor: 'a',
        params: {'momentId': all['id']! as String},
      )).$1,
      404,
    );

    final audit = await db.query('SELECT action FROM audit_log ORDER BY id');
    expect(audit.map((row) => row['action']), [
      'moment.publish',
      'moment.publish',
      'moment.publish',
      'moment.like',
      'moment.unlike',
      'moment.comment.add',
      'moment.comment.delete',
      'moment.delete',
    ]);
    final auditJson = jsonEncode(await db.query('SELECT * FROM audit_log'));
    for (final secret in ['只给自己的正文', '好友可见的正文', '所有人可见的正文', '真不错']) {
      expect(auditJson, isNot(contains(secret)));
    }
  });

  test(
    'generated moment attachment is authenticated, visible and uncached',
    () async {
      final published = await publish('a', '带生成配图', visibility: 'friends');
      final momentId = published['id']! as String;
      await db.execute(
        'UPDATE moments SET attachment_id=?, generation_id=?, generated=1, '
        'generated_label=? WHERE id=?',
        ['att-a', 'gen-a', '生成', momentId],
      );
      final route = Routes.momentAttachment.replaceFirst(
        '{momentId}',
        momentId,
      );
      for (final actor in ['a', 'b']) {
        final filled = await call(
          'GET',
          Routes.momentAttachment,
          actor: actor,
          params: {'momentId': momentId},
        );
        expect(filled.$1, 200, reason: '${filled.$2}');
        expect(filled.$2, {
          'mime': 'image/png',
          'size': 3,
          'sha256': 'a' * 64,
          'dataBase64': 'AQID',
        });
      }
      final direct = await listener.host.pipeline.handle(
        HostRequest(
          method: 'GET',
          path: route,
          headers: {'authorization': 'Bearer ${tokens['b']}'},
        ),
      );
      expect(direct.status, 200);
      expect(direct.headers['Cache-Control'], 'no-store');
      expect(direct.headers['X-Content-Type-Options'], 'nosniff');
      expect(
        (await call(
          'GET',
          Routes.momentAttachment,
          actor: 'c',
          params: {'momentId': momentId},
        )).$1,
        404,
      );
      await db.execute(
        'INSERT INTO account_blocks(blocker,target,created_at) VALUES(?,?,?)',
        ['b', 'a', clock.now().millisecondsSinceEpoch],
      );
      expect(
        (await call(
          'GET',
          Routes.momentAttachment,
          actor: 'b',
          params: {'momentId': momentId},
        )).$1,
        404,
      );
      expect(
        (await call(
          'GET',
          Routes.momentAttachment,
          actor: 'a',
          params: {'momentId': 'bad!id'},
        )).$1,
        400,
      );
      expect(
        (await call(
          'GET',
          Routes.momentAttachment,
          actor: 'a',
          params: {'momentId': momentId},
          rawQuery: 'unknown=1',
        )).$1,
        400,
      );
    },
  );

  test('strict query/body validation returns 400 without mutating', () async {
    final accepted = await publish('a', '合法动态');
    final momentPath = accepted['id']! as String;
    expect(
      (await call('GET', Routes.moments, actor: 'b', rawQuery: 'limit=0')).$1,
      400,
    );
    expect(
      (await call('GET', Routes.moments, actor: 'b', rawQuery: 'limit=51')).$1,
      400,
    );
    expect(
      (await call('GET', Routes.moments, actor: 'b', rawQuery: 'limit=abc')).$1,
      400,
    );
    expect(
      (await call(
        'GET',
        Routes.moments,
        actor: 'b',
        rawQuery: 'afterSeq=-1',
      )).$1,
      400,
    );
    expect(
      (await call(
        'GET',
        Routes.moments,
        actor: 'b',
        rawQuery: 'afterSeq=x',
      )).$1,
      400,
    );
    expect(
      (await call('GET', Routes.moments, actor: 'b', rawQuery: 'topic=')).$1,
      400,
    );
    expect(
      (await call(
        'GET',
        Routes.moments,
        actor: 'b',
        rawQuery: 'topic=${'x' * 31}',
      )).$1,
      400,
    );
    expect(
      (await call('GET', Routes.moments, actor: 'b', rawQuery: 'unknown=1')).$1,
      400,
    );
    for (final body in [
      <String, Object?>{},
      {'text': 'x'},
      {'text': 'x', 'visibility': 'all', 'actor': 'b'},
      {'text': '', 'visibility': 'all'},
      {'text': 'x' * 2001, 'visibility': 'all'},
      {'text': 'x', 'visibility': 'public'},
      {'text': 'x', 'visibility': 'all', 'topics': 'trip'},
      {
        'text': 'x',
        'visibility': 'all',
        'topics': ['1', '2', '3', '4', '5', '6'],
      },
      {
        'text': 'x',
        'visibility': 'all',
        'topics': ['x' * 31],
      },
      {'body': 'x', 'visibility': 'all'},
      [],
      'text',
      1,
    ]) {
      final result = await call('POST', Routes.moments, actor: 'a', body: body);
      expect(result.$1, 400, reason: 'publish $body -> ${result.$1}');
    }
    for (final route in [
      ('DELETE', Routes.moment),
      ('POST', Routes.momentLikes),
      ('DELETE', Routes.momentLikes),
      ('DELETE', Routes.momentComment),
    ]) {
      final result = await call(
        route.$1,
        route.$2,
        actor: 'a',
        params: {'momentId': momentPath, 'commentId': 'comment'},
        body: {'actor': 'b'},
      );
      expect(
        result.$1,
        400,
        reason: '${route.$1} ${route.$2} body -> ${result.$1}',
      );
    }
    // The HTTP adapter does not forward GET bodies (it only parses mutating
    // methods), so the GET-body rejection is exercised one layer lower on the
    // same real pipeline.
    final getWithBody = await listener.host.pipeline.handle(
      HostRequest(
        method: 'GET',
        path: Routes.momentComments.replaceFirst('{momentId}', momentPath),
        headers: {'authorization': 'Bearer ${tokens['a']}'},
        body: {'actor': 'b'},
      ),
    );
    expect(getWithBody.status, 400);
    expect(
      (await call(
        'GET',
        Routes.momentComments,
        actor: 'b',
        params: {'momentId': 'bad!id'},
      )).$1,
      400,
    );
    expect(
      (await call(
        'POST',
        Routes.momentComments,
        actor: 'b',
        params: {'momentId': momentPath},
        body: {'text': ''},
      )).$1,
      400,
    );
    expect(
      (await call(
        'POST',
        Routes.momentComments,
        actor: 'b',
        params: {'momentId': momentPath},
        body: {'text': 'x' * 501},
      )).$1,
      400,
    );
    expect(
      (await call(
        'POST',
        Routes.momentComments,
        actor: 'b',
        params: {'momentId': momentPath},
        body: {'text': 'x', 'actor': 'b'},
      )).$1,
      400,
    );
    expect(moments(await feed('b')), hasLength(1));
    expect(
      (await call(
        'DELETE',
        Routes.moment,
        actor: 'a',
        params: {'momentId': 'missing'},
      )).$1,
      404,
    );
    final audit = await db.query('SELECT action FROM audit_log');
    expect(audit.map((row) => row['action']), ['moment.publish']);
  });

  test(
    'non-human authors are forbidden and inactive sessions get 401',
    () async {
      final forbidden = await call(
        'POST',
        Routes.moments,
        actor: 'ai',
        body: {'text': 'AI 自主发动态', 'visibility': 'all'},
      );
      expect(forbidden.$1, 403);
      expect(jsonEncode(forbidden.$2), isNot(contains('AI 自主发动态')));
      expect(await db.query('SELECT * FROM moments'), isEmpty);
      expect(await db.query('SELECT action FROM audit_log'), isEmpty);

      // Revoking the device on the accounts domain invalidates the bearer.
      final expired = await call('GET', Routes.moments, actor: 'b');
      expect(expired.$1, 200);
      await db.execute('UPDATE device SET access_expires=? WHERE id=?', [
        clock.now().millisecondsSinceEpoch - 1,
        'b-device',
      ]);
      expect((await call('GET', Routes.moments, actor: 'b')).$1, 401);
      expect(
        (await call(
          'POST',
          Routes.moments,
          actor: 'b',
          body: {'text': '过期 token', 'visibility': 'all'},
        )).$1,
        401,
      );
    },
  );

  test('blocks hide content from every route for both directions', () async {
    final id = (await publish('a', '可见动态'))['id']! as String;
    expect(
      (await call(
        'POST',
        Routes.momentLikes,
        actor: 'b',
        params: {'momentId': id},
      )).$1,
      200,
    );
    await db.execute(
      'INSERT INTO account_blocks(blocker,target,created_at) VALUES (?,?,?)',
      ['b', 'a', clock.now().millisecondsSinceEpoch],
    );
    expect(moments(await feed('b')), isEmpty);
    for (final (method, route, params, body) in [
      ('DELETE', Routes.moment, {'momentId': id}, null),
      ('POST', Routes.momentLikes, {'momentId': id}, null),
      ('DELETE', Routes.momentLikes, {'momentId': id}, null),
      ('GET', Routes.momentComments, {'momentId': id}, null),
      ('POST', Routes.momentComments, {'momentId': id}, {'text': 'x'}),
    ]) {
      final result = await call(
        method,
        route,
        actor: 'b',
        params: params.cast<String, String>(),
        body: body,
      );
      expect(result.$1, 404, reason: '$method $route after block');
    }
    expect(moments(await feed('c')), hasLength(1));
    expect(jsonEncode(await feed('b')), isNot(contains('可见动态')));
  });

  test(
    'clientMomentId is optional, idempotent and strictly validated',
    () async {
      Future<(int, Object?)> publishWithKey(
        String actor,
        String text,
        Object? clientMomentId,
      ) => call(
        'POST',
        Routes.moments,
        actor: actor,
        body: {
          'text': text,
          'visibility': 'all',
          'clientMomentId': clientMomentId,
        },
      );

      // Same author + same key: one row, the duplicate echoes the stored JSON.
      final first = await publishWithKey('a', '离线发布', 'm1-aaaa');
      expect(first.$1, 200, reason: '${first.$2}');
      final again = await publishWithKey('a', '离线发布', 'm1-aaaa');
      expect(again.$1, 200, reason: '${again.$2}');
      expect((again.$2! as Map)['id'], (first.$2! as Map)['id']);
      expect((again.$2! as Map).keys, hasLength(14));

      // A different author with the same key gets its own row.
      final other = await publishWithKey('b', 'B 的离线发布', 'm1-aaaa');
      expect(other.$1, 200, reason: '${other.$2}');
      expect((other.$2! as Map)['id'], isNot((first.$2! as Map)['id']));

      // Missing or explicit null key keeps the legacy behaviour: two rows.
      final legacyA = await publishWithKey('a', '缺 key 一', null);
      final legacyB = await publishWithKey('a', '缺 key 二', null);
      expect(legacyA.$1, 200);
      expect(legacyB.$1, 200);
      expect((legacyA.$2! as Map)['id'], isNot((legacyB.$2! as Map)['id']));
      expect(await db.query('SELECT id FROM moments'), hasLength(4));
      expect(
        (await db.query(
          'SELECT action FROM audit_log',
        )).map((row) => row['action']),
        [
          'moment.publish',
          'moment.publish',
          'moment.publish',
          'moment.publish',
        ],
      );

      // Illegal or non-string keys are rejected without mutating anything.
      final before = await db.query('SELECT id FROM moments ORDER BY id');
      for (final bad in ['', 'x' * 65, 'bad!id', 'space key', 123, true]) {
        final result = await publishWithKey('a', '非法 key', bad);
        expect(result.$1, 400, reason: 'key $bad -> ${result.$1}');
      }
      expect(await db.query('SELECT id FROM moments ORDER BY id'), before);
      expect(
        (await db.query(
          'SELECT action FROM audit_log',
        )).map((row) => row['action']),
        [
          'moment.publish',
          'moment.publish',
          'moment.publish',
          'moment.publish',
        ],
      );
      // The idempotent row is a normal feed row and stays visible to its author.
      final feedA = await feed('a');
      expect(
        moments(feedA).where((row) => row['id'] == (first.$2! as Map)['id']),
        hasLength(1),
      );
    },
  );
}
