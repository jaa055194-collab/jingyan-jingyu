import 'package:jingyu_client_kit/jingyu_client_kit.dart';

import '../../net/world_api.dart';

/// Host `RoomStyle` wire value -> Chinese label (display order).
const Map<String, String> ownVillaStyleLabels = <String, String>{
  'seaside': '海边小屋',
  'forest': '森林木屋',
  'modern': '现代公寓',
  'cyber': '赛博小屋',
  'chinese_courtyard': '中式小院',
};

/// The deterministic rooms one own-villa style produces.
///
/// Pure and local: the built-in [FeiyuRoomGenerator] maps the style's brief to
/// layout data only (no network, no IO), so the same `(style, mainColor)`
/// always yields the same rooms. Both the onboarding preview and the saved
/// villa are built through this function, which is what makes "what the user
/// read" and "what was saved" the same content.
///
/// Throws a [FormatException] for a style the host does not accept or a main
/// colour that is not `#RRGGBB`, exactly as a save would.
Future<List<WorldRoomLayout>> buildOwnVillaRooms({
  required String style,
  String? mainColor,
}) async {
  final label = ownVillaStyleLabels[style];
  if (label == null) throw const FormatException('未知的别墅风格');
  final color = mainColor;
  if (color != null && !RegExp(r'^#[0-9A-Fa-f]{6}$').hasMatch(color)) {
    throw const FormatException('主色格式非法');
  }
  final generated = await const FeiyuRoomGenerator().generate(
    RoomBrief(style: label, palette: color ?? '默认', mood: '舒适'),
    const PresetRoomContext(),
  );
  final rooms = <WorldRoomLayout>[];
  for (var roomIndex = 0; roomIndex < generated.rooms.length; roomIndex++) {
    final roomName = generated.rooms[roomIndex];
    final furniture = <WorldFurniturePlacement>[];
    for (
      var itemIndex = 0;
      itemIndex < generated.furniture.length;
      itemIndex++
    ) {
      final item = generated.furniture[itemIndex];
      if (item['room'] != roomName) continue;
      furniture.add(
        WorldFurniturePlacement(
          itemId: 'preset-$itemIndex',
          assetId: 'preset:$style:$itemIndex',
          x: (item['x'] as num).toDouble(),
          y: (item['y'] as num).toDouble(),
          z: 0,
          rotation: (item['rotation'] as num).toDouble(),
        ),
      );
    }
    rooms.add(
      WorldRoomLayout(
        roomId: 'room-${roomIndex + 1}',
        name: roomName,
        furniture: List<WorldFurniturePlacement>.unmodifiable(furniture),
      ),
    );
  }
  return List<WorldRoomLayout>.unmodifiable(rooms);
}

/// A readable description of exactly [rooms], the layout [buildOwnVillaRooms]
/// returned. It is derived from the saved data only, so the same rooms always
/// read the same way.
String describeOwnVillaPreview({
  required String label,
  required String style,
  required List<WorldRoomLayout> rooms,
}) {
  final furniture = rooms.fold<int>(
    0,
    (total, room) => total + room.furniture.length,
  );
  return '$label · ${ownVillaStyleLabels[style] ?? style}\n'
      '房间 ${rooms.length} 个：${rooms.map((room) => room.name).join('、')}\n'
      '家具 $furniture 件：'
      '${rooms.map((room) => '${room.name} ${room.furniture.length} 件').join('、')}';
}

/// A minimal read-only plugin context for the pure room generator.
class PresetRoomContext implements PluginContext {
  const PresetRoomContext();

  @override
  String get pluginId => 'jingyu.world.offline';

  @override
  bool has(PluginCapability capability) => false;

  @override
  Map<String, String> get storage => const <String, String>{};

  @override
  Future<void> sendText(String conversationId, String text) async {
    throw StateError('离线别墅预设不使用插件消息');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
