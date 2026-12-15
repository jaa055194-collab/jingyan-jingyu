library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'host_connection.dart';

/// Typed, read-only adapters for the merged host world routes.
///
/// This layer performs no UI, no rendering, no 3D work and holds no secrets. It
/// only projects host JSON into validated value objects. Authentication renewal
/// (bounded one-shot 401 replay) is inherited from [HostConnection]; this class
/// adds no retry of its own.

/// One furniture placement inside a room layout.
class WorldFurniturePlacement {
  const WorldFurniturePlacement({
    required this.itemId,
    required this.assetId,
    required this.x,
    required this.y,
    required this.z,
    required this.rotation,
  });

  final String itemId;
  final String assetId;
  final double x;
  final double y;
  final double z;
  final double rotation;

  factory WorldFurniturePlacement.fromJson(Object? value) {
    if (value is! Map) throw const FormatException('Invalid furniture');
    final itemId = value['itemId'];
    final assetId = value['assetId'];
    final x = value['x'];
    final y = value['y'];
    final z = value['z'];
    final rotation = value['rotation'];
    if (itemId is! String ||
        itemId.isEmpty ||
        itemId.length > 64 ||
        assetId is! String ||
        assetId.isEmpty ||
        assetId.length > 128 ||
        x is! num ||
        y is! num ||
        z is! num ||
        rotation is! num ||
        !x.isFinite ||
        !y.isFinite ||
        !z.isFinite ||
        !rotation.isFinite) {
      throw const FormatException('Invalid furniture');
    }
    return WorldFurniturePlacement(
      itemId: itemId,
      assetId: assetId,
      x: x.toDouble(),
      y: y.toDouble(),
      z: z.toDouble(),
      rotation: rotation.toDouble(),
    );
  }
}

/// One room inside a space layout.
class WorldRoomLayout {
  const WorldRoomLayout({
    required this.roomId,
    required this.name,
    required this.furniture,
  });

  final String roomId;
  final String name;
  final List<WorldFurniturePlacement> furniture;

  factory WorldRoomLayout.fromJson(Object? value) {
    if (value is! Map) throw const FormatException('Invalid room');
    final roomId = value['roomId'];
    final name = value['name'];
    final furniture = value['furniture'];
    if (roomId is! String ||
        roomId.isEmpty ||
        roomId.length > 64 ||
        name is! String ||
        name.length > 128 ||
        furniture is! List) {
      throw const FormatException('Invalid room');
    }
    return WorldRoomLayout(
      roomId: roomId,
      name: name,
      furniture: List<WorldFurniturePlacement>.unmodifiable(
        furniture.map(WorldFurniturePlacement.fromJson),
      ),
    );
  }
}

/// A host-authoritative space layout with a monotonic version.
class WorldSpaceLayout {
  const WorldSpaceLayout({
    required this.spaceId,
    required this.version,
    required this.style,
    required this.mainColor,
    required this.rooms,
    required this.updatedAt,
  });

  final String spaceId;
  final int version;
  final String style;
  final String? mainColor;
  final List<WorldRoomLayout> rooms;
  final DateTime updatedAt;

  factory WorldSpaceLayout.fromJson(Object? value) {
    if (value is! Map) throw const FormatException('Invalid layout');
    final spaceId = value['spaceId'];
    final version = value['version'];
    final style = value['style'];
    final mainColor = value['mainColor'];
    final rooms = value['rooms'];
    final updatedAt = value['updatedAt'];
    final updated = updatedAt is String ? DateTime.tryParse(updatedAt) : null;
    if (spaceId is! String ||
        spaceId.isEmpty ||
        spaceId.length > 64 ||
        version is! int ||
        version < 1 ||
        style is! String ||
        style.isEmpty ||
        style.length > 32 ||
        (mainColor != null && mainColor is! String) ||
        rooms is! List ||
        updated == null ||
        !updated.isUtc) {
      throw const FormatException('Invalid layout');
    }
    return WorldSpaceLayout(
      spaceId: spaceId,
      version: version,
      style: style,
      mainColor: mainColor as String?,
      rooms: List<WorldRoomLayout>.unmodifiable(
        rooms.map(WorldRoomLayout.fromJson),
      ),
      updatedAt: updated,
    );
  }
}

/// The life expression state a resident's presence record may carry.
///
/// The host adds it only for the owner's own AI residents (生活→街景映射),
/// optional and absent for ordinary human/visitor records; existing presence
/// JSON stays byte-identical when [WorldPresenceRecord.status] is null.
enum WorldPresenceStatus {
  online('online'),
  busy('busy'),
  away('away'),
  offline('offline');

  const WorldPresenceStatus(this.wire);

  final String wire;

  static WorldPresenceStatus parse(Object? raw) {
    for (final value in values) {
      if (value.wire == raw) return value;
    }
    throw const FormatException('Invalid presence status');
  }
}

/// One resident's presence snapshot (host is the position authority).
///
/// [label] and [status] are the optional life fields (≤32-character status tag
/// and online state); they are parsed only when the host sends them.
class WorldPresenceRecord {
  const WorldPresenceRecord({
    required this.residentId,
    required this.spaceId,
    required this.x,
    required this.y,
    required this.z,
    required this.motion,
    required this.updatedAt,
    this.label,
    this.status,
    this.location,
    this.cellId,
    this.yaw,
  });

  final String residentId;
  final String spaceId;
  final double x;
  final double y;
  final double z;
  final String motion;
  final DateTime updatedAt;

  /// 生活标签（例如「在家看书」），最多 32 字符；没有 `status` 的旧回执为 null。
  final String? label;

  /// 生活在线状态；没有该字段的旧回执为 null。
  final WorldPresenceStatus? status;

  /// v2.1 可选字段：室内/小院层级；旧宿主不发时为 null。
  final String? location;

  /// v2.1 可选字段：室内房间/单元格；旧宿主不发时为 null。
  final String? cellId;

  /// v2.1 可选字段：朝向弧度（three.js rotation.y）；旧宿主不发时为 null。
  final double? yaw;

  static const Set<String> _motions = {'idle', 'walk', 'sit', 'wave'};
  static const Set<String> _locations = {'yard', 'indoor'};

  factory WorldPresenceRecord.fromJson(Object? value) {
    if (value is! Map) throw const FormatException('Invalid presence');
    final residentId = value['residentId'];
    final spaceId = value['spaceId'];
    final position = value['position'];
    final motion = value['motion'];
    final updatedAt = value['updatedAt'];
    final rawLabel = value['label'];
    final rawStatus = value['status'];
    final rawLocation = value['location'];
    final rawCellId = value['cellId'];
    final rawYaw = value['yaw'];
    if (residentId is! String ||
        residentId.isEmpty ||
        residentId.length > 64 ||
        spaceId is! String ||
        spaceId.isEmpty ||
        spaceId.length > 64 ||
        position is! Map ||
        motion is! String ||
        !_motions.contains(motion) ||
        updatedAt is! String ||
        (rawLabel != null &&
            (rawLabel is! String ||
                rawLabel.trim().isEmpty ||
                rawLabel.trim().length > 32)) ||
        (rawLocation != null &&
            (rawLocation is! String || !_locations.contains(rawLocation))) ||
        (rawCellId != null &&
            (rawCellId is! String ||
                rawCellId.isEmpty ||
                rawCellId.length > 64 ||
                rawCellId.codeUnits.any((unit) => unit < 0x20 || unit == 0x7f))) ||
        (rawYaw != null && (rawYaw is! num || !rawYaw.isFinite))) {
      throw const FormatException('Invalid presence');
    }
    if (rawStatus != null) {
      WorldPresenceStatus.parse(rawStatus);
    }
    final x = position['x'];
    final y = position['y'];
    final z = position['z'];
    final updated = DateTime.tryParse(updatedAt);
    if (x is! num ||
        y is! num ||
        z is! num ||
        !x.isFinite ||
        !y.isFinite ||
        !z.isFinite ||
        updated == null ||
        !updated.isUtc) {
      throw const FormatException('Invalid presence');
    }
    return WorldPresenceRecord(
      residentId: residentId,
      spaceId: spaceId,
      x: x.toDouble(),
      y: y.toDouble(),
      z: z.toDouble(),
      motion: motion,
      updatedAt: updated,
      label: rawLabel is String ? rawLabel.trim() : null,
      status: rawStatus == null ? null : WorldPresenceStatus.parse(rawStatus),
      location: rawLocation as String?,
      cellId: rawCellId as String?,
      yaw: rawYaw is num ? rawYaw.toDouble() : null,
    );
  }
}

/// v1.6 权威门状态（door-state）。
class WorldDoorState {
  const WorldDoorState({
    required this.doorId,
    required this.state,
    this.revision = 0,
    this.reason,
  });

  final String doorId;
  final String state;
  final int revision;
  final String? reason;

  static const Set<String> _states = {'open', 'closed', 'locked'};

  factory WorldDoorState.fromJson(Object? value) {
    if (value is! Map) throw const FormatException('Invalid door state');
    final doorId = value['doorId'];
    final state = value['state'];
    final revision = value['revision'];
    final reason = value['reason'];
    if (doorId is! String ||
        doorId.isEmpty ||
        doorId.length > 64 ||
        state is! String ||
        !_states.contains(state) ||
        (revision != null && (revision is! int || revision < 0)) ||
        (reason != null &&
            (reason is! String || reason.length > 120))) {
      throw const FormatException('Invalid door state');
    }
    return WorldDoorState(
      doorId: doorId,
      state: state,
      revision: revision as int? ?? 0,
      reason: reason as String?,
    );
  }
}

/// v1.6 进入室内的宿主响应：布局、可见居民与当前门状态。
class WorldHomeEntry {
  const WorldHomeEntry({
    required this.layout,
    required this.positions,
    required this.doors,
  });

  final WorldSpaceLayout layout;
  final List<WorldPresenceRecord> positions;
  final List<WorldDoorState> doors;

  factory WorldHomeEntry.fromJson(Object? value) {
    if (value is! Map) throw const FormatException('Invalid home entry');
    return WorldHomeEntry(
      layout: WorldSpaceLayout.fromJson(value['layout']),
      positions: value['positions'] is! List
          ? const []
          : List<WorldPresenceRecord>.unmodifiable(
              (value['positions'] as List).map(WorldPresenceRecord.fromJson),
            ),
      doors: value['doors'] is! List
          ? const []
          : List<WorldDoorState>.unmodifiable(
              (value['doors'] as List).map(WorldDoorState.fromJson),
            ),
    );
  }
}

/// v2.1 行走意图受理后的权威快照：回显 seq + 当前 presence 记录。
class WorldWalkSnapshot {
  const WorldWalkSnapshot({required this.seq, required this.record});

  final int seq;
  final WorldPresenceRecord record;

  factory WorldWalkSnapshot.fromJson(Object? value) {
    if (value is! Map) throw const FormatException('Invalid walk snapshot');
    final seq = value['seq'];
    if (seq is! int || seq < 0) {
      throw const FormatException('Invalid walk snapshot');
    }
    return WorldWalkSnapshot(
      seq: seq,
      record: WorldPresenceRecord.fromJson(value),
    );
  }
}

/// One host-authoritative movement journey and its arrival/visit state.
class WorldJourney {
  const WorldJourney({
    required this.journeyId,
    required this.residentId,
    required this.hostOwnerId,
    required this.location,
    required this.status,
    required this.updatedAt,
    this.visitId,
  });

  final String journeyId;
  final String residentId;
  final String hostOwnerId;
  final String location;
  final String status;
  final DateTime updatedAt;
  final String? visitId;

  static const Set<String> _locations = {'yard', 'indoor'};
  static const Set<String> _statuses = {
    'en_route',
    'strolling',
    'returning',
    'arrived',
    'denied',
    'timed_out',
    'completed',
  };

  factory WorldJourney.fromJson(Object? value) {
    if (value is! Map) throw const FormatException('Invalid journey');
    final journeyId = value['journeyId'];
    final residentId = value['residentId'];
    final hostOwnerId = value['hostOwnerId'];
    final location = value['location'];
    final status = value['status'];
    final updatedAt = value['updatedAt'];
    final visitId = value['visitId'];
    final updated = updatedAt is String ? DateTime.tryParse(updatedAt) : null;
    bool id(Object? raw) => raw is String && raw.isNotEmpty && raw.length <= 64;
    if (!id(journeyId) ||
        !id(residentId) ||
        !id(hostOwnerId) ||
        location is! String ||
        !_locations.contains(location) ||
        status is! String ||
        !_statuses.contains(status) ||
        updated == null ||
        !updated.isUtc ||
        (visitId != null && !id(visitId))) {
      throw const FormatException('Invalid journey');
    }
    return WorldJourney(
      journeyId: journeyId as String,
      residentId: residentId as String,
      hostOwnerId: hostOwnerId as String,
      location: location,
      status: status,
      updatedAt: updated,
      visitId: visitId as String?,
    );
  }
}

/// A registered avatar reference (no model bytes or paths).
class WorldAvatarProfile {
  const WorldAvatarProfile({
    required this.avatarId,
    required this.ownerId,
    required this.kind,
    required this.modelId,
    required this.profileRev,
    required this.updatedAt,
  });

  final String avatarId;
  final String ownerId;
  final String kind;
  final String modelId;
  final int profileRev;
  final DateTime updatedAt;

  static const Set<String> _kinds = {'vrm', 'live2d'};

  factory WorldAvatarProfile.fromJson(Object? value) {
    if (value is! Map) throw const FormatException('Invalid avatar');
    final avatarId = value['avatarId'];
    final ownerId = value['ownerId'];
    final kind = value['kind'];
    final modelId = value['modelId'];
    final profileRev = value['profileRev'];
    final updatedAt = value['updatedAt'];
    final updated = updatedAt is String ? DateTime.tryParse(updatedAt) : null;
    if (avatarId is! String ||
        avatarId.isEmpty ||
        avatarId.length > 64 ||
        ownerId is! String ||
        ownerId.isEmpty ||
        ownerId.length > 64 ||
        kind is! String ||
        !_kinds.contains(kind) ||
        modelId is! String ||
        modelId.isEmpty ||
        modelId.length > 128 ||
        profileRev is! int ||
        profileRev < 1 ||
        updated == null ||
        !updated.isUtc) {
      throw const FormatException('Invalid avatar');
    }
    return WorldAvatarProfile(
      avatarId: avatarId,
      ownerId: ownerId,
      kind: kind,
      modelId: modelId,
      profileRev: profileRev,
      updatedAt: updated,
    );
  }
}

/// The active avatar broadcast reference for this device.
class WorldAvatarActive {
  const WorldAvatarActive({
    required this.modelId,
    required this.profileRev,
    required this.kind,
  });

  final String modelId;
  final int profileRev;
  final String kind;

  static const Set<String> _kinds = {'vrm', 'live2d'};

  factory WorldAvatarActive.fromJson(Object? value) {
    if (value is! Map) throw const FormatException('Invalid active avatar');
    final modelId = value['modelId'];
    final profileRev = value['profileRev'];
    final kind = value['kind'];
    if (modelId is! String ||
        modelId.isEmpty ||
        modelId.length > 128 ||
        profileRev is! int ||
        profileRev < 1 ||
        kind is! String ||
        !_kinds.contains(kind)) {
      throw const FormatException('Invalid active avatar');
    }
    return WorldAvatarActive(
      modelId: modelId,
      profileRev: profileRev,
      kind: kind,
    );
  }
}

/// World API: read adapters plus owner-only writes (CAS layout saves and avatar
/// registration/activation).
/// v2.1 §5.6 门状态（快照可选 doors[] 的一项）。
class WorldDoor {
  const WorldDoor({required this.doorId, required this.state});

  final String doorId;
  final String state;

  static const Set<String> _states = {'open', 'closed', 'locked'};

  factory WorldDoor.fromJson(Object? value) {
    if (value is! Map) throw const FormatException('Invalid door');
    final doorId = value['doorId'];
    final state = value['state'];
    if (doorId is! String ||
        doorId.isEmpty ||
        doorId.length > 64 ||
        state is! String ||
        !_states.contains(state)) {
      throw const FormatException('Invalid door');
    }
    return WorldDoor(doorId: doorId, state: state);
  }

  Map<String, Object?> toJson() => {'doorId': doorId, 'state': state};
}

/// v2.1 §5.6 world 状态快照（宿主推送，每空间单调 seq、latest-wins）。
///
/// residents 复用 [WorldPresenceRecord] 的严格解析；epoch 变化（宿主重启）
/// 由消费端整场景重置。doors/visits 为可选收敛字段。
class WorldSnapshot {
  const WorldSnapshot({
    required this.spaceId,
    required this.epoch,
    required this.seq,
    required this.tServer,
    required this.residents,
    this.full = true,
    this.doors = const <WorldDoor>[],
  });

  final String spaceId;
  final String epoch;
  final int seq;
  final int tServer;
  final bool full;
  final List<WorldPresenceRecord> residents;
  final List<WorldDoor> doors;

  factory WorldSnapshot.fromJson(Object? value) {
    if (value is! Map) throw const FormatException('Invalid world snapshot');
    final spaceId = value['spaceId'];
    final epoch = value['epoch'];
    final seq = value['seq'];
    final tServer = value['tServer'];
    final residentsRaw = value['residents'];
    if (spaceId is! String ||
        spaceId.isEmpty ||
        spaceId.length > 64 ||
        epoch is! String ||
        epoch.isEmpty ||
        seq is! int ||
        seq < 0 ||
        tServer is! int ||
        residentsRaw is! List) {
      throw const FormatException('Invalid world snapshot');
    }
    final full = value['full'];
    if (full != null && full is! bool) {
      throw const FormatException('Invalid world snapshot');
    }
    final residents = <WorldPresenceRecord>[];
    for (final item in residentsRaw) {
      residents.add(WorldPresenceRecord.fromJson(item));
    }
    final doors = <WorldDoor>[];
    final doorsRaw = value['doors'];
    if (doorsRaw is List) {
      for (final item in doorsRaw) {
        doors.add(WorldDoor.fromJson(item));
      }
    }
    return WorldSnapshot(
      spaceId: spaceId,
      epoch: epoch,
      seq: seq,
      tServer: tServer,
      full: full is bool ? full : true,
      residents: List<WorldPresenceRecord>.unmodifiable(residents),
      doors: List<WorldDoor>.unmodifiable(doors),
    );
  }
}

/// v2.1 §5.6 一次动作的受理结果（宿主回给发起客户端做本地确认）。
class WorldActionResult {
  const WorldActionResult({
    required this.kind,
    required this.spaceId,
    this.motion,
    this.doorId,
    this.doorState,
    this.cellId,
    this.location,
    this.duplicate = false,
  });

  final String kind;
  final String spaceId;
  final String? motion;
  final String? doorId;
  final String? doorState;
  final String? cellId;
  final String? location;
  final bool duplicate;

  factory WorldActionResult.fromJson(Object? value) {
    if (value is! Map) throw const FormatException('Invalid action result');
    final kind = value['kind'];
    final spaceId = value['spaceId'];
    if (kind is! String ||
        kind.isEmpty ||
        spaceId is! String ||
        spaceId.isEmpty ||
        spaceId.length > 64) {
      throw const FormatException('Invalid action result');
    }
    String? str(String key) {
      final raw = value[key];
      if (raw == null) return null;
      if (raw is! String) throw const FormatException('Invalid action result');
      return raw;
    }

    final duplicate = value['duplicate'];
    if (duplicate != null && duplicate is! bool) {
      throw const FormatException('Invalid action result');
    }
    return WorldActionResult(
      kind: kind,
      spaceId: spaceId,
      motion: str('motion'),
      doorId: str('doorId'),
      doorState: str('doorState'),
      cellId: str('cellId'),
      location: str('location'),
      duplicate: duplicate is bool ? duplicate : false,
    );
  }
}

class WorldApi {
  WorldApi(
    this.connection, {
    this.vrmChunkIdleTimeout = VrmPublicLimits.chunkIdleTimeout,
  });

  final HostConnection connection;

  /// 好友 VRM 分块下载的读空闲超时（收到数据就重新计时）。
  final Duration vrmChunkIdleTimeout;

  /// Host `RoomStyle` wire values accepted by the layout endpoint.
  static const Set<String> _styles = {
    'seaside',
    'forest',
    'modern',
    'cyber',
    'chinese_courtyard',
  };

  /// Host `AvatarKind` wire values accepted by the registration endpoint.
  static const Set<String> _avatarKinds = {'vrm', 'live2d'};

  /// Mirrors the host model-id rule so an obviously bad id never reaches the wire.
  static final RegExp _modelIdPattern = RegExp(r'^[A-Za-z0-9][A-Za-z0-9._-]*$');

  String _spaceId(String raw) {
    try {
      return validateId(raw, kind: 'space');
    } on FormatException {
      throw const FormatException('空间标识非法');
    }
  }

  String _avatarId(String raw) {
    try {
      return validateId(raw, kind: 'avatar');
    } on FormatException {
      throw const FormatException('形象标识非法');
    }
  }

  /// GET host-authoritative layout for one space.
  Future<WorldSpaceLayout> layout(String spaceId) async {
    final id = _spaceId(spaceId);
    try {
      final json = await connection.request(
        'GET',
        Routes.worldSpaceLayout.replaceFirst(
          '{spaceId}',
          Uri.encodeComponent(id),
        ),
      );
      return WorldSpaceLayout.fromJson(json);
    } on FormatException {
      throw const FormatException('世界布局响应无效');
    }
  }

  /// PUT the owner's own space layout with optimistic concurrency.
  ///
  /// [expectedVersion] is the version last read from the host; `0` creates the
  /// first layout. A version mismatch surfaces as [HostRequestException] with
  /// [FailureCode.conflict] so the caller can reconcile and retry once.
  /// Authentication is never replayed here: a write may already be applied.
  Future<WorldSpaceLayout> saveLayout({
    required String spaceId,
    required int expectedVersion,
    required String style,
    String? mainColor,
    required List<WorldRoomLayout> rooms,
  }) async {
    final id = _spaceId(spaceId);
    _validateLayoutSave(
      expectedVersion: expectedVersion,
      style: style,
      mainColor: mainColor,
      rooms: rooms,
    );
    try {
      final json = await connection.request(
        'PUT',
        Routes.worldSpaceLayout.replaceFirst(
          '{spaceId}',
          Uri.encodeComponent(id),
        ),
        body: {
          'expectedVersion': expectedVersion,
          'style': style,
          'mainColor': mainColor,
          'rooms': [
            for (final room in rooms)
              {
                'roomId': room.roomId,
                'name': room.name,
                'furniture': [
                  for (final item in room.furniture)
                    {
                      'itemId': item.itemId,
                      'assetId': item.assetId,
                      'x': item.x,
                      'y': item.y,
                      'z': item.z,
                      'rotation': item.rotation,
                    },
                ],
              },
          ],
        },
        retryAuthentication: false,
      );
      return WorldSpaceLayout.fromJson(json);
    } on HostRequestException {
      rethrow;
    } on FormatException {
      throw const FormatException('世界布局保存响应无效');
    }
  }

  /// Mirrors the host layout validator so bad input never reaches the wire.
  void _validateLayoutSave({
    required int expectedVersion,
    required String style,
    required String? mainColor,
    required List<WorldRoomLayout> rooms,
  }) {
    if (expectedVersion < 0) {
      throw const FormatException('期望版本号不能为负数');
    }
    if (!_styles.contains(style)) {
      throw const FormatException('未知的别墅风格');
    }
    final color = mainColor;
    if (color != null && (color.isEmpty || color.length > 32)) {
      throw const FormatException('主色格式非法');
    }
    if (rooms.isEmpty) {
      throw const FormatException('别墅至少需要一个房间');
    }
    final roomIds = <String>{};
    for (final room in rooms) {
      if (room.roomId.isEmpty || room.roomId.length > 64) {
        throw const FormatException('房间标识非法');
      }
      if (!roomIds.add(room.roomId)) {
        throw const FormatException('房间标识重复');
      }
      if (room.name.length > 128) {
        throw const FormatException('房间名称过长');
      }
      final itemIds = <String>{};
      for (final item in room.furniture) {
        if (item.itemId.isEmpty || item.itemId.length > 64) {
          throw const FormatException('家具标识非法');
        }
        if (!itemIds.add(item.itemId)) {
          throw const FormatException('家具标识重复');
        }
        if (item.assetId.isEmpty || item.assetId.length > 128) {
          throw const FormatException('家具素材标识非法');
        }
        if (!item.x.isFinite ||
            !item.y.isFinite ||
            !item.z.isFinite ||
            !item.rotation.isFinite) {
          throw const FormatException('家具坐标非法');
        }
      }
    }
  }

  /// GET presence snapshots for one space.
  Future<List<WorldPresenceRecord>> presence(String spaceId) async {
    final id = _spaceId(spaceId);
    try {
      final json = await connection.request(
        'GET',
        Routes.worldSpacePresence.replaceFirst(
          '{spaceId}',
          Uri.encodeComponent(id),
        ),
      );
      final positions = json['positions'];
      if (positions is! List) throw const FormatException('Invalid presence');
      return List<WorldPresenceRecord>.unmodifiable(
        positions.map(WorldPresenceRecord.fromJson),
      );
    } on FormatException {
      throw const FormatException('世界位置响应无效');
    }
  }

  /// GET presence snapshots for up to 13 spaces in one request (v2.1 降级路径).
  ///
  /// The host applies the same indoor/friends privacy gate as the single-space
  /// route. Older hosts answer 404: callers fall back to per-space [presence].
  Future<List<WorldPresenceRecord>> presenceBatch(List<String> spaceIds) async {
    if (spaceIds.isEmpty) return const <WorldPresenceRecord>[];
    if (spaceIds.length > 13) {
      throw const FormatException('批量 presence 最多 13 个空间');
    }
    final ids = <String>{for (final raw in spaceIds) _spaceId(raw)};
    try {
      final json = await connection.request(
        'GET',
        Routes.worldSpacesPresence,
        query: {'ids': ids.join(',')},
        retryAuthentication: false,
      );
      final positions = json['positions'];
      if (positions is! List) throw const FormatException('Invalid presence');
      return List<WorldPresenceRecord>.unmodifiable(
        positions.map(WorldPresenceRecord.fromJson),
      );
    } on FormatException {
      throw const FormatException('世界位置响应无效');
    }
  }

  /// v1.6 请求进入室内（owner 或有效 indoor 访客）。
  Future<WorldHomeEntry> enterHome({
    required String spaceId,
    String? doorId,
  }) async {
    final id = _spaceId(spaceId);
    if (doorId != null &&
        (doorId.isEmpty ||
            doorId.length > 64 ||
            doorId.codeUnits.any((unit) => unit < 0x20 || unit == 0x7f))) {
      throw const FormatException('门标识非法');
    }
    try {
      final json = await connection.request(
        'POST',
        Routes.worldSpaceEnter.replaceFirst(
          '{spaceId}',
          Uri.encodeComponent(id),
        ),
        body: {'doorId': ?doorId},
        retryAuthentication: false,
      );
      return WorldHomeEntry.fromJson(json);
    } on FormatException {
      throw const FormatException('进入室内响应无效');
    }
  }

  /// v1.6 开/关/切换某扇门，返回宿主权威门状态。
  Future<WorldDoorState> interactDoor({
    required String spaceId,
    required String doorId,
    bool? open,
  }) async {
    final id = _spaceId(spaceId);
    if (doorId.isEmpty ||
        doorId.length > 64 ||
        doorId.codeUnits.any((unit) => unit < 0x20 || unit == 0x7f)) {
      throw const FormatException('门标识非法');
    }
    try {
      final json = await connection.request(
        'POST',
        Routes.worldSpaceDoor
            .replaceFirst('{spaceId}', Uri.encodeComponent(id))
            .replaceFirst('{doorId}', Uri.encodeComponent(doorId)),
        body: {'open': ?open},
        retryAuthentication: false,
      );
      final raw = json['doorState'];
      if (raw == null) {
        // 权限拒绝同样携带 door-state；避免把它误当成门已打开。
        return WorldDoorState.fromJson(json);
      }
      return WorldDoorState.fromJson(raw);
    } on HostRequestException catch (error) {
      // 门权限被拒：HTTP 错误体会被网络层收敛；这里只表现「锁着」的状态，
      // 不假装开成功，也不回显任何正文。
      if (error.failure.code == FailureCode.forbidden) {
        return WorldDoorState(
          doorId: doorId,
          state: 'locked',
          reason: error.failure.message,
        );
      }
      rethrow;
    } on FormatException {
      throw const FormatException('门状态响应无效');
    }
  }

  /// v1.6 切换室内房间：复用行走权威，提交 cellId（不提交坐标）。
  Future<WorldWalkSnapshot> roomChange({
    required String spaceId,
    required String roomId,
    required int seq,
  }) => walkSelf(
    spaceId: spaceId,
    dx: 0,
    dz: 0,
    cellId: roomId,
    location: 'indoor',
    seq: seq,
  );

  ///
  /// [dx]/[dz] 是街区坐标系下的地面方向（长度 0–1），不是权威坐标；服务端
  /// 校验边界/权限/门权限后按 250ms tick 推进 presence。有副作用，认证过期
  /// 时不重放。
  Future<WorldWalkSnapshot> walkSelf({
    required String spaceId,
    required double dx,
    required double dz,
    double? speed,
    int? seq,
    String? cellId,
    String? location,
  }) async {
    final id = _spaceId(spaceId);
    if (!dx.isFinite ||
        !dz.isFinite ||
        (speed != null && (!speed.isFinite || speed < 0))) {
      throw const FormatException('行走意图非法');
    }
    if (cellId != null &&
        (cellId.isEmpty ||
            cellId.length > 64 ||
            cellId.codeUnits.any((unit) => unit < 0x20 || unit == 0x7f))) {
      throw const FormatException('行走目标非法');
    }
    if (location != null && location != 'yard' && location != 'indoor') {
      throw const FormatException('行走区域非法');
    }
    try {
      final json = await connection.request(
        'POST',
        Routes.worldPresenceSelf.replaceFirst(
          '{spaceId}',
          Uri.encodeComponent(id),
        ),
        body: {
          'move': {'dx': dx, 'dz': dz},
          'speed': ?speed,
          'cellId': ?cellId,
          'location': ?location,
          'seq': ?seq,
        },
        retryAuthentication: false,
      );
      return WorldWalkSnapshot.fromJson(json);
    } on FormatException {
      throw const FormatException('行走意图响应无效');
    }
  }

  /// v2.1 §5.6 多人实时动作：幂等离散动作上行（招手/坐/立/开关门/敲门/进房）。
  ///
  /// 只传意图与 commandId（幂等键），不传权威坐标；宿主校验后落状态并广播。
  Future<WorldActionResult> worldAction({
    required String commandId,
    required String kind,
    String? spaceId,
    String? targetId,
    String? cellId,
  }) async {
    if (commandId.isEmpty || commandId.length > 64) {
      throw const FormatException('动作幂等键非法');
    }
    if (spaceId != null) _spaceId(spaceId);
    try {
      final json = await connection.request(
        'POST',
        Routes.worldActions,
        body: {
          'commandId': commandId,
          'kind': kind,
          'spaceId': ?spaceId,
          'targetId': ?targetId,
          'cellId': ?cellId,
        },
        retryAuthentication: false,
      );
      return WorldActionResult.fromJson(json);
    } on FormatException {
      throw const FormatException('动作响应无效');
    }
  }

  /// v2.1 §5.6 world 推送订阅：登记本连接关注的空间（≤13）；空数组取消订阅。
  Future<void> worldWatch(List<String> spaceIds) async {
    if (spaceIds.length > 13) {
      throw const FormatException('订阅空间过多');
    }
    for (final id in spaceIds) {
      _spaceId(id);
    }
    try {
      await connection.request(
        'POST',
        Routes.worldWatch,
        body: {'spaceIds': spaceIds},
        retryAuthentication: false,
      );
    } on FormatException {
      throw const FormatException('订阅响应无效');
    }
  }

  /// Starts a host-owned A* journey from the authenticated resident's home.
  /// The graph contains geometry only: the server owns progress and admission.
  Future<WorldJourney> startJourney({
    required String hostOwnerId,
    required String location,
    required Map<String, Object?> graph,
    String? invitationToken,
  }) async {
    final host = _spaceId(hostOwnerId);
    if (location != 'yard' && location != 'indoor') {
      throw const FormatException('拜访区域非法');
    }
    final nodes = graph['nodes'];
    final edges = graph['edges'];
    if (graph.length != 2 ||
        nodes is! List ||
        nodes.isEmpty ||
        nodes.length > 96 ||
        edges is! List ||
        edges.length > 384) {
      throw const FormatException('街区 waypoint graph 非法');
    }
    try {
      final json = await connection.request(
        'POST',
        Routes.worldJourneys,
        body: {
          'hostOwnerId': host,
          'location': location,
          'invitationToken': ?invitationToken,
          'graph': graph,
        },
        retryAuthentication: false,
      );
      return WorldJourney.fromJson(json);
    } on FormatException {
      throw const FormatException('行程创建响应无效');
    }
  }

  /// Current/latest journey for the authenticated resident, if one exists.
  Future<WorldJourney?> currentJourney() async {
    try {
      final json = await connection.request('GET', Routes.worldJourneyCurrent);
      final journey = json['journey'];
      if (journey == null) return null;
      return WorldJourney.fromJson(journey);
    } on FormatException {
      throw const FormatException('当前行程响应无效');
    }
  }

  /// GET avatar references for this owner/device.
  Future<List<WorldAvatarProfile>> avatars() async {
    try {
      final json = await connection.request('GET', Routes.worldAvatars);
      final avatars = json['avatars'];
      if (avatars is! List) throw const FormatException('Invalid avatars');
      return List<WorldAvatarProfile>.unmodifiable(
        avatars.map(WorldAvatarProfile.fromJson),
      );
    } on FormatException {
      throw const FormatException('形象列表响应无效');
    }
  }

  /// 登记一个设备本地可解析的形象引用。
  ///
  /// 宿主只接受严格的 `{kind, modelId}`：设备身份取自认证 principal，绝不信
  /// 请求体。登记有副作用，认证过期时不重放，避免重复创建。
  Future<WorldAvatarProfile> createAvatar({
    required String kind,
    required String modelId,
  }) async {
    if (!_avatarKinds.contains(kind)) {
      throw const FormatException('未知的形象类型');
    }
    if (modelId.isEmpty ||
        modelId.length > 128 ||
        modelId.toLowerCase().startsWith('legacy_') ||
        !_modelIdPattern.hasMatch(modelId)) {
      throw const FormatException('形象模型标识非法');
    }
    try {
      final json = await connection.request(
        'POST',
        Routes.worldAvatars,
        body: {'kind': kind, 'modelId': modelId},
        retryAuthentication: false,
      );
      return WorldAvatarProfile.fromJson(json);
    } on FormatException {
      throw const FormatException('形象创建响应无效');
    }
  }

  /// 启用（切换）[avatarId]，并要求宿主档案仍是 [expectedRevision]。
  ///
  /// 启用同样有副作用，认证过期时不重放；版本不匹配由宿主以冲突返回，调用方
  /// 应重新读取后再决定，绝不强行覆盖。
  Future<WorldAvatarProfile> enableAvatar({
    required String avatarId,
    required int expectedRevision,
  }) async {
    final id = _avatarId(avatarId);
    if (expectedRevision < 1) {
      throw const FormatException('形象版本号非法');
    }
    try {
      final json = await connection.request(
        'POST',
        Routes.worldAvatarEnable.replaceFirst(
          '{avatarId}',
          Uri.encodeComponent(id),
        ),
        body: {'expectedRevision': expectedRevision},
        retryAuthentication: false,
      );
      return WorldAvatarProfile.fromJson(json);
    } on FormatException {
      throw const FormatException('形象启用响应无效');
    }
  }

  /// GET the active avatar reference for this owner/device.
  Future<WorldAvatarActive> activeAvatar() async {
    try {
      final json = await connection.request('GET', Routes.worldAvatarActive);
      return WorldAvatarActive.fromJson(json);
    } on FormatException {
      throw const FormatException('当前形象响应无效');
    }
  }

  // ---- v2.1 E8: public VRM assets (friend-visible) ------------------------------
  // Host routes (apps/host/lib/src/world/vrm_module.dart):
  //   POST /world/vrm/assets            {assetId, displayName?}
  //   POST /world/vrm/assets/{id}/chunks/{index}   {dataBase64}（≤512 KiB）
  //   POST /world/vrm/assets/{id}/complete          {sha256, sizeBytes}
  //   GET  /world/vrm/assets                        本人资产列表
  //   DELETE /world/vrm/assets/{id}
  //   PUT  /world/vrm/assets/{id}/visibility        {visibility: private|friends}
  //   GET  /world/vrm/assets/{id}/bytes?owner=      本人或好友下载，其他返回 404（旧整份 JSON）
  //   GET  /world/vrm/assets/{id}/chunks/{i}?owner= 本人或好友分块下载：每块 ≤512KiB 原始二进制
  //                                                 + x-vrm-offset/size/sha256/chunk-sha256 头
  // The uploader in client_kit (`VrmAssetUploader`) drives these in order; the API
  // below only projects the wire shape.

  Future<List<VrmPublicAsset>> publicVrmAssets() async {
    try {
      final json = await connection.request('GET', Routes.vrmAssets);
      final assets = json['assets'];
      if (assets is! List) throw const FormatException('公开 VRM 列表响应无效');
      final out = <VrmPublicAsset>[];
      for (final entry in assets) {
        // 未完成的草稿（上传中断留下）不是可展示/可选择的资产：校验形状后跳过。
        final asset = vrmPublicAssetFromListEntry(entry);
        if (asset != null) out.add(asset);
      }
      return List<VrmPublicAsset>.unmodifiable(out);
    } on FormatException {
      throw const FormatException('公开 VRM 列表响应无效');
    }
  }

  /// The host acknowledges a new upload with the unfinished draft row it just
  /// created (`sha256 == ''`, `sizeBytes == 0`). It is only an ack: the bytes
  /// arrive through the chunk route and the reviewed meta is returned by
  /// [completePublicVrmAsset].
  Future<VrmAssetDraft> createPublicVrmAsset({
    required String assetId,
    String? displayName,
  }) async {
    if (!VrmPublicLimits.validAssetId(assetId)) {
      throw const FormatException('资产标识非法');
    }
    if (displayName != null && displayName.length > VrmPublicLimits.maxDisplayNameLength) {
      throw const FormatException('资产显示名过长');
    }
    try {
      final json = await connection.request(
        'POST',
        Routes.vrmAssets,
        body: {'assetId': assetId, 'displayName': ?displayName},
        retryAuthentication: false,
      );
      final draft = VrmAssetDraft.fromJson(json);
      if (draft.assetId != assetId) throw const FormatException('公开 VRM 初始化响应无效');
      return draft;
    } on FormatException {
      throw const FormatException('公开 VRM 初始化响应无效');
    }
  }

  Future<void> uploadPublicVrmChunk({
    required String assetId,
    required int index,
    required List<int> bytes,
  }) async {
    if (bytes.isEmpty || bytes.length > VrmPublicLimits.chunkBytes) {
      throw const FormatException('分片大小非法');
    }
    if (index < 0) throw const FormatException('分片序号非法');
    await connection.request(
      'POST',
      Routes.vrmAssetChunks
          .replaceFirst('{assetId}', Uri.encodeComponent(assetId))
          .replaceFirst('{index}', '$index'),
      body: {'dataBase64': base64Encode(bytes)},
      retryAuthentication: false,
    );
  }

  Future<VrmPublicAsset> completePublicVrmAsset({
    required String assetId,
    required String sha256,
    required int sizeBytes,
  }) async {
    if (!VrmPublicLimits.validSha256(sha256)) {
      throw const FormatException('资产哈希非法');
    }
    if (sizeBytes <= 0 || sizeBytes > VrmPublicLimits.maxModelBytes) {
      throw const FormatException('资产大小非法');
    }
    try {
      final json = await connection.request(
        'POST',
        Routes.vrmAssetComplete.replaceFirst('{assetId}', Uri.encodeComponent(assetId)),
        body: {'sha256': sha256, 'sizeBytes': sizeBytes},
        retryAuthentication: false,
      );
      return VrmPublicAsset.fromJson(json);
    } on FormatException {
      throw const FormatException('公开 VRM 完成响应无效');
    }
  }

  Future<void> deletePublicVrmAsset(String assetId) async {
    if (!VrmPublicLimits.validAssetId(assetId)) {
      throw const FormatException('资产标识非法');
    }
    await connection.request(
      'DELETE',
      Routes.vrmAsset.replaceFirst('{assetId}', Uri.encodeComponent(assetId)),
      retryAuthentication: false,
      allowEmptySuccess: true,
    );
  }

  Future<void> setPublicVrmVisibility(
    String assetId,
    VrmAssetVisibility visibility,
  ) async {
    if (!VrmPublicLimits.validAssetId(assetId)) {
      throw const FormatException('资产标识非法');
    }
    await connection.request(
      'PUT',
      Routes.vrmAssetVisibility.replaceFirst('{assetId}', Uri.encodeComponent(assetId)),
      body: {'visibility': visibility.wire},
      retryAuthentication: false,
    );
  }

  /// Legacy single-body JSON download kept for small models and old hosts.
  ///
  /// Bounded to [VrmPublicLimits.legacyJsonDownloadMaxBytes] before JSON decoding
  /// or base64 decoding, so an old host can never make the client buffer a whole
  /// 64 MiB model; the new chunked route (`downloadPublicVrmChunk`) is the normal
  /// path. 404 (non-friend / blocked / private) maps to null as before.
  Future<Uint8List?> downloadPublicVrm({
    required String ownerId,
    required String assetId,
  }) async {
    if (ownerId.isEmpty) throw const FormatException('好友标识非法');
    if (!VrmPublicLimits.validAssetId(assetId)) {
      throw const FormatException('资产标识非法');
    }
    const maxModel = VrmPublicLimits.legacyJsonDownloadMaxBytes;
    // base64 4/3 膨胀 + JSON 信封（assetId/ownerId/sizeBytes 等）余量。
    final maxResponseBytes = ((maxModel + 2) ~/ 3) * 4 + 4096;
    try {
      final json = await connection.getBoundedJsonWithQuery(
        Routes.vrmAssetBytes.replaceFirst('{assetId}', Uri.encodeComponent(assetId)),
        query: {'owner': ownerId},
        maxResponseBytes: maxResponseBytes,
      );
      final data = json['dataBase64'];
      if (data is! String) {
        throw const VrmDownloadException(VrmDownloadFailure.protocol, '好友 VRM 下载响应无效');
      }
      try {
        return base64Decode(data);
      } on FormatException {
        throw const VrmDownloadException(VrmDownloadFailure.protocol, '好友 VRM 下载响应无效');
      }
    } on HostRequestException catch (error) {
      if (error.failure.code == FailureCode.notFound) return null;
      throw VrmDownloadException(VrmDownloadFailure.unavailable, error.toString());
    } on VrmDownloadException {
      rethrow;
    } on FormatException catch (error) {
      throw VrmDownloadException(VrmDownloadFailure.tooLarge, error.message);
    } on TimeoutException catch (error) {
      throw VrmDownloadException(VrmDownloadFailure.timeout, error.message);
    } on HttpException catch (error) {
      throw VrmDownloadException(VrmDownloadFailure.network, error.message);
    }
  }

  /// 分块下载好友 VRM 的一个分块（≤512 KiB，原始二进制响应，不整份进内存）。
  ///
  /// 宿主没有该路由（旧宿主）或资产不可见时抛 `notFound`（宿主不泄露区别），
  /// 由解析器决定是否按小文件预算回退到 [downloadPublicVrm]。传输按进度计时：
  /// 每收到数据就重置的空闲超时（[vrmChunkIdleTimeout]），收到一半卡住会被判定
  /// 超时；取消会中止底层请求/流订阅。
  Future<VrmDownloadChunk> downloadPublicVrmChunk({
    required String ownerId,
    required String assetId,
    required int index,
    VrmDownloadCancellation? cancellation,
  }) async {
    if (ownerId.isEmpty) throw const FormatException('好友标识非法');
    if (!VrmPublicLimits.validAssetId(assetId)) {
      throw const FormatException('资产标识非法');
    }
    if (index < 0) throw const FormatException('分块序号非法');
    cancellation?.throwIfCancelled();
    final stop = HostReadCancellation();
    void abort() => stop.cancel();
    cancellation?.addAbortListener(abort);
    var offset = -1;
    var total = -1;
    var chunkSha = '';
    String? assetSha;
    final body = BytesBuilder(copy: false);
    try {
      await connection.streamBoundedBinary(
        Routes.vrmAssetChunks
            .replaceFirst('{assetId}', Uri.encodeComponent(assetId))
            .replaceFirst('{index}', '$index'),
        query: {'owner': ownerId},
        maxResponseBytes: VrmPublicLimits.chunkBytes,
        idleTimeout: vrmChunkIdleTimeout,
        cancellation: stop,
        onHeaders: (headers) {
          final contentType = (headers['content-type'] ?? '').toLowerCase();
          if (!contentType.startsWith('application/octet-stream')) {
            throw const VrmDownloadException(VrmDownloadFailure.protocol, '好友 VRM 分块响应类型无效');
          }
          offset = int.tryParse(headers['x-vrm-offset'] ?? '') ?? -1;
          total = int.tryParse(headers['x-vrm-size'] ?? '') ?? -1;
          chunkSha = headers['x-vrm-chunk-sha256'] ?? '';
          if (offset < 0 || total <= 0 || !VrmPublicLimits.validSha256(chunkSha)) {
            throw const VrmDownloadException(VrmDownloadFailure.protocol, '好友 VRM 分块响应头无效');
          }
          final claimed = headers['x-vrm-sha256'];
          if (claimed != null && !VrmPublicLimits.validSha256(claimed)) {
            throw const VrmDownloadException(VrmDownloadFailure.protocol, '好友 VRM 资产摘要无效');
          }
          assetSha = claimed;
        },
        onData: (chunk) async => body.add(chunk),
      );
    } on VrmDownloadException {
      rethrow;
    } on HostRequestException catch (error) {
      if (error.failure.code == FailureCode.notFound) {
        throw const VrmDownloadException(VrmDownloadFailure.notFound);
      }
      throw VrmDownloadException(VrmDownloadFailure.unavailable, error.toString());
    } on TimeoutException catch (error) {
      throw VrmDownloadException(VrmDownloadFailure.timeout, error.message);
    } on HttpException catch (error) {
      throw VrmDownloadException(
        cancellation?.isCancelled == true ? VrmDownloadFailure.cancelled : VrmDownloadFailure.network,
        error.message,
      );
    } on SocketException catch (error) {
      throw VrmDownloadException(VrmDownloadFailure.network, error.message);
    } on FormatException catch (error) {
      throw VrmDownloadException(VrmDownloadFailure.tooLarge, error.message);
    } on Object catch (error) {
      if (cancellation?.isCancelled == true) {
        throw const VrmDownloadException(VrmDownloadFailure.cancelled);
      }
      throw VrmDownloadException(VrmDownloadFailure.network, error.toString());
    } finally {
      cancellation?.removeAbortListener(abort);
    }
    return VrmDownloadChunk(
      offset: offset,
      bytes: body.takeBytes(),
      totalBytes: total,
      chunkSha256: chunkSha,
      assetSha256: assetSha,
    );
  }
}
