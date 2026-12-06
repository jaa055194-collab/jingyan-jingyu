import 'package:jingyu_client_kit/jingyu_client_kit.dart';

import '../../app/shell_view_model.dart';
import '../../net/host_connection.dart';
import '../../net/world_api.dart';
import 'street3d_protocol.dart';
import 'street3d_source.dart';
import 'world_offline.dart';

export 'street3d_protocol.dart' show Street3DRole, Street3DResident;

/// Offline entry is deliberately narrower than an online visit: only the
/// signed-in account's own space can be opened, never a friend's or an AI's
/// separate villa. Online invitations remain host-authoritative elsewhere.
class OfflineHomeAccessDeniedException implements Exception {
  const OfflineHomeAccessDeniedException(this.requestedSpaceId);

  final String requestedSpaceId;

  @override
  String toString() => '离线时只能进入自己的家';
}

/// One fully local interior snapshot. All positions are frozen cache data (or
/// the existing cache layer's explicit idle fallback), never live presence.
class OfflineHomeSnapshot {
  const OfflineHomeSnapshot({
    required this.layout,
    required this.residents,
    required this.localDefault,
    required this.pendingSync,
    this.cachedAt,
    this.syncNotice,
  });

  final WorldSpaceLayout layout;
  final List<Street3DResident> residents;

  /// True for the in-memory furnished home used when this account has
  /// no cached layout. It is neither persisted nor queued for host sync.
  final bool localDefault;

  final bool pendingSync;
  final DateTime? cachedAt;
  final String? syncNotice;

  String get displayLabel => localDefault ? '本机默认自宅（未保存）' : '我的家';

  /// A self-only exterior entry for the existing street, including the same
  /// honest default label when no cached villa exists.
  Street3DSpace get streetSpace => Street3DSpace(
    layout: layout,
    slot: 0,
    label: localDefault ? displayLabel : '我的别墅',
    relation: Street3DRelation.self,
  );

  Map<String, Street3DPerson> get people => {
    selfId: const Street3DPerson('我', Street3DRole.self),
    for (final resident in residents)
      if (resident.role == Street3DRole.ownAi)
        resident.record.residentId: Street3DPerson(
          resident.label,
          Street3DRole.ownAi,
        ),
  };

  String get selfId => layout.spaceId;
}

/// Reads the existing account-scoped [ClientPersistence] through
/// [OfflineWorldDataSource]. The wrapped source has no API factory and its
/// online callback always returns false, so this repository cannot make host
/// calls. It never writes to the encrypted cache.
class OfflineHomeRepository {
  OfflineHomeRepository({
    required ClientPersistence storage,
    required this.selfId,
    required List<ShellOwnedAi> ownAis,
  }) : _ownAis = List<ShellOwnedAi>.unmodifiable(ownAis) {
    _world = OfflineWorldDataSource(
      storage: storage,
      selfId: selfId,
      ownAis: _ownAis,
      isOnline: () => false,
    );
  }

  final String selfId;
  final List<ShellOwnedAi> _ownAis;
  late final OfflineWorldDataSource _world;

  /// Opens only [selfId]. A missing own layout becomes a clearly labelled
  /// in-memory default; another space is denied before even reading storage.
  Future<OfflineHomeSnapshot> enter({String? spaceId}) async {
    final requested = spaceId ?? selfId;
    if (requested != selfId) {
      throw OfflineHomeAccessDeniedException(requested);
    }
    Street3DStreet street;
    try {
      street = await _world.loadStreet();
    } on HostRequestException catch (error) {
      if (error.failure.details['offlineCacheEmpty'] == true) {
        return _defaultHome();
      }
      rethrow;
    }
    Street3DSpace? own;
    for (final space in street.spaces) {
      if (space.layout.spaceId == selfId) {
        own = space;
        break;
      }
    }
    // An own-AI villa is not the owner's home. Do not substitute or enter it.
    if (own == null) return _defaultHome();
    // OfflineWorldDataSource labels its memory-only starter distinctly from a
    // cached layout (我的别墅). Keep that provenance through the home UI.
    final localDefault = own.label == '我的家（本机）';
    return _snapshot(street, own.layout, localDefault: localDefault);
  }

  Future<OfflineHomeSnapshot> _snapshot(
    Street3DStreet street,
    WorldSpaceLayout layout, {
    required bool localDefault,
  }) async {
    final renderable = Street3DHostMessages.renderableHomeLayout(layout);
    final records = await _world.presence([selfId]);
    final allowed = <String>{
      selfId,
      for (final ai in _ownAis)
        if (!ai.disabled) ai.accountId,
    };
    return OfflineHomeSnapshot(
      layout: renderable,
      residents: List<Street3DResident>.unmodifiable([
        for (final record in records)
          if (record.spaceId == selfId && allowed.contains(record.residentId))
            street.interiorResident(record),
      ]),
      localDefault: localDefault,
      pendingSync: localDefault ? false : street.pendingVillaSync,
      cachedAt: localDefault ? null : street.cachedAt,
      syncNotice: localDefault ? null : street.syncNotice,
    );
  }

  Future<OfflineHomeSnapshot> _defaultHome() async {
    final layout = await _generateDefaultLayout();
    final street = Street3DStreet(
      spaces: [
        Street3DSpace(
          layout: layout,
          slot: 0,
          label: '本机默认自宅（未保存）',
          relation: Street3DRelation.self,
        ),
      ],
      people: {
        selfId: const Street3DPerson('我', Street3DRole.self),
        for (final ai in _ownAis)
          if (!ai.disabled)
            ai.accountId: Street3DPerson(ai.displayName, Street3DRole.ownAi),
      },
      offline: true,
    );
    final records = await _world.presence([selfId]);
    final allowed = <String>{
      selfId,
      for (final ai in _ownAis)
        if (!ai.disabled) ai.accountId,
    };
    return OfflineHomeSnapshot(
      layout: layout,
      residents: List<Street3DResident>.unmodifiable([
        for (final record in records)
          if (record.spaceId == selfId && allowed.contains(record.residentId))
            street.interiorResident(record),
      ]),
      localDefault: true,
      pendingSync: false,
    );
  }

  Future<WorldSpaceLayout> _generateDefaultLayout() async {
    final generated = await const FeiyuRoomGenerator().generate(
      RoomBrief(style: '现代公寓', palette: '默认', mood: '舒适'),
      const _OfflineHomePluginContext(),
    );
    return WorldSpaceLayout(
      spaceId: selfId,
      version: 1,
      style: 'modern',
      mainColor: null,
      rooms: List<WorldRoomLayout>.unmodifiable([
        for (var roomIndex = 0; roomIndex < generated.rooms.length; roomIndex++)
          WorldRoomLayout(
            roomId: 'room-${roomIndex + 1}',
            name: generated.rooms[roomIndex],
            furniture: List<WorldFurniturePlacement>.unmodifiable([
              for (
                var itemIndex = 0;
                itemIndex < generated.furniture.length;
                itemIndex++
              )
                if (generated.furniture[itemIndex]['room'] ==
                    generated.rooms[roomIndex])
                  WorldFurniturePlacement(
                    itemId: 'default-$itemIndex',
                    assetId: 'preset:modern:$itemIndex',
                    x: (generated.furniture[itemIndex]['x'] as num).toDouble(),
                    y: (generated.furniture[itemIndex]['y'] as num).toDouble(),
                    z: 0,
                    rotation:
                        (generated.furniture[itemIndex]['rotation'] as num)
                            .toDouble(),
                  ),
            ]),
          ),
      ]),
      // Local defaults have no host or cache timestamp. This value is only a
      // valid WorldSpaceLayout field and is never presented as a sync time.
      updatedAt: DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
    );
  }
}

/// The deterministic generator needs a context but uses no plugin capability.
class _OfflineHomePluginContext implements PluginContext {
  const _OfflineHomePluginContext();

  @override
  String get pluginId => 'jingyu.world.offline-home';

  @override
  bool has(PluginCapability capability) => false;

  @override
  Map<String, String> get storage => const <String, String>{};

  @override
  Future<void> sendText(String conversationId, String text) async {
    throw StateError('离线默认自宅不使用插件消息');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
