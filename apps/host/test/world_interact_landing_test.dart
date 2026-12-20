/// R3/W5 合法落点/站点推导与复验（稳定 reason；安全点 foyer (10.5,-6)）。
library;

import 'package:jingyu_host/src/world/interact_landing.dart';
import 'package:jingyu_host/src/world/interactable_catalog.dart';
import 'package:jingyu_host/src/world/interior_manifest.dart';
import 'package:test/test.dart';

void main() {
  final manifest = InteriorManifest.canonical;
  final catalog = InteractableCatalog(manifest: manifest);
  final landing = InteractLanding(manifest: manifest);

  List<InteractPose> defaultPoses() => [
    for (final object in catalog.objects)
      if (!object.isLight)
        InteractPose(
          objectId: object.objectId,
          kind: object.kind,
          roomId: object.roomId,
          state: object.defaultState,
          x: object.x,
          z: object.z,
          halfW: object.halfW,
          halfD: object.halfD,
          isMovable: object.isMovable,
          isSeat: object.isSeat,
        ),
  ];

  test('安全点 foyer 房间锚点 (10.5,-6.0) 合法；entry 锚点 (11.9,-7) 在门洞占用区', () {
    final foyer = manifest.anchors.rooms['foyer']!;
    expect(foyer.x, closeTo(10.5, 1e-9));
    expect(foyer.z, closeTo(-6.0, 1e-9));
    expect(
      landing.validateStandPoint(
        roomId: 'foyer',
        x: foyer.x,
        z: foyer.z,
        dynamicPoses: defaultPoses(),
      ),
      isNull,
      reason: 'foyer 锚点必须可落位',
    );
    // entry 锚点落在入户门 0.75m 延迟关门占用区内 → door_zone_blocked。
    expect(
      landing.validateStandPoint(
        roomId: 'foyer',
        x: manifest.entryAnchor.x,
        z: manifest.entryAnchor.z,
        dynamicPoses: defaultPoses(),
      ),
      'door_zone_blocked',
    );
  });

  test('out_of_room：贴墙 0.3m 内或越界；门洞占用区 door_zone_blocked', () {
    // ldk 房间 x[-12.5,2.5] z[-8,1]；贴西墙 0.1m。
    expect(
      landing.validateStandPoint(roomId: 'ldk', x: -12.4, z: -4),
      'out_of_room',
    );
    expect(
      landing.validateStandPoint(roomId: 'ldk', x: 0.0, z: -20),
      'out_of_room',
    );
    // ldk_corridor 门洞：hinge (0.05,1) dir (1,0) width 0.9 → 占用区包含 (0.5, 0.5)。
    expect(
      landing.validateStandPoint(roomId: 'ldk', x: 0.5, z: 0.5),
      'door_zone_blocked',
    );
    // 合法开阔点。
    expect(
      landing.validateStandPoint(
        roomId: 'ldk',
        x: -8.0,
        z: -6.0,
        dynamicPoses: defaultPoses(),
      ),
      isNull,
    );
  });

  test('furniture_collision：不可搬家具 AABB 外扩 0.3m 相交（TVConsole 在 ldk）', () {
    // TVConsole x[1.96,2.48] z[-3.22,-0.78]：点 (1.7,-2.0) 在外扩盒内且不在门洞区。
    expect(
      landing.validateStandPoint(roomId: 'ldk', x: 1.7, z: -2.0),
      'furniture_collision',
    );
    // 开阔合法点（无家具/门洞）通过。
    expect(
      landing.validateStandPoint(
        roomId: 'ldk',
        x: 0.9,
        z: -4.5,
        dynamicPoses: defaultPoses(),
      ),
      isNull,
    );
  });

  test('object_overlap：在地可搬物 AABB 外扩 0.3m 相交；忽略自身；held 不计入', () {
    final poses = defaultPoses();
    final chair = catalog.lookup('furn:LivingArmchair')!;
    // 不忽略自己 → 落在自己外扩盒内 = object_overlap。
    expect(
      landing.validateStandPoint(
        roomId: 'ldk',
        x: chair.x,
        z: chair.z,
        dynamicPoses: poses,
      ),
      'object_overlap',
    );
    // 忽略自身 → 通过（该点无其它家具/物件/门洞）。
    expect(
      landing.validateStandPoint(
        roomId: 'ldk',
        x: chair.x,
        z: chair.z,
        ignoreObjectId: chair.objectId,
        dynamicPoses: poses,
      ),
      isNull,
    );
    // held 物件不在地面碰撞集：LivingArmchair held 后不再阻挡同一位置。
    final held = [
      for (final p in poses)
        if (p.objectId == chair.objectId)
          InteractPose(
            objectId: p.objectId,
            kind: p.kind,
            roomId: p.roomId,
            state: 'held',
            x: p.x,
            z: p.z,
            halfW: p.halfW,
            halfD: p.halfD,
            isMovable: p.isMovable,
            isSeat: p.isSeat,
          )
        else
          p,
    ];
    expect(
      landing.validateStandPoint(
        roomId: 'ldk',
        x: chair.x,
        z: chair.z,
        dynamicPoses: held,
      ),
      isNull,
    );
  });

  test('item.place 落点复验顺序：out_of_room → door_zone_blocked → furniture_collision → object_overlap', () {
    final poses = defaultPoses();
    final plant = catalog.lookup('furn:PlantTea')!;
    String? check(double x, double z) => landing.validatePlacement(
      roomId: 'ldk',
      x: x,
      z: z,
      halfW: plant.halfW,
      halfD: plant.halfD,
      objectId: plant.objectId,
      dynamicPoses: poses,
    );
    // 开阔合法点。
    expect(check(-8.0, -6.0), isNull);
    // 贴墙（中心距墙 <0.3）。
    expect(check(-12.4, -6.0), 'out_of_room');
    // 门洞占用区。
    expect(check(0.5, 0.5), 'door_zone_blocked');
    // 撞不可搬家具（Sideboard；用小占地保证在房间 0.3m 余量内）。
    expect(
      landing.validatePlacement(
        roomId: 'ldk',
        x: -5.0,
        z: 0.68,
        halfW: 0.1,
        halfD: 0.1,
        objectId: 'furn:Test',
        dynamicPoses: poses,
      ),
      'furniture_collision',
    );
    // 撞其它在地可搬物：CoffeeTable 中心 (-0.5,-2.0)。
    expect(check(-0.5, -2.0), 'object_overlap');
    // 忽略自身（把 LivingArmchair 当作待放对象）后可放。
    final table = catalog.lookup('furn:LivingArmchair')!;
    expect(
      landing.validatePlacement(
        roomId: 'ldk',
        x: table.x,
        z: table.z,
        halfW: table.halfW,
        halfD: table.halfD,
        objectId: table.objectId,
        dynamicPoses: poses,
      ),
      isNull,
    );
  });

  test('deriveStandPoint：确定性、合法、不在家具/物件/门洞/墙内；被围死返回 null', () {
    final poses = defaultPoses();
    final chair = catalog.lookup('furn:LivingArmchair')!;
    final pose = poses.firstWhere((p) => p.objectId == chair.objectId);
    final first = landing.deriveStandPoint(
      object: chair,
      pose: pose,
      roomId: 'ldk',
      dynamicPoses: poses,
    );
    expect(first, isNotNull);
    final second = landing.deriveStandPoint(
      object: chair,
      pose: pose,
      roomId: 'ldk',
      dynamicPoses: poses,
    );
    expect(second, first);
    expect(
      landing.validateStandPoint(
        roomId: 'ldk',
        x: first!.x,
        z: first.z,
        ignoreObjectId: chair.objectId,
        dynamicPoses: poses,
      ),
      isNull,
    );
    // 把房间塞满一片在地物件（巨大占地覆盖整个房间）→ 无合法站点。
    final blocked = [
      for (final p in poses)
        if (p.objectId != chair.objectId)
          InteractPose(
            objectId: p.objectId,
            kind: p.kind,
            roomId: p.roomId,
            state: p.state,
            x: p.x,
            z: p.z,
            halfW: p.halfW,
            halfD: p.halfD,
            isMovable: p.isMovable,
            isSeat: p.isSeat,
          ),
      InteractPose(
        objectId: 'furn:Blocker',
        kind: 'item',
        roomId: 'ldk',
        state: 'placed',
        x: -5.0,
        z: -4.0,
        yaw: 0,
        halfW: 12.0,
        halfD: 12.0,
        isMovable: true,
        isSeat: false,
      ),
    ];
    expect(
      landing.deriveStandPoint(
        object: chair,
        pose: pose,
        roomId: 'ldk',
        dynamicPoses: blocked,
      ),
      isNull,
    );
  });
}
