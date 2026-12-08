@Timeout(Duration(minutes: 2))
library;

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/jingyu_host.dart';
import 'package:jingyu_host/src/storage/database.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:test/test.dart';

/// FR-47 persisted meme library over the real default host: layer ownership,
/// sharing/edit rules, expiry, proposal approval and the owner-reply S1 seam.
///
/// Route strings here are intentionally literal so a route rename cannot hide
/// behind the same constant used by the implementation.
void main() {
  late Directory directory;
  late Host host;
  late Database db;
  final clock = FakeClock(DateTime.utc(2026, 12, 8, 4));
  const owner = 'owner';
  const other = 'other';
  const ownerAi = 'owner-ai';
  const ownerProfile = 'owner-profile';
  const otherAi = 'other-ai';
  const otherProfile = 'other-profile';
  final ownerToken = List<String>.filled(22, 'a').join();
  final otherToken = List<String>.filled(22, 'b').join();

  const memesPath = '/api/v1/ai-profiles/$ownerProfile/memes';
  String memePath(String id) => '$memesPath/$id';
  const proposalsPath = '/api/v1/ai-profiles/$ownerProfile/meme-proposals';
  String proposalDecisionPath(String id) => '$proposalsPath/$id/decision';

  Future<HostResponse> call(
    String method,
    String path, {
    Object? body,
    String? bearer,
  }) => host.pipeline.handle(
    HostRequest(
      method: method,
      path: path,
      headers: {'authorization': 'Bearer ${bearer ?? ownerToken}'},
      body: body,
    ),
  );

  Map<String, Object?> json(HostResponse response, {int status = 200}) {
    expect(response.status, status, reason: response.encodeBody());
    return (response.json as Map).cast<String, Object?>();
  }

  Future<void> addDevice(String account, String token) async {
    final now = clock.now();
    await db.execute('INSERT INTO device VALUES(?,?,?,?,?,?)', [
      '$account-device',
      account,
      'synthetic test device',
      sha256.convert(utf8.encode(token)).toString(),
      now.add(const Duration(days: 30)).millisecondsSinceEpoch,
      now.millisecondsSinceEpoch,
    ]);
    await db.execute('INSERT INTO refresh_token VALUES(?,?,?)', [
      '$account-device',
      sha256.convert(utf8.encode('refresh-$account')).toString(),
      now.add(const Duration(days: 30)).millisecondsSinceEpoch,
    ]);
  }

  setUp(() async {
    clock.set(DateTime.utc(2026, 12, 8, 4));
    directory = await Directory.systemTemp.createTemp('meme-library-host-');
    host = await buildHost(
      config: HostConfig(dataDir: directory.path),
      clock: clock,
    );
    db = host.registry.services.get<Database>();
    for (final human in [owner, other]) {
      await db.execute(
        '''INSERT INTO account
(id,display_name,kind,is_admin,disabled,password_hash,failed_passwords,locked_until)
VALUES(?,'fixture','human',0,0,'synthetic-not-a-login-secret',0,0)''',
        [human],
      );
    }
    await db.execute(
      '''INSERT INTO account
(id,display_name,kind,is_admin,disabled,password_hash,failed_passwords,locked_until)
VALUES(?,'Owner AI','ai',0,0,NULL,0,0)''',
      [ownerAi],
    );
    await db.execute(
      '''INSERT INTO account
(id,display_name,kind,is_admin,disabled,password_hash,failed_passwords,locked_until)
VALUES(?,'Other AI','ai',0,0,NULL,0,0)''',
      [otherAi],
    );
    await db.execute('INSERT INTO ai_operator(ai_id,operator_id) VALUES(?,?)', [
      ownerAi,
      owner,
    ]);
    await db.execute('INSERT INTO ai_operator(ai_id,operator_id) VALUES(?,?)', [
      otherAi,
      other,
    ]);
    await db.execute('INSERT INTO ai_profile(id,account_id) VALUES(?,?)', [
      ownerProfile,
      ownerAi,
    ]);
    await db.execute('INSERT INTO ai_profile(id,account_id) VALUES(?,?)', [
      otherProfile,
      otherAi,
    ]);
    await addDevice(owner, ownerToken);
    await addDevice(other, otherToken);
  });

  tearDown(() async {
    await host.shutdown();
    await directory.delete(recursive: true);
  });

  List<Map<String, Object?>> items(Map<String, Object?> response) =>
      (response['items'] as List)
          .map((value) => (value as Map).cast<String, Object?>())
          .toList();

  test(
    'persistence and routes are assembled; general layer is built-in read-only',
    () async {
      expect(host.registry.moduleNames, contains('brain'));
      expect(await db.schemaVersion(), greaterThanOrEqualTo(612));
      for (final table in ['brain_memes', 'brain_meme_proposals']) {
        expect(
          await db.query(
            "SELECT name FROM sqlite_master WHERE type='table' AND name=?",
            [table],
          ),
          hasLength(1),
          reason: table,
        );
      }

      final response = await call('GET', memesPath);
      final general = items(
        json(response),
      ).where((item) => item['layer'] == 'general').toList();
      expect(general, isNotEmpty);
      expect(general.map((item) => item['source']), everyElement('builtin'));
      expect(general.map((item) => item['canEdit']), everyElement(false));
      expect(general.map((item) => item['id']), contains('general-666'));

      expect(
        (await host.pipeline.handle(
          HostRequest(method: 'GET', path: memesPath),
        )).status,
        401,
      );
      expect(
        (await call(
          'GET',
          memesPath.replaceFirst(ownerProfile, otherProfile),
          bearer: otherToken,
        )).status,
        200,
      );
      expect((await call('GET', memesPath, bearer: otherToken)).status, 404);
      expect(
        (await call('GET', '/api/v1/ai-profiles/bad%20profile/memes')).status,
        400,
      );
      expect(
        (await host.pipeline.handle(
          HostRequest(
            method: 'GET',
            path: memesPath,
            query: const {'layer': 'personal'},
            headers: {'authorization': 'Bearer $ownerToken'},
          ),
        )).status,
        400,
      );
      expect(
        (await host.pipeline.handle(
          HostRequest(
            method: 'GET',
            path: memesPath,
            headers: {
              'authorization': 'Bearer $ownerToken',
              'content-length': '2',
            },
            body: <String, Object?>{},
          ),
        )).status,
        400,
      );
    },
  );

  test(
    'user layers are persisted with explicit ownership and sharing',
    () async {
      final circle = json(
        await call(
          'POST',
          memesPath,
          body: {
            'layer': 'circle',
            'reply': '摸鱼快乐',
            'keywords': <String>['摸鱼'],
          },
        ),
      );
      final circleItem = (circle['item'] as Map).cast<String, Object?>();
      expect(circleItem['layer'], 'circle');
      expect(circleItem['source'], 'user');
      expect(circleItem['canEdit'], true);
      final circleId = circleItem['id'] as String;

      final personal = json(
        await call(
          'POST',
          memesPath,
          body: {
            'layer': 'personal',
            'reply': '我们的小暗号',
            'keywords': <String>['小暗号'],
          },
        ),
      );
      final personalItem = (personal['item'] as Map).cast<String, Object?>();
      expect(personalItem['layer'], 'personal');
      expect(personalItem['source'], 'user');
      final personalId = personalItem['id'] as String;

      final rows = await db.query(
        'SELECT id,layer,owner_id,ai_profile_id FROM brain_memes ORDER BY id',
      );
      final circleRow = rows.singleWhere((row) => row['id'] == circleId);
      final personalRow = rows.singleWhere((row) => row['id'] == personalId);
      expect(circleRow['layer'], 'circle');
      expect(circleRow['owner_id'], owner);
      expect(circleRow['ai_profile_id'], isNull);
      expect(personalRow['layer'], 'personal');
      expect(personalRow['owner_id'], owner);
      expect(personalRow['ai_profile_id'], ownerProfile);

      // Circle is shared across the host circle; personal is owner/AI isolated.
      final otherMemes = items(
        json(
          await call(
            'GET',
            '/api/v1/ai-profiles/$otherProfile/memes',
            bearer: otherToken,
          ),
        ),
      );
      expect(otherMemes.map((item) => item['id']), contains(circleId));
      expect(otherMemes.map((item) => item['id']), isNot(contains(personalId)));
      final otherCircle = otherMemes.singleWhere(
        (item) => item['id'] == circleId,
      );
      expect(otherCircle['canEdit'], false);
    },
  );

  test(
    'create/update/delete request bodies stay strict and layers explicit',
    () async {
      Future<int> status(Object? body, {String method = 'POST'}) async =>
          (await call(
            method,
            method == 'DELETE' ? memePath('missing') : memesPath,
            body: body,
          )).status;

      for (final body in [
        <String, Object?>{},
        {'layer': 'general', 'reply': '内置'},
        {'layer': 'circle'},
        {'reply': '缺少层'},
        {'layer': 'circle', 'reply': '', 'keywords': <String>[]},
        {'layer': 'circle', 'reply': '有额外字段', 'ownerId': 'forged'},
        {
          'layer': 'circle',
          'reply': 'bad regex',
          'regexTriggers': <String>['('],
        },
        {'layer': 'circle', 'reply': 'bad occasion', 'occasion': 'party'},
        {'layer': 'circle', 'reply': 'bad expiry', 'expiresAt': 'tomorrow'},
        {'layer': 'circle', 'reply': 'bad trigger type', 'keywords': '摸鱼'},
      ]) {
        expect(await status(body), 400, reason: jsonEncode(body));
      }
      expect(
        (await call('PUT', memesPath, body: {'layer': 'circle'})).status,
        404,
      );

      final created = json(
        await call(
          'POST',
          memesPath,
          body: {
            'layer': 'personal',
            'reply': '旧回复',
            'keywords': <String>['暗号'],
          },
        ),
      );
      final id = ((created['item'] as Map)['id'] as String);

      for (final body in [
        <String, Object?>{},
        {'reply': '改了', 'ownerId': 'forged'},
        {'reply': '改了', 'layer': 'circle'},
        {'reply': '改了', 'source': 'ai_approved'},
        {
          'reply': '改了',
          'regexTriggers': <String>['('],
        },
        {'reply': '改了', 'occasion': 'party'},
        {'reply': '改了', 'expiresAt': 'tomorrow'},
      ]) {
        expect((await call('PATCH', memePath(id), body: body)).status, 400);
      }

      final updated = json(
        await call(
          'PATCH',
          memePath(id),
          body: {
            'reply': '我们的新暗号',
            'keywords': <String>['新暗号'],
            'expiresAt': '2026-12-09T00:00:00.000Z',
          },
        ),
      );
      expect(((updated['item'] as Map)['reply']), '我们的新暗号');
      expect(
        ((updated['item'] as Map)['expiresAt']),
        '2026-12-09T00:00:00.000Z',
      );

      // A missing or foreign entry is 404, never a permission disclosure.
      expect(
        (await call('PATCH', memePath('missing'), body: {'reply': 'x'})).status,
        404,
      );
      expect(
        (await call(
          'PATCH',
          memePath(id).replaceFirst(ownerProfile, otherProfile),
          bearer: otherToken,
          body: {'reply': 'foreign'},
        )).status,
        404,
      );

      final deleted = json(await call('DELETE', memePath(id)));
      expect(deleted, {'deleted': true, 'id': id});
      expect(
        (await db.query('SELECT id FROM brain_memes WHERE id=?', [id])),
        isEmpty,
      );
      expect((await call('DELETE', memePath(id))).status, 404);
    },
  );

  test(
    'circle sharing does not grant edit or delete to another member',
    () async {
      final created = json(
        await call(
          'POST',
          memesPath,
          body: {
            'layer': 'circle',
            'reply': '圈内梗',
            'keywords': <String>['圈内暗号'],
          },
        ),
      );
      final id = ((created['item'] as Map)['id'] as String);

      expect(
        (await call(
          'PATCH',
          memePath(id).replaceFirst(ownerProfile, otherProfile),
          bearer: otherToken,
          body: {'reply': 'foreign edit'},
        )).status,
        404,
      );
      expect(
        (await call(
          'DELETE',
          memePath(id).replaceFirst(ownerProfile, otherProfile),
          bearer: otherToken,
        )).status,
        404,
      );
      final otherMemes = items(
        json(
          await call(
            'GET',
            '/api/v1/ai-profiles/$otherProfile/memes',
            bearer: otherToken,
          ),
        ),
      );
      expect(
        ((otherMemes.singleWhere((item) => item['id'] == id))['reply']),
        '圈内梗',
      );
    },
  );

  test(
    'expired entries disappear from the list and owner-reply S1 seam',
    () async {
      final created = json(
        await call(
          'POST',
          memesPath,
          body: {
            'layer': 'personal',
            'reply': '到期梗',
            'keywords': <String>['到期暗号'],
            'expiresAt': '2026-12-08T05:00:00.000Z',
          },
        ),
      );
      final id = ((created['item'] as Map)['id'] as String);

      final liveness = host.registry.services.get<OwnerReplyLiveness>();
      expect(
        (await liveness.memeReply(
          '到期暗号',
          owner: owner,
          ai: AiId.parse(ownerProfile),
          inGroup: false,
        ))?.text,
        '到期梗',
      );
      // The real owner-reply observer checks S1 inside its claim transaction;
      // the same lookup must use that Tx instead of issuing a nested outer
      // Database.query (which is rejected and would silently drop user memes).
      await db.transaction((tx) async {
        expect(
          (await liveness.memeReply(
            '到期暗号',
            owner: owner,
            ai: AiId.parse(ownerProfile),
            inGroup: false,
            tx: tx,
          ))?.text,
          '到期梗',
        );
      });
      expect(
        await host.registry.services.get<OwnerReplyLiveness>().memeReply(
          '到期暗号',
          owner: other,
          ai: AiId.parse(otherProfile),
          inGroup: false,
        ),
        isNull,
      );

      clock.set(DateTime.utc(2026, 12, 8, 5, 1));
      final visible = items(json(await call('GET', memesPath)));
      expect(visible.map((item) => item['id']), isNot(contains(id)));
      expect(
        await liveness.memeReply(
          '到期暗号',
          owner: owner,
          ai: AiId.parse(ownerProfile),
          inGroup: false,
        ),
        isNull,
      );
    },
  );

  test('AI proposals stay pending until the owner approves them', () async {
    final proposed = json(
      await call(
        'POST',
        proposalsPath,
        body: {
          'reply': '今晚吃鸡',
          'regexTriggers': <String>['吃鸡'],
          'reason': '我们之间可以这么玩',
        },
      ),
    );
    final proposal = (proposed['item'] as Map).cast<String, Object?>();
    expect(proposal['status'], 'pending');
    final proposalId = proposal['id'] as String;

    final listed = json(await call('GET', proposalsPath));
    expect(items(listed).single['id'], proposalId);
    // A proposal is not a usable meme.
    expect(
      items(json(await call('GET', memesPath))).map((item) => item['id']),
      isNot(contains('meme-$proposalId')),
    );

    final approved = json(
      await call(
        'POST',
        proposalDecisionPath(proposalId),
        body: {'decision': 'approve'},
      ),
    );
    final meme = (approved['meme'] as Map).cast<String, Object?>();
    expect(meme['id'], 'meme-$proposalId');
    expect(meme['layer'], 'personal');
    expect(meme['source'], 'ai_approved');
    expect(meme['canEdit'], true);
    expect(((approved['proposal'] as Map)['status']), 'approved');
    expect(
      items(json(await call('GET', memesPath))).map((item) => item['id']),
      contains('meme-$proposalId'),
    );
    expect(items(json(await call('GET', proposalsPath))), isEmpty);
    expect(
      (await host.registry.services.get<OwnerReplyLiveness>().memeReply(
        '今晚吃鸡',
        owner: owner,
        ai: AiId.parse(ownerProfile),
        inGroup: false,
      ))?.text,
      '今晚吃鸡',
    );

    expect(
      (await call(
        'POST',
        proposalDecisionPath(proposalId),
        body: {'decision': 'approve'},
      )).status,
      409,
    );
  });

  test('rejected proposals never create a meme', () async {
    final proposed = json(
      await call('POST', proposalsPath, body: {'reply': '不用这个梗'}),
    );
    final id = ((proposed['item'] as Map)['id'] as String);
    final decided = json(
      await call(
        'POST',
        proposalDecisionPath(id),
        body: {'decision': 'reject'},
      ),
    );
    expect(((decided['proposal'] as Map)['status']), 'rejected');
    expect(decided.containsKey('meme'), false);
    expect(
      items(json(await call('GET', memesPath))).map((item) => item['id']),
      isNot(contains('meme-$id')),
    );
  });

  test('proposal bodies and decisions are strict and owner-scoped', () async {
    for (final body in [
      <String, Object?>{},
      {'reply': ''},
      {'reply': 'ok', 'layer': 'general'},
      {'reply': 'ok', 'source': 'builtin'},
      {'reply': 'ok', 'reason': 3},
      {
        'reply': 'ok',
        'regexTriggers': <String>['('],
      },
      {'reply': 'ok', 'occasion': 'party'},
      {'reply': 'ok', 'expiresAt': 'tomorrow'},
    ]) {
      expect((await call('POST', proposalsPath, body: body)).status, 400);
    }
    expect((await call('GET', proposalsPath, bearer: otherToken)).status, 404);
    expect(
      (await call(
        'POST',
        proposalDecisionPath('missing'),
        body: {'decision': 'approve'},
      )).status,
      404,
    );
    // A syntactically valid decision string is checked by the service; an
    // unknown enum value is malformed input, not an existence oracle.
    expect(
      (await call(
        'POST',
        proposalDecisionPath('also-missing'),
        body: {'decision': 'maybe'},
      )).status,
      400,
    );
    expect(
      (await call(
        'POST',
        proposalDecisionPath('also-missing'),
        body: {'decision': 'approve', 'extra': true},
      )).status,
      400,
    );
  });
}
