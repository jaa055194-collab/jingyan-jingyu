/// R3/W5 交互物目录：只从 canonical manifest 派生，不伪造清单外对象/几何。
library;

import 'package:jingyu_host/src/world/interactable_catalog.dart';
import 'package:jingyu_host/src/world/interior_manifest.dart';
import 'package:test/test.dart';

void main() {
  final manifest = InteriorManifest.canonical;
  final catalog = InteractableCatalog(manifest: manifest);

  test('12 盏虚拟灯：light:<roomId>:ceiling，默认 on，房间与 manifest 一致', () {
    final lights = catalog.objects.where((o) => o.isLight).toList();
    expect(lights, hasLength(12));
    for (final roomId in manifest.roomIds) {
      final object = catalog.lookup('light:$roomId:ceiling');
      expect(object, isNotNull, reason: roomId);
      expect(object!.kind, 'light');
      expect(object.roomId, roomId);
      expect(object.defaultState, 'on');
      expect(object.isSeat, isFalse);
      expect(object.isMovable, isFalse);
      expect(manifest.rooms[roomId]!.contains(object.x, object.z), isTrue);
      expect(InteractableCatalog.isValidObjectId(object.objectId), isTrue);
    }
  });

  test('座椅按 asset 白名单：24 件（椅/扶手椅/躺椅/凳/脚凳），全部可搬', () {
    final seats = catalog.objects.where((o) => o.isSeat).toList();
    expect(seats, hasLength(24));
    const allowed = {
      'dining_chair_02',
      'modern_arm_chair_01',
      'mid_century_lounge_chair',
      'metal_stool_01',
      'Ottoman_01',
    };
    for (final seat in seats) {
      expect(allowed, contains(seat.asset), reason: seat.objectId);
      expect(seat.isMovable, isTrue, reason: seat.objectId);
      expect(seat.kind, 'seat');
      expect(seat.defaultState, 'available');
      expect(seat.objectId, startsWith('furn:'));
    }
    expect(catalog.lookup('furn:StudyChair'), isNotNull);
    expect(catalog.lookup('furn:StudyChair')!.isSeat, isTrue);
    expect(catalog.lookup('furn:StudyChair')!.roomId, 'study');
    expect(catalog.lookup('furn:StudyLounge')!.isSeat, isTrue);
    expect(catalog.lookup('furn:LivingArmchair')!.isSeat, isTrue);
  });

  test('可搬白名单：椅凳 + 桌 + 植物共 42 件；柜/架/抱枕/花瓶/床不可搬也不可坐', () {
    final movable = catalog.objects.where((o) => o.isMovable).toList();
    expect(movable, hasLength(42));
    for (final id in const [
      'furn:StudyDesk',
      'furn:CoffeeTable',
      'furn:TeaTable',
      'furn:PlantTea',
      'furn:PlantLivingNE',
      'furn:PlantFoyer',
    ]) {
      expect(catalog.lookup(id)?.isMovable, isTrue, reason: id);
    }
    for (final id in const [
      'furn:SofaPillows',
      'furn:Sideboard',
      'furn:SBVase',
      'furn:StudyShelf0',
      'furn:GalleryShelf0',
      'furn:MasterDresser',
      'furn:Bed2Dresser',
      'furn:MasterNS0', // 床头柜 asset=side_table_01 → 可搬桌
    ]) {
      final object = catalog.lookup(id);
      if (id == 'furn:MasterNS0') {
        expect(object, isNotNull);
        continue;
      }
      expect(object, isNull, reason: '$id 不应进入交互目录');
    }
  });

  test('对象总数 ≤96（快照上限）且全部来自 manifest 家具 + 12 灯', () {
    expect(catalog.length, lessThanOrEqualTo(96));
    expect(catalog.length, 12 + 42);
    final manifestFurniture = {for (final f in manifest.furniture) f.id};
    for (final object in catalog.objects) {
      expect(InteractableCatalog.isValidObjectId(object.objectId), isTrue);
      if (object.isLight) continue;
      expect(manifestFurniture, contains(object.furnitureId), reason: object.objectId);
      expect(manifest.rooms.containsKey(object.roomId), isTrue);
      final furniture = manifest.furniture.firstWhere((f) => f.id == object.furnitureId);
      expect(object.x, closeTo((furniture.minX + furniture.maxX) / 2, 1e-9));
      expect(object.z, closeTo((furniture.minZ + furniture.maxZ) / 2, 1e-9));
      expect(object.halfW, closeTo((furniture.maxX - furniture.minX) / 2, 1e-9));
      expect(object.halfD, closeTo((furniture.maxZ - furniture.minZ) / 2, 1e-9));
    }
  });

  test('不伪造沙发/灯具几何：SofaPillows 非座，无 sofa 对象，灯只有虚拟 12 盏', () {
    expect(
      catalog.objects.where((o) => o.objectId.toLowerCase().contains('sofa')),
      isEmpty,
    );
    expect(catalog.lookup('furn:SofaPillows'), isNull);
    expect(
      catalog.objects.where((o) => o.kind == 'light'),
      hasLength(12),
    );
    for (final object in catalog.objects) {
      if (object.kind == 'light') {
        expect(object.objectId, matches(RegExp(r'^light:[a-z0-9]+:ceiling$')));
      }
    }
  });

  test('对象 id 校验：ASCII 1..64；坏字符/空/超长拒绝', () {
    expect(InteractableCatalog.isValidObjectId('furn:StudyChair'), isTrue);
    expect(InteractableCatalog.isValidObjectId('light:foyer:ceiling'), isTrue);
    expect(InteractableCatalog.isValidObjectId(''), isFalse);
    expect(InteractableCatalog.isValidObjectId('bad id'), isFalse);
    expect(InteractableCatalog.isValidObjectId('a' * 65), isFalse);
    expect(InteractableCatalog.isValidObjectId('中文'), isFalse);
    expect(catalog.lookup('furn:NotExists'), isNull);
  });
}
