/// R3/W5 400㎡ 默认房间：无保存行空间按需返回 canonical manifest 布局
/// （12 房、format=2、version=1、manifestVersion/sha，面积 400）；PUT
/// expectedVersion 以默认版本为基线；legacy 已保存布局不改写；W4 默认布局可用。
library;

import 'dart:io';

import 'package:jingyu_host/src/world/action_service.dart';
import 'package:jingyu_host/src/world/default_layout.dart';
import 'package:jingyu_host/src/world/interior_manifest.dart';
import 'package:jingyu_host/src/world/layout_store.dart';
import 'package:jingyu_host/src/world/presence.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:test/test.dart';

import 'world_interact_test_support.dart';

const _owner = ownerPhone;

Map<String, Object?> _manifestBody(int expectedVersion) {
  final manifest = InteriorManifest.canonical;
  return {
    'expectedVersion': expectedVersion,
    'style': 'modern',
    'format': 2,
    'manifestVersion': manifest.version,
    'manifestSha256': manifest.sha256Hex,
    'rooms': [
      for (final id in manifest.roomIds.reversed)
        {
          'roomId': id,
          'name': 'client_$id',
          'furniture': const <Object?>[],
          'bounds': const {'minX': -1, 'maxX': 1, 'minZ': -1, 'maxZ': 1},
        },
    ],
  };
}

void main() {
  late Directory dir;
  late InteractSqliteWorld w;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('w5-default-layout-');
    w = await InteractSqliteWorld.open('${dir.path}/host.sqlite');
    await w.place('owner_b', 'owner_b', 'owner_b', 10.5, -6.0, cellId: 'foyer');
  });

  tearDown(() async {
    await w.close();
    await dir.delete(recursive: true);
  });

  test('GET 无保存行 → 12 房 manifest-backed 默认布局（version=1，400㎡）', () async {
    final response = await w.call(
      'GET',
      '/api/v1/world/spaces/owner_b/layout',
      principal: _owner,
    );
    expect(response.status, 200, reason: '${response.json}');
    final json = response.json! as Map<String, Object?>;
    final manifest = InteriorManifest.canonical;
    expect(json['version'], 1);
    expect(json['format'], 2);
    expect(json['manifestVersion'], manifest.version);
    expect(json['manifestSha256'], manifest.sha256Hex);
    final rooms = json['rooms']! as List<Object?>;
    expect(rooms, hasLength(12));
    var area = 0.0;
    for (final room in rooms.cast<Map<String, Object?>>()) {
      final bounds = room['bounds']! as Map<String, Object?>;
      final minX = (bounds['minX']! as num).toDouble();
      final maxX = (bounds['maxX']! as num).toDouble();
      final minZ = (bounds['minZ']! as num).toDouble();
      final maxZ = (bounds['maxZ']! as num).toDouble();
      area += (maxX - minX) * (maxZ - minZ);
    }
    expect(area, closeTo(400.0, 1e-6));
    // 默认布局未被写库。
    final rows = await w.db.query('SELECT COUNT(*) AS c FROM world_space_layouts');
    expect(rows.single['c'], 0);
    // 未知空间仍是 404（不泄露存在性）。
    final unknown = await w.call(
      'GET',
      '/api/v1/world/spaces/nope/layout',
      principal: _owner,
    );
    expect(unknown.status, 404);
  });

  test('PUT 以默认版本为基线：expectedVersion=1 成功产出 version=2；旧基线 409；不破坏 legacy 首次保存', () async {
    final saved = await w.call(
      'PUT',
      '/api/v1/world/spaces/owner_b/layout',
      principal: _owner,
      body: _manifestBody(1),
    );
    expect(saved.status, 200, reason: '${saved.json}');
    final savedJson = saved.json! as Map<String, Object?>;
    expect(savedJson['version'], 2);
    expect(savedJson['format'], 2);
    final stale = await w.call(
      'PUT',
      '/api/v1/world/spaces/owner_b/layout',
      principal: _owner,
      body: _manifestBody(1),
    );
    expect(stale.status, 409);
    final next = await w.call(
      'PUT',
      '/api/v1/world/spaces/owner_b/layout',
      principal: _owner,
      body: _manifestBody(2),
    );
    expect(next.status, 200);
    expect((next.json! as Map<String, Object?>)['version'], 3);

    // legacy 首次保存（expectedVersion=0）保持旧行为 version=1，且 GET 返回该 legacy。
    await w.place('owner_d', 'owner_d', 'owner_d', 0, 0);
    const legacyBody = <String, Object?>{
      'expectedVersion': 0,
      'style': 'seaside',
      'rooms': [
        {'roomId': 'living', 'name': '客厅', 'furniture': <Object?>[]},
      ],
    };
    final legacy = await w.call(
      'PUT',
      '/api/v1/world/spaces/owner_d/layout',
      principal: const Principal(accountId: 'owner_d', deviceId: 'd1'),
      body: legacyBody,
    );
    expect(legacy.status, 200);
    expect((legacy.json! as Map<String, Object?>)['version'], 1);
    expect((legacy.json! as Map<String, Object?>)['format'], 1);
    final read = await w.call(
      'GET',
      '/api/v1/world/spaces/owner_d/layout',
      principal: _owner,
    );
    expect(read.status, 200);
    expect((read.json! as Map<String, Object?>)['format'], 1);
    expect((read.json! as Map<String, Object?>)['version'], 1);
  });

  test('enterHome 无保存行：返回默认布局 + objects/layoutVersion/generation additive', () async {
    final entered = await w.enter(_owner, 'owner_b');
    expect(entered.status, 200, reason: '${entered.json}');
    final json = entered.json! as Map<String, Object?>;
    expect((json['layout']! as Map<String, Object?>)['format'], 2);
    expect((json['layout']! as Map<String, Object?>)['version'], 1);
    expect(json['layoutVersion'], 1);
    expect(json['generation'], 0);
    final safePoint = json['safePoint']! as Map<String, Object?>;
    expect(safePoint['x'], closeTo(10.5, 1e-9));
    expect(safePoint['z'], closeTo(-6.0, 1e-9));
    expect(safePoint['roomId'], 'foyer');
    final objects = json['objects']! as List<Object?>;
    expect(objects, isNotEmpty);
    expect(objects.length, lessThanOrEqualTo(96));
    final chair = objects.cast<Map<String, Object?>>().firstWhere(
      (o) => o['objectId'] == 'furn:LivingArmchair',
    );
    expect(chair['kind'], 'seat');
    expect(chair['state'], 'available');
  });

  test('DefaultingSpaceLayoutStore：虚拟默认 v1；save(1)→v2；W4 动作服务在默认布局上可提交', () async {
    final wrapped = DefaultingSpaceLayoutStore(
      inner: InMemorySpaceLayoutStore(clock: w.clock),
      clock: w.clock,
    );
    final got = await wrapped.get('owner_b');
    expect(got.isOk, isTrue);
    expect(got.value.version, 1);
    expect(got.value.format, SpaceLayoutFormat.manifest);
    expect(got.value.rooms, hasLength(12));

    // W4 动作服务在默认布局（无保存行）上可解析房间并提交 reading 意向。
    final actions = WorldActionService(
      presence: w.presence,
      layouts: wrapped,
      doors: w.doors,
      clock: w.clock,
    );
    final intent = AiLifeActivityIntent(
      actionId: 'life:ai_study:reading:${w.clock.now().millisecondsSinceEpoch}',
      residentId: 'ai_study',
      ownerId: 'owner_b',
      homeSpaceId: 'owner_b',
      activity: 'reading',
      windowStart: w.clock.now().toUtc(),
      windowEnd: w.clock.now().toUtc().add(const Duration(minutes: 20)),
    );
    final submitted = await actions.submitIntent(intent);
    expect(submitted.isOk, isTrue, reason: submitted.failureOrNull?.message);

    final saved = await wrapped.save(
      spaceId: 'owner_b',
      expectedVersion: 1,
      style: RoomStyle.modern,
      rooms: [
        for (final id in InteriorManifest.canonical.roomIds)
          RoomLayout(roomId: id, name: id, furniture: const []),
      ],
      format: SpaceLayoutFormat.manifest,
      manifestVersion: InteriorManifest.canonical.version,
      manifestSha256: InteriorManifest.canonical.sha256Hex,
    );
    expect(saved.isOk, isTrue, reason: saved.failureOrNull?.message);
    expect(saved.value.version, 2);
  });
}
