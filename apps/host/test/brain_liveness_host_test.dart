import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/jingyu_host.dart';
import 'package:jingyu_host/src/ai/life/life_engine.dart';



import 'package:jingyu_host/src/models/model_runtime.dart';
import 'package:jingyu_host/src/storage/database.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

/// Real default host assembly: brain/life modules, real migrations, real routes
/// and canonical auth. No model worker, no provider call, no sound output.
void main() {
  late Directory directory;
  late Host host;
  late Database db;
  final clock = FakeClock(DateTime.utc(2026, 11, 29, 4));
  const owner = 'owner';
  const other = 'other';
  const aiAccount = 'ai-account';
  const profile = 'ai-profile-life';
  final ownerToken = List<String>.filled(22, 'a').join();
  final otherToken = List<String>.filled(22, 'b').join();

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

  String lifePath() =>
      Routes.aiLife.replaceFirst('{aiId}', profile);
  String livenessPath() =>
      Routes.aiBrainLiveness.replaceFirst('{aiId}', profile);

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

  Future<Map<String, Object?>> initializePersona() async => json(
    await call(
      'POST',
      Routes.aiPersonaInitialize.replaceFirst('{aiId}', profile),
      body: {
        'p0': {'name': 'Synthetic AI', 'boundary': 'Respect private data'},
        'p1': {'style': 'brief and warm'},
        'p2': {'mood': 'calm'},
      },
    ),
  );

  Map<String, Object?> stateJson(Map<String, Object?> response) =>
      (response['state'] as Map).cast<String, Object?>();

  setUp(() async {
    clock.set(DateTime.utc(2026, 11, 29, 4));
    directory = await Directory.systemTemp.createTemp('brain-life-host-');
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
VALUES(?,'Synthetic AI','ai',0,0,NULL,0,0)''',
      [aiAccount],
    );
    await db.execute('INSERT INTO ai_operator(ai_id,operator_id) VALUES(?,?)', [
      aiAccount,
      owner,
    ]);
    await db.execute('INSERT INTO ai_profile(id,account_id) VALUES(?,?)', [
      profile,
      aiAccount,
    ]);
    await addDevice(owner, ownerToken);
    await addDevice(other, otherToken);
    expect(host.registry.services.maybeGet<ModelRuntime>(), isNull);
  });

  tearDown(() async {
    await host.shutdown();
    await directory.delete(recursive: true);
  });

  test('default assembly registers brain and life capabilities with migrations', () async {
    expect(host.registry.moduleNames, contains('brain'));
    expect(host.registry.moduleNames, contains('life'));
    expect(host.registry.services.get<BrainLivenessSettings>(), isNotNull);
    expect(host.registry.services.get<OwnerReplyLiveness>(), isNotNull);
    expect(host.registry.services.get<LifeService>(), isNotNull);
    expect(host.registry.services.get<LifePersonaSync>(), isNotNull);
    expect(await db.schemaVersion(), greaterThanOrEqualTo(611));
    for (final table in [
      'brain_liveness_settings',
      'life_state',
      'activity_log',
      'life_persona_sync',
    ]) {
      expect(
        await db.query(
          "SELECT name FROM sqlite_master WHERE type='table' AND name=?",
          [table],
        ),
        hasLength(1),
        reason: table,
      );
    }
  });

  test('liveness settings default on, compare-and-set and owner scope', () async {
    final initial = json(await call('GET', livenessPath()));
    expect(initial['revision'], 0);
    expect(initial['paddingEnabled'], true);
    expect(initial['pacingEnabled'], true);
    expect(initial['defaults'], true);

    final updated = json(
      await call(
        'PUT',
        livenessPath(),
        body: {
          'expectedRevision': 0,
          'paddingEnabled': false,
          'pacingEnabled': true,
        },
      ),
    );
    expect(updated['revision'], 1);
    expect(updated['paddingEnabled'], false);
    expect(updated['pacingEnabled'], true);
    expect(updated['defaults'], false);

    expect((await call('PUT', livenessPath(), body: {
      'expectedRevision': 0,
      'paddingEnabled': true,
      'pacingEnabled': true,
    })).status, 409);
    expect(
      (await call('PUT', livenessPath(), body: {
        'expectedRevision': 1,
        'paddingEnabled': 'yes',
        'pacingEnabled': true,
      })).status,
      400,
    );
    expect((await call('GET', livenessPath(), bearer: otherToken)).status, 404);
    expect(
      (await host.pipeline.handle(HostRequest(
        method: 'GET',
        path: livenessPath(),
      ))).status,
      401,
    );
    final service = host.registry.services.get<BrainLivenessSettings>();
    expect(
      (await service.effective(owner, AiId.parse(profile))).paddingEnabled,
      false,
    );
  });

  test('life route is authenticated, owner-scoped and reflects the rule heartbeat', () async {
    final before = json(await call('GET', lifePath()));
    expect(before['state'], isNull);
    expect(before['recent'], isEmpty);
    expect((before['policy'] as Map)['heartbeatSeconds'], 60);
    expect((before['policy'] as Map)['offlinePausesLife'], true);

    final service = host.registry.services.get<LifeService>();
    final first = await service.tickAll();
    expect(first.value, hasLength(1));
    expect(first.value.single.kind, LifeRecordKind.activity);

    final after = json(await call('GET', lifePath()));
    final state = stateJson(after);
    expect(LifeActivity.values.map((value) => value.name), contains(state['activity']));
    expect(LifeMood.values.map((value) => value.name), contains(state['mood']));
    expect(state['energy'], isA<int>());
    expect((state['energy'] as int), inInclusiveRange(0, 100));
    final recent = after['recent'] as List;
    expect(recent, hasLength(1));
    expect((recent.single as Map)['kind'], 'activity');

    // 60s cadence: an immediate second tick writes nothing.
    expect((await service.tickAll()).value, isEmpty);
    expect((await call('GET', lifePath(), bearer: otherToken)).status, 404);
    expect(
      (await call(
        'GET',
        Routes.aiLife.replaceFirst('{aiId}', 'bad profile'),
      )).status,
      400,
    );
  });

  test('offline gap is honest: one gap record, no invented activities', () async {
    final service = host.registry.services.get<LifeService>();
    await service.tickAll();
    final activityAt = clock.now();
    clock.set(activityAt.add(const Duration(minutes: 10)));
    final gapResult = await service.tickAll();
    expect(gapResult.value, hasLength(1));
    final gap = gapResult.value.single;
    expect(gap.kind, LifeRecordKind.gap);
    expect(gap.gapStart!.toUtc(), activityAt);
    expect(gap.state, isNull);

    final life = json(await call('GET', lifePath()));
    final recent = life['recent'] as List;
    expect(recent, hasLength(2));
    expect((recent.first as Map)['kind'], 'gap');
    expect(
      (recent.first as Map)['gapStart'],
      activityAt.toIso8601String(),
    );
    // The gap is a marker, not a fabricated activity: no state is attached.
    expect((recent.first as Map).containsKey('state'), false);
    expect((await service.tickAll()).value, isEmpty);
  });

  test('life heartbeat no longer writes persona revisions (PR-2B read-only sync)', () async {
    await initializePersona();
    final service = host.registry.services.get<LifeService>();
    final sync = host.registry.services.get<LifePersonaSync>();
    final records = await service.tickAll();
    expect(records.value, hasLength(1));

    final persona = json(
      await call(
        'GET',
        Routes.aiPersona.replaceFirst('{aiId}', profile),
      ),
    );
    final p2 = ((persona['layers'] as Map)['p2'] as Map).cast<String, Object?>();
    // PR-2B：短期动态状态只来自账本投影，绝不落到存储层人格卡。
    expect(p2['当前心情'], isNull);
    expect(p2['能量'], isNull);
    expect(p2['近期关注话题'], isNull);
    expect(p2['mood'], 'calm');
    expect(p2.keys, isNot(contains('boundary')));

    final history = json(
      await call(
        'GET',
        Routes.aiPersonaHistory.replaceFirst('{aiId}', profile),
      ),
    );
    // 只有 owner 初始化一条修订：心跳不再产生 selfIterate。
    expect(history['changes'] as List, hasLength(1));

    // 默认装配（未开 JINGYU_ORGANISM_LIFE_PROJECTION）：生活开关 off，零事件、
    // 空投影；世界快照缺失时同样不编造。
    expect(
      await sync.projectedShortTerm(ownerId: owner, aiProfileId: profile),
      isEmpty,
    );
    expect(await db.query('SELECT * FROM organism_events'), isEmpty);

    // 连续心跳也不会让人格历史增长。
    clock.advance(const Duration(seconds: 61));
    await service.tickAll();
    final again = json(
      await call(
        'GET',
        Routes.aiPersonaHistory.replaceFirst('{aiId}', profile),
      ),
    );
    expect((again['changes'] as List), hasLength(1));
  });
}
