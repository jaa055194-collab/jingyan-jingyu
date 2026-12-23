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
    this.publicVrm,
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

  final Map<String, Object>? publicVrm;

  static Map<String, Object>? _roomModel(Object? raw, String owner) {
    if (raw is! Map || raw['ownerId'] != owner) {
      return null;
    }
    final id = raw['assetId'];
    final digest = raw['sha256'];
    final size = raw['sizeBytes'];
    if (id is! String ||
        !VrmPublicLimits.validAssetId(id) ||
        digest is! String ||
        !VrmPublicLimits.validSha256(digest) ||
        size is! int ||
        size <= 0 ||
        size > VrmPublicLimits.maxModelBytes) {
      return null;
    }
    return {
      'ownerId': owner,
      'assetId': id,
      'sha256': digest,
      'sizeBytes': size,
    };
  }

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
                rawCellId.codeUnits.any(
                  (unit) => unit < 0x20 || unit == 0x7f,
                ))) ||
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
      publicVrm: _roomModel(value['publicVrm'], residentId),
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
///
/// R3/W3 追加可选 [pendingClose]：门口仍被占用时宿主保持门打开并推迟关闭，
/// 此时 `state` 仍是 `open`、`pendingClose=true`。**revision 是门对象的单调
/// 版本：状态或 pendingClose 任一翻转都会 +1**（延迟关门从 open 变为
/// open+pendingClose 也 +1；随后占用清空的自动关门 closed 再 +1）。旧宿主缺省
/// `revision=0`、`pendingClose=false`。
class WorldDoorState {
  const WorldDoorState({
    required this.doorId,
    required this.state,
    this.revision = 0,
    this.pendingClose = false,
    this.reason,
  });

  final String doorId;
  final String state;
  final int revision;
  final bool pendingClose;
  final String? reason;

  static const Set<String> _states = {'open', 'closed', 'locked'};

  factory WorldDoorState.fromJson(Object? value) {
    if (value is! Map) throw const FormatException('Invalid door state');
    final doorId = value['doorId'];
    final state = value['state'];
    final revision = value['revision'];
    final pendingClose = value['pendingClose'];
    final reason = value['reason'];
    if (doorId is! String ||
        doorId.isEmpty ||
        doorId.length > 64 ||
        state is! String ||
        !_states.contains(state) ||
        (revision != null && (revision is! int || revision < 0)) ||
        (pendingClose != null && pendingClose is! bool) ||
        (reason != null && (reason is! String || reason.length > 120))) {
      throw const FormatException('Invalid door state');
    }
    return WorldDoorState(
      doorId: doorId,
      state: state,
      revision: revision as int? ?? 0,
      pendingClose: pendingClose is bool ? pendingClose : false,
      reason: reason as String?,
    );
  }
}

/// v1.6 进入室内的宿主响应：布局、可见居民与当前门状态。
///
/// R3/W2 追加可选字段 [epoch]/[seq]/[tServer]/[frozen]/[frozenSince]：宿主在
/// 响应前已登记本设备的首页订阅，并先在流上推送初始全量快照。旧宿主不带这
/// 些字段时读取为 null/false；字段存在但类型/取值非法时整份响应拒绝。
class WorldHomeEntry {
  const WorldHomeEntry({
    required this.layout,
    required this.positions,
    required this.doors,
    this.epoch,
    this.seq,
    this.tServer,
    this.frozen = false,
    this.frozenSince,
    this.objects = const <WorldObjectState>[],
    this.layoutVersion,
    this.generation,
  });

  final WorldSpaceLayout layout;
  final List<WorldPresenceRecord> positions;
  final List<WorldDoorState> doors;

  /// R3/W5 additive：该空间交互物全量（按观看者计算 self 标记，≤96）。
  final List<WorldObjectState> objects;

  /// R3/W5 additive：布局版本（旧宿主缺省 null，回退 [WorldSpaceLayout.version]）。
  final int? layoutVersion;

  /// R3/W5 additive：空间恢复代次（旧宿主缺省 null）。
  final int? generation;

  /// R3/W2 可选：宿主进程 epoch（宿主重启即变化，用于事件去重分桶）。
  final String? epoch;

  /// R3/W2 可选：进入时初始首页快照的 seq。
  final int? seq;

  /// R3/W2 可选：该快照的宿主 UTC 毫秒时间。
  final int? tServer;

  /// R3/W2 可选：宿主离线冻结标记（旧宿主缺省 false）。
  final bool frozen;

  /// R3/W2 可选：冻结起始 UTC 毫秒，仅 [frozen] 为 true 时出现。
  final int? frozenSince;

  factory WorldHomeEntry.fromJson(Object? value) {
    if (value is! Map) throw const FormatException('Invalid home entry');
    final rawEpoch = value['epoch'];
    final rawSeq = value['seq'];
    final rawTServer = value['tServer'];
    final rawFrozen = value['frozen'];
    final rawFrozenSince = value['frozenSince'];
    final rawObjects = value['objects'];
    final rawLayoutVersion = value['layoutVersion'];
    final rawGeneration = value['generation'];
    if ((rawEpoch != null &&
            (rawEpoch is! String ||
                rawEpoch.isEmpty ||
                rawEpoch.length > 64)) ||
        (rawSeq != null && (rawSeq is! int || rawSeq < 0)) ||
        (rawTServer != null && rawTServer is! int) ||
        (rawFrozen != null && rawFrozen is! bool) ||
        (rawFrozenSince != null &&
            (rawFrozenSince is! int || rawFrozenSince < 0)) ||
        (rawFrozenSince != null && rawFrozen != true) ||
        (rawObjects != null &&
            (rawObjects is! List || rawObjects.length > 96)) ||
        (rawLayoutVersion != null &&
            (rawLayoutVersion is! int || rawLayoutVersion < 0)) ||
        (rawGeneration != null &&
            (rawGeneration is! int || rawGeneration < 0))) {
      throw const FormatException('Invalid home entry');
    }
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
      epoch: rawEpoch as String?,
      seq: rawSeq as int?,
      tServer: rawTServer as int?,
      frozen: rawFrozen is bool ? rawFrozen : false,
      frozenSince: rawFrozenSince as int?,
      objects: rawObjects is! List
          ? const <WorldObjectState>[]
          : List<WorldObjectState>.unmodifiable(
              rawObjects.map(WorldObjectState.fromJson),
            ),
      layoutVersion: rawLayoutVersion as int?,
      generation: rawGeneration as int?,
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
///
/// R3/W3 追加可选 [revision]/[pendingClose]：revision 是宿主侧门对象的单调
/// 版本，用于拒绝更旧的 door-state 回显；pendingClose 表示门口被占用、关闭
/// 被推迟。旧宿主缺省为 0/false；字段存在但类型/取值非法时整帧拒绝。
class WorldDoor {
  const WorldDoor({
    required this.doorId,
    required this.state,
    this.revision = 0,
    this.pendingClose = false,
  });

  final String doorId;
  final String state;
  final int revision;
  final bool pendingClose;

  static const Set<String> _states = {'open', 'closed', 'locked'};

  factory WorldDoor.fromJson(Object? value) {
    if (value is! Map) throw const FormatException('Invalid door');
    final doorId = value['doorId'];
    final state = value['state'];
    final revision = value['revision'];
    final pendingClose = value['pendingClose'];
    if (doorId is! String ||
        doorId.isEmpty ||
        doorId.length > 64 ||
        state is! String ||
        !_states.contains(state) ||
        (revision != null && (revision is! int || revision < 0)) ||
        (pendingClose != null && pendingClose is! bool)) {
      throw const FormatException('Invalid door');
    }
    return WorldDoor(
      doorId: doorId,
      state: state,
      revision: revision as int? ?? 0,
      pendingClose: pendingClose is bool ? pendingClose : false,
    );
  }

  /// 缺省字段不写出：旧宿主/旧客户端的 {doorId,state} 形状保持不变。
  Map<String, Object?> toJson() => {
    'doorId': doorId,
    'state': state,
    if (revision != 0) 'revision': revision,
    if (pendingClose) 'pendingClose': true,
  };
}

/// v2.1 §5.6 world 状态快照（宿主推送，每空间单调 seq、latest-wins）。
///
/// residents 复用 [WorldPresenceRecord] 的严格解析；epoch 变化（宿主重启）
/// 由消费端整场景重置。doors/visits 为可选收敛字段。
///
/// R3/W2 追加可选字段（旧宿主缺省 => false/null；存在但类型/取值非法 => 整帧
/// 拒绝，与 `packages/jingyu_protocol` 的 world.snapshot 解码口径一致）：
/// * [home]：室内帧（enterHome/subscribeHome 订阅）；
/// * [frozen]/[frozenSince]：宿主离线冻结标记与冻结起始 UTC 毫秒（成对出现）；
/// * [revoked]/[reason]：撤权终止帧与原因码（成对出现，≤64 字符）。
class WorldSnapshot {
  const WorldSnapshot({
    required this.spaceId,
    required this.epoch,
    required this.seq,
    required this.tServer,
    required this.residents,
    this.full = true,
    this.doors = const <WorldDoor>[],
    this.home = false,
    this.frozen = false,
    this.frozenSince,
    this.revoked = false,
    this.reason,
    this.objects = const <WorldObjectState>[],
    this.hasObjects = false,
    this.generation,
  });

  final String spaceId;
  final String epoch;
  final int seq;
  final int tServer;
  final bool full;
  final List<WorldPresenceRecord> residents;
  final List<WorldDoor> doors;

  /// R3/W5：交互物全量（`objects` 缺省时为空且 [hasObjects] 为 false）。
  final List<WorldObjectState> objects;

  /// R3/W5：该帧是否显式携带 `objects`（旧宿主缺省 false → 不得清空既有对象）。
  final bool hasObjects;

  /// R3/W5：空间恢复代次（旧宿主缺省 null）。
  final int? generation;

  /// R3/W2：室内帧（来自 enterHome/subscribeHome 的订阅）；旧宿主缺省 false。
  final bool home;

  /// R3/W2：宿主离线、位置冻结；恢复在线后的帧为 false。
  final bool frozen;

  /// R3/W2：冻结起始 UTC 毫秒，仅 [frozen] 为 true 时出现。
  final int? frozenSince;

  /// R3/W2：撤权终止帧（内景已清空，该空间订阅随即停止）。
  final bool revoked;

  /// R3/W2：撤权原因码（固定原因码，≤64 字符），仅 [revoked] 为 true 时出现。
  final String? reason;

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
    final home = value['home'];
    final frozen = value['frozen'];
    final frozenSince = value['frozenSince'];
    final revoked = value['revoked'];
    final reason = value['reason'];
    final hasObjects = value.containsKey('objects');
    final rawObjects = value['objects'];
    final rawGeneration = value['generation'];
    if ((full != null && full is! bool) ||
        (home != null && home is! bool) ||
        (frozen != null && frozen is! bool) ||
        (revoked != null && revoked is! bool) ||
        (frozenSince != null &&
            (frozenSince is! int || frozenSince < 0 || frozen != true)) ||
        (reason != null &&
            (reason is! String || reason.length > 64 || revoked != true)) ||
        (hasObjects && (rawObjects is! List || rawObjects.length > 96)) ||
        (rawGeneration != null &&
            (rawGeneration is! int || rawGeneration < 0)) ||
        (revoked == true && hasObjects)) {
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
    final objects = <WorldObjectState>[];
    if (rawObjects is List) {
      for (final item in rawObjects) {
        objects.add(WorldObjectState.fromJson(item));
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
      home: home is bool ? home : false,
      frozen: frozen is bool ? frozen : false,
      frozenSince: frozenSince as int?,
      revoked: revoked is bool ? revoked : false,
      reason: reason as String?,
      objects: List<WorldObjectState>.unmodifiable(objects),
      hasObjects: hasObjects,
      generation: rawGeneration as int?,
    );
  }
}

/// R3/W2 `POST /world/spaces/{spaceId}/home/subscribe` 的订阅回执。
///
/// 宿主先登记订阅并在流上推送初始全量首页快照（可能先于本回执到达），随后
/// 返回该回执：`full` 恒为 true；[reset] 表示客户端提供的 epoch 已失效/宿主
/// 重置，[replayed] 是 `afterSeq` 之后重放的事件数，[gap] 表示事件日志已截断
/// （快照为准）；[frozen]/[frozenSince] 描述当前冻结状态。任何字段类型/取值
/// 非法都整份拒绝。
class WorldSubscriptionReceipt {
  const WorldSubscriptionReceipt({
    required this.spaceId,
    required this.epoch,
    required this.seq,
    required this.tServer,
    required this.full,
    required this.reset,
    required this.replayed,
    required this.gap,
    required this.frozen,
    this.frozenSince,
  });

  final String spaceId;
  final String epoch;
  final int seq;
  final int tServer;
  final bool full;
  final bool reset;
  final int replayed;
  final bool gap;
  final bool frozen;
  final int? frozenSince;

  factory WorldSubscriptionReceipt.fromJson(Object? value) {
    if (value is! Map) {
      throw const FormatException('Invalid home subscription receipt');
    }
    final spaceId = value['spaceId'];
    final epoch = value['epoch'];
    final seq = value['seq'];
    final tServer = value['tServer'];
    final full = value['full'];
    final reset = value['reset'];
    final replayed = value['replayed'];
    final gap = value['gap'];
    final frozen = value['frozen'];
    final frozenSince = value['frozenSince'];
    if (spaceId is! String ||
        spaceId.isEmpty ||
        spaceId.length > 64 ||
        epoch is! String ||
        epoch.isEmpty ||
        epoch.length > 64 ||
        seq is! int ||
        seq < 0 ||
        tServer is! int ||
        full != true ||
        reset is! bool ||
        replayed is! int ||
        replayed < 0 ||
        gap is! bool ||
        frozen is! bool ||
        (frozenSince != null &&
            (frozenSince is! int || frozenSince < 0 || frozen != true))) {
      throw const FormatException('Invalid home subscription receipt');
    }
    return WorldSubscriptionReceipt(
      spaceId: spaceId,
      epoch: epoch,
      seq: seq,
      tServer: tServer,
      full: true,
      reset: reset,
      replayed: replayed,
      gap: gap,
      frozen: frozen,
      frozenSince: frozenSince as int?,
    );
  }
}

/// R3/W2 `DELETE /world/spaces/{spaceId}/invitations/{visitorId}` 的回执。
///
/// 幂等：主人撤销对某访客的待处理邀请并立即结束其进行中的室内拜访；
/// [revokedInvitations] 为删除的待处理邀请数，[endedVisitIds] 为被终止的拜访。
class WorldInvitationRevocation {
  const WorldInvitationRevocation({
    required this.spaceId,
    required this.visitorId,
    required this.revokedInvitations,
    required this.endedVisitIds,
  });

  final String spaceId;
  final String visitorId;
  final int revokedInvitations;
  final List<String> endedVisitIds;

  factory WorldInvitationRevocation.fromJson(Object? value) {
    if (value is! Map) {
      throw const FormatException('Invalid invitation revocation');
    }
    final spaceId = value['spaceId'];
    final visitorId = value['visitorId'];
    final revokedInvitations = value['revokedInvitations'];
    final endedVisitIds = value['endedVisitIds'];
    if (spaceId is! String ||
        spaceId.isEmpty ||
        spaceId.length > 64 ||
        visitorId is! String ||
        visitorId.isEmpty ||
        visitorId.length > 64 ||
        revokedInvitations is! int ||
        revokedInvitations < 0 ||
        endedVisitIds is! List) {
      throw const FormatException('Invalid invitation revocation');
    }
    final visits = <String>[];
    for (final raw in endedVisitIds) {
      if (raw is! String || raw.isEmpty || raw.length > 64) {
        throw const FormatException('Invalid invitation revocation');
      }
      visits.add(raw);
    }
    return WorldInvitationRevocation(
      spaceId: spaceId,
      visitorId: visitorId,
      revokedInvitations: revokedInvitations,
      endedVisitIds: List<String>.unmodifiable(visits),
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

/// R3/W5 固定交互动作的提议落点（`target`）。只是提议，宿主仍会复验。
class WorldInteractTarget {
  const WorldInteractTarget({required this.x, required this.z, this.yaw});

  final double x;
  final double z;
  final double? yaw;

  factory WorldInteractTarget.fromJson(Object? value) {
    if (value is! Map) throw const FormatException('Invalid interact target');
    for (final key in value.keys) {
      if (key is! String || (key != 'x' && key != 'z' && key != 'yaw')) {
        throw const FormatException('Invalid interact target');
      }
    }
    final x = value['x'];
    final z = value['z'];
    final yaw = value['yaw'];
    if (x is! num ||
        z is! num ||
        !x.isFinite ||
        !z.isFinite ||
        (yaw != null && (yaw is! num || !yaw.isFinite))) {
      throw const FormatException('Invalid interact target');
    }
    return WorldInteractTarget(
      x: x.toDouble(),
      z: z.toDouble(),
      yaw: (yaw as num?)?.toDouble(),
    );
  }

  Map<String, Object?> toJson() => {
    'x': x,
    'z': z,
    if (yaw != null) 'yaw': yaw,
  };
}

/// R3/W5 交互回执里的落位：坐/站/放下后 actor 或物件的权威位置。
class WorldInteractLanding {
  const WorldInteractLanding({
    required this.roomId,
    required this.x,
    required this.z,
    this.yaw,
  });

  final String roomId;
  final double x;
  final double z;
  final double? yaw;

  factory WorldInteractLanding.fromJson(Object? value) {
    if (value is! Map) throw const FormatException('Invalid landing');
    final roomId = value['roomId'];
    final x = value['x'];
    final z = value['z'];
    final yaw = value['yaw'];
    if (!_isHomeRenderableId(roomId) ||
        x is! num ||
        z is! num ||
        !x.isFinite ||
        !z.isFinite ||
        (yaw != null && (yaw is! num || !yaw.isFinite))) {
      throw const FormatException('Invalid landing');
    }
    return WorldInteractLanding(
      roomId: roomId as String,
      x: x.toDouble(),
      z: z.toDouble(),
      yaw: (yaw as num?)?.toDouble(),
    );
  }

  Map<String, Object?> toJson() => {
    'roomId': roomId,
    'x': x,
    'z': z,
    if (yaw != null) 'yaw': yaw,
  };
}

/// R3/W5 一个交互物对象的权威状态（`world.snapshot.objects[]` / home objects）。
///
/// 严格字段白名单（与 `jingyu_protocol` 的 `worldObjectFieldNames` 一致）；不含
/// 占用者身份，只有按观看者计算的 `occupiedBySelf`/`heldBySelf` 布尔标记。
class WorldObjectState {
  const WorldObjectState({
    required this.objectId,
    required this.kind,
    required this.roomId,
    required this.revision,
    required this.state,
    this.occupiedBySelf,
    this.heldBySelf,
    this.slotId,
    this.x,
    this.z,
    this.yaw,
  });

  final String objectId;

  /// `light` / `seat` / `item`。
  final String kind;
  final String roomId;
  final int revision;

  /// `on|off`（灯）、`available|occupied|held`（座位）、`placed|held`（物件）。
  ///
  /// 宿主口径：可搬的椅子被拿起时 `state=held`（`item.pick`），放下后回到
  /// `available`（`item.place`）；因此座位允许 `held`，不能只按「不可搬座椅」
  /// 的 available|occupied 解析，否则整帧对象会被拒绝。
  final String state;
  final bool? occupiedBySelf;
  final bool? heldBySelf;

  /// 槽位标识（单椅 `0`、整件搬动 `@carry`）；宿主快照/进入回执可能携带。
  final String? slotId;
  final double? x;
  final double? z;
  final double? yaw;

  static const Set<String> _fieldNames = {
    'objectId',
    'kind',
    'roomId',
    'revision',
    'state',
    'occupiedBySelf',
    'heldBySelf',
    'slotId',
    'x',
    'z',
    'yaw',
  };

  static const Map<String, Set<String>> _statesByKind = {
    'light': {'on', 'off'},
    'seat': {'available', 'occupied', 'held'},
    'item': {'placed', 'held'},
  };

  factory WorldObjectState.fromJson(Object? value) {
    if (value is! Map) throw const FormatException('Invalid object');
    for (final key in value.keys) {
      if (key is! String || !_fieldNames.contains(key)) {
        throw const FormatException('Invalid object');
      }
    }
    final objectId = value['objectId'];
    final kind = value['kind'];
    final roomId = value['roomId'];
    final revision = value['revision'];
    final state = value['state'];
    final occupiedBySelf = value['occupiedBySelf'];
    final heldBySelf = value['heldBySelf'];
    final slotId = value['slotId'];
    final hasX = value.containsKey('x');
    final hasZ = value.containsKey('z');
    final hasYaw = value.containsKey('yaw');
    if (objectId is! String ||
        !_worldObjectIdPattern.hasMatch(objectId) ||
        kind is! String ||
        !WorldObjectKinds.all.contains(kind) ||
        !_isHomeRenderableId(roomId) ||
        revision is! int ||
        revision < 0 ||
        state is! String ||
        !(_statesByKind[kind]?.contains(state) ?? false) ||
        (occupiedBySelf != null && occupiedBySelf is! bool) ||
        (heldBySelf != null && heldBySelf is! bool) ||
        (slotId != null &&
            (slotId is! String || !_worldSlotIdPattern.hasMatch(slotId))) ||
        (occupiedBySelf == true && state != WorldObjectStates.occupied) ||
        (heldBySelf == true && state != WorldObjectStates.held) ||
        hasX != hasZ ||
        (kind == WorldObjectKinds.light && (hasX || hasYaw))) {
      throw const FormatException('Invalid object');
    }
    double? coordinate(String key, {required bool required}) {
      final raw = value[key];
      if (raw == null) {
        if (required) throw const FormatException('Invalid object');
        return null;
      }
      if (raw is! num || !raw.isFinite) {
        throw const FormatException('Invalid object');
      }
      return raw.toDouble();
    }

    final x = coordinate('x', required: hasX);
    final z = coordinate('z', required: hasZ);
    final yaw = coordinate('yaw', required: false);
    return WorldObjectState(
      objectId: objectId,
      kind: kind,
      roomId: roomId as String,
      revision: revision,
      state: state,
      occupiedBySelf: occupiedBySelf as bool?,
      heldBySelf: heldBySelf as bool?,
      slotId: slotId as String?,
      x: x,
      z: z,
      yaw: yaw,
    );
  }

  /// 缺省的可选字段不写出，旧形状保持最小。
  Map<String, Object?> toJson() => {
    'objectId': objectId,
    'kind': kind,
    'roomId': roomId,
    'revision': revision,
    'state': state,
    if (occupiedBySelf != null) 'occupiedBySelf': occupiedBySelf,
    if (heldBySelf != null) 'heldBySelf': heldBySelf,
    if (slotId != null) 'slotId': slotId,
    if (x != null) 'x': x,
    if (z != null) 'z': z,
    if (yaw != null) 'yaw': yaw,
  };
}

/// R3/W5 恢复/进入时的安全点（`home.safePoint`）：宿主权威的合法落位。
class WorldSafePoint {
  const WorldSafePoint({
    required this.x,
    required this.z,
    this.yaw,
    this.roomId,
    this.cellId,
  });

  final double x;
  final double z;
  final double? yaw;
  final String? roomId;
  final String? cellId;

  factory WorldSafePoint.fromJson(Object? value) {
    if (value is! Map) throw const FormatException('Invalid safe point');
    final x = value['x'];
    final z = value['z'];
    final yaw = value['yaw'];
    final roomId = value['roomId'];
    final cellId = value['cellId'];
    if (x is! num ||
        z is! num ||
        !x.isFinite ||
        !z.isFinite ||
        (yaw != null && (yaw is! num || !yaw.isFinite)) ||
        (roomId != null && !_isHomeRenderableId(roomId)) ||
        (cellId != null && !_isHomeRenderableId(cellId))) {
      throw const FormatException('Invalid safe point');
    }
    return WorldSafePoint(
      x: x.toDouble(),
      z: z.toDouble(),
      yaw: (yaw as num?)?.toDouble(),
      roomId: roomId as String?,
      cellId: cellId as String?,
    );
  }

  Map<String, Object?> toJson() => {
    'x': x,
    'z': z,
    if (yaw != null) 'yaw': yaw,
    if (roomId != null) 'roomId': roomId,
    if (cellId != null) 'cellId': cellId,
  };
}

/// R3/W5 固定交互动作的拒绝原因码（与宿主/页面共用的固定枚举）。
const Set<String> _worldInteractReasons = {
  'room_not_found',
  'object_not_found',
  'seat_occupied',
  'item_held',
  'object_in_use',
  'stale_object_revision',
  'stale_layout',
  'wrong_room',
  'too_far',
  'out_of_room',
  'furniture_collision',
  'door_zone_blocked',
  'object_overlap',
  'no_landing',
  'already_seated',
  'not_seated',
  'not_holding',
  'claim_expired',
  'command_reused',
  'indoor_requires_invitation',
  'blocked',
  'forbidden',
  'host_absent',
  'rate_limited',
};

const Map<String, Set<String>> _worldInteractStatesByAction = {
  'light.toggle': {'on', 'off'},
  'seat.sit': {'occupied'},
  'seat.stand': {'available'},
  // 宿主口径：可搬的椅子/凳子与物件共用拿放动作——拿起后 `held`，放下后
  // 物件为 `placed`、座椅回到 `available`（不再占用座位）。
  'item.pick': {'held'},
  'item.place': {'placed', 'available'},
};

/// R3/W5 一次固定动作（`POST /world/spaces/{spaceId}/interactions`）的回执。
///
/// 成功与带机器可读正文的失败都收敛为本对象：失败时 [completed] 为 false、
/// [reason] 是宿主原因码，并保留宿主给出的 `objectRevision`/`state`/`claimId`/
/// `landing`/`layoutVersion`/`duplicate`。仅没有机器可读正文的传输/协议失败由
/// [WorldApi.interact] 抛出，调用方按「宿主没有回应」处理。
class WorldInteractReceipt {
  const WorldInteractReceipt({
    required this.commandId,
    required this.action,
    required this.objectId,
    required this.completed,
    this.reason,
    this.state,
    this.objectRevision,
    this.layoutVersion,
    this.claimId,
    this.landing,
    this.duplicate = false,
  });

  final String commandId;
  final String action;
  final String objectId;
  final bool completed;
  final String? reason;
  final String? state;

  /// 对象单调版本（有对象时）；失败回执可能不带。
  final int? objectRevision;

  /// 布局版本；失败回执可能不带。
  final int? layoutVersion;

  /// 成功占用/持有时宿主颁发的 claim 标识（座位/手持）。
  final String? claimId;
  final WorldInteractLanding? landing;

  /// 幂等重放：同 (account, device, commandId) 命中首次结果。
  final bool duplicate;

  factory WorldInteractReceipt._fromSuccess(Map<String, Object?> json) {
    final commandId = json['commandId'];
    final action = json['action'];
    final objectId = json['objectId'];
    final state = json['state'];
    final objectRevision = json['objectRevision'];
    final layoutVersion = json['layoutVersion'];
    final claimId = json['claimId'];
    final phase = json['phase'];
    final duplicate = json['duplicate'];
    final landing = json['landing'];
    if (!_isHomeRenderableId(commandId) ||
        action is! String ||
        !WorldInteractActions.all.contains(action) ||
        objectId is! String ||
        !_worldObjectIdPattern.hasMatch(objectId) ||
        phase != 'completed' ||
        state is! String ||
        !(_worldInteractStatesByAction[action]?.contains(state) ?? false) ||
        objectRevision is! int ||
        objectRevision < 0 ||
        layoutVersion is! int ||
        layoutVersion < 0 ||
        (claimId != null && !_isHomeRenderableId(claimId)) ||
        (duplicate != null && duplicate is! bool)) {
      throw const FormatException('Invalid interact receipt');
    }
    return WorldInteractReceipt(
      commandId: commandId as String,
      action: action,
      objectId: objectId,
      completed: true,
      state: state,
      objectRevision: objectRevision,
      layoutVersion: layoutVersion,
      claimId: claimId as String?,
      landing: landing == null ? null : WorldInteractLanding.fromJson(landing),
      duplicate: duplicate is bool ? duplicate : false,
    );
  }

  factory WorldInteractReceipt._fromFailure({
    required String commandId,
    required String action,
    required String objectId,
    required String reason,
    required Map<String, Object?> details,
  }) {
    final state = details['state'];
    final claimId = details['claimId'];
    final objectRevision = details['objectRevision'];
    final layoutVersion = details['layoutVersion'];
    final duplicate = details['duplicate'];
    final landing = details['landing'];
    if ((state != null &&
            (state is! String || !WorldObjectStates.all.contains(state))) ||
        (claimId != null && !_isHomeRenderableId(claimId)) ||
        (objectRevision != null &&
            (objectRevision is! int || objectRevision < 0)) ||
        (layoutVersion != null &&
            (layoutVersion is! int || layoutVersion < 0)) ||
        (duplicate != null && duplicate is! bool)) {
      throw const FormatException('Invalid interact rejection');
    }
    return WorldInteractReceipt(
      commandId: commandId,
      action: action,
      objectId: objectId,
      completed: false,
      reason: reason,
      state: state as String?,
      objectRevision: objectRevision as int?,
      layoutVersion: layoutVersion as int?,
      claimId: claimId as String?,
      landing: landing == null ? null : WorldInteractLanding.fromJson(landing),
      duplicate: duplicate is bool ? duplicate : false,
    );
  }
}

/// R3/W5 心跳回执里的一条活跃 claim。
class WorldInteractClaim {
  const WorldInteractClaim({
    required this.claimId,
    required this.objectId,
    required this.leaseExpiresAt,
    required this.objectRevision,
  });

  final String claimId;
  final String objectId;
  final DateTime? leaseExpiresAt;
  final int objectRevision;

  factory WorldInteractClaim.fromJson(Object? value) {
    if (value is! Map) throw const FormatException('Invalid interact claim');
    final claimId = value['claimId'];
    final objectId = value['objectId'];
    final lease = value['leaseExpiresAt'];
    final objectRevision = value['objectRevision'];
    final parsedLease = lease is String ? DateTime.tryParse(lease) : null;
    if (!_isHomeRenderableId(claimId) ||
        objectId is! String ||
        !_worldObjectIdPattern.hasMatch(objectId) ||
        (lease != null &&
            (lease is! String || parsedLease == null || !parsedLease.isUtc)) ||
        objectRevision is! int ||
        objectRevision < 0) {
      throw const FormatException('Invalid interact claim');
    }
    return WorldInteractClaim(
      claimId: claimId as String,
      objectId: objectId,
      leaseExpiresAt: parsedLease,
      objectRevision: objectRevision,
    );
  }
}

/// R3/W5 `POST /world/spaces/{spaceId}/interactions/heartbeat` 的回执。
///
/// [expired] 为 true 表示宿主以 409 `claim_expired` 拒绝（至少一个请求中的
/// claim 已失效或不属于本人）；此时 [claims] 为空。
class WorldInteractHeartbeat {
  const WorldInteractHeartbeat({
    required this.claims,
    required this.layoutVersion,
    this.expired = false,
  });

  final List<WorldInteractClaim> claims;
  final int? layoutVersion;
  final bool expired;

  factory WorldInteractHeartbeat.fromJson(Object? value) {
    if (value is! Map) throw const FormatException('Invalid heartbeat');
    final claimsRaw = value['claims'];
    final layoutVersion = value['layoutVersion'];
    if (claimsRaw is! List ||
        claimsRaw.length > 16 ||
        layoutVersion is! int ||
        layoutVersion < 0) {
      throw const FormatException('Invalid heartbeat');
    }
    return WorldInteractHeartbeat(
      claims: List<WorldInteractClaim>.unmodifiable(
        claimsRaw.map(WorldInteractClaim.fromJson),
      ),
      layoutVersion: layoutVersion,
    );
  }
}

/// R3/W5 恢复快照里的本人位置（`GET .../recovery` 的 `self`）。
class WorldRecoverySelf {
  const WorldRecoverySelf({
    required this.residentId,
    required this.spaceId,
    required this.x,
    required this.y,
    required this.z,
    required this.motion,
    this.roomId,
    this.cellId,
    this.location,
  });

  final String residentId;
  final String spaceId;
  final double x;
  final double y;
  final double z;
  final String motion;
  final String? roomId;
  final String? cellId;
  final String? location;

  static const Set<String> _motions = {'idle', 'walk', 'sit', 'wave'};
  static const Set<String> _locations = {'yard', 'indoor'};

  factory WorldRecoverySelf.fromJson(Object? value) {
    if (value is! Map) throw const FormatException('Invalid recovery self');
    final residentId = value['residentId'];
    final spaceId = value['spaceId'];
    final x = value['x'];
    final y = value['y'];
    final z = value['z'];
    final motion = value['motion'];
    final roomId = value['roomId'];
    final cellId = value['cellId'];
    final location = value['location'];
    if (!_isBoundedId(residentId) ||
        !_isBoundedId(spaceId) ||
        x is! num ||
        y is! num ||
        z is! num ||
        !x.isFinite ||
        !y.isFinite ||
        !z.isFinite ||
        motion is! String ||
        !_motions.contains(motion) ||
        (roomId != null && !_isHomeRenderableId(roomId)) ||
        (cellId != null && !_isHomeRenderableId(cellId)) ||
        (location != null &&
            (location is! String || !_locations.contains(location)))) {
      throw const FormatException('Invalid recovery self');
    }
    return WorldRecoverySelf(
      residentId: residentId as String,
      spaceId: spaceId as String,
      x: x.toDouble(),
      y: y.toDouble(),
      z: z.toDouble(),
      motion: motion,
      roomId: roomId as String?,
      cellId: cellId as String?,
      location: location as String?,
    );
  }

  /// 宿主落位点（房间/朝向未知时仍可用于安全点 x/z）。
  WorldSafePoint toSafePoint() =>
      WorldSafePoint(x: x, z: z, roomId: roomId, cellId: cellId);
}

/// R3/W5 恢复快照里的一条行程结果。
class WorldRecoveryJourney {
  const WorldRecoveryJourney({
    required this.journeyId,
    required this.status,
    this.destinationRoomId,
  });

  final String journeyId;
  final String status;
  final String? destinationRoomId;

  factory WorldRecoveryJourney.fromJson(Object? value) {
    if (value is! Map) throw const FormatException('Invalid recovery journey');
    final journeyId = value['journeyId'];
    final status = value['status'];
    final destinationRoomId = value['destinationRoomId'];
    if (!_isBoundedId(journeyId) ||
        status is! String ||
        !_worldJourneyStatuses.contains(status) ||
        (destinationRoomId != null &&
            !_isHomeRenderableId(destinationRoomId))) {
      throw const FormatException('Invalid recovery journey');
    }
    return WorldRecoveryJourney(
      journeyId: journeyId as String,
      status: status,
      destinationRoomId: destinationRoomId as String?,
    );
  }
}

/// R3/W5 `GET /world/spaces/{spaceId}/recovery` 的本人恢复快照。
///
/// 只含调用者本人信息；`restarted` 说明宿主刚完成启动恢复，`generation` 为
/// 该空间的恢复代次，[endedVisitIds]/[journeys] 是本次恢复结算的拜访/行程。
class WorldSpaceRecovery {
  const WorldSpaceRecovery({
    required this.spaceId,
    required this.epoch,
    required this.generation,
    required this.recoveredAt,
    required this.restarted,
    required this.self,
    required this.endedVisitIds,
    required this.journeys,
    required this.layoutVersion,
  });

  final String spaceId;
  final String epoch;
  final int generation;
  final DateTime? recoveredAt;
  final bool restarted;
  final WorldRecoverySelf self;
  final List<String> endedVisitIds;
  final List<WorldRecoveryJourney> journeys;
  final int layoutVersion;

  factory WorldSpaceRecovery.fromJson(Object? value) {
    if (value is! Map) throw const FormatException('Invalid recovery');
    final spaceId = value['spaceId'];
    final epoch = value['epoch'];
    final generation = value['generation'];
    final recoveredAt = value['recoveredAt'];
    final restarted = value['restarted'];
    final self = value['self'];
    final endedVisitIds = value['endedVisitIds'];
    final journeys = value['journeys'];
    final layoutVersion = value['layoutVersion'];
    final parsedRecoveredAt = recoveredAt is String
        ? DateTime.tryParse(recoveredAt)
        : null;
    if (!_isBoundedId(spaceId) ||
        epoch is! String ||
        epoch.isEmpty ||
        epoch.length > 64 ||
        generation is! int ||
        generation < 0 ||
        (recoveredAt != null &&
            (recoveredAt is! String ||
                parsedRecoveredAt == null ||
                !parsedRecoveredAt.isUtc)) ||
        restarted is! bool ||
        endedVisitIds is! List ||
        endedVisitIds.length > 64 ||
        journeys is! List ||
        journeys.length > 64 ||
        layoutVersion is! int ||
        layoutVersion < 0) {
      throw const FormatException('Invalid recovery');
    }
    final ended = <String>[];
    for (final raw in endedVisitIds) {
      if (!_isHomeRenderableId(raw)) {
        throw const FormatException('Invalid recovery');
      }
      ended.add(raw as String);
    }
    return WorldSpaceRecovery(
      spaceId: spaceId as String,
      epoch: epoch,
      generation: generation,
      recoveredAt: parsedRecoveredAt,
      restarted: restarted,
      self: WorldRecoverySelf.fromJson(self),
      endedVisitIds: List<String>.unmodifiable(ended),
      journeys: List<WorldRecoveryJourney>.unmodifiable(
        journeys.map(WorldRecoveryJourney.fromJson),
      ),
      layoutVersion: layoutVersion,
    );
  }
}

bool _isBoundedId(Object? raw) =>
    raw is String &&
    raw.isNotEmpty &&
    raw.length <= 64 &&
    !raw.codeUnits.any((unit) => unit < 0x20 || unit == 0x7f);

bool _isHomeRenderableId(Object? raw) => _isBoundedId(raw);

const Set<String> _worldJourneyStatuses = {
  'en_route',
  'strolling',
  'returning',
  'arrived',
  'denied',
  'timed_out',
  'completed',
};

final RegExp _worldObjectIdPattern = RegExp(r'^[A-Za-z0-9_.:-]{1,64}$');
final RegExp _worldSlotIdPattern = RegExp(r'^[A-Za-z0-9_.:@-]{1,64}$');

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

  String _visitorId(String raw) {
    try {
      return validateId(raw, kind: 'visitor');
    } on FormatException {
      throw const FormatException('访客标识非法');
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

  /// R3/W2 订阅一个空间的室内首页帧（owner 或有效 indoor 访客）。
  ///
  /// 宿主登记订阅（替换本设备此前的首页订阅，也即账号切换时旧账号的订阅被
  /// 丢弃）并先在流上推送初始全量快照，再回执；[afterSeq] 用于续传，
  /// [epoch] 用于让宿主判断是否需要重置事件重放。订阅会改变服务端状态，
  /// 认证过期时不重放（避免替换/重复登记）。
  Future<WorldSubscriptionReceipt> subscribeHome({
    required String spaceId,
    int? afterSeq,
    String? epoch,
  }) async {
    final id = _spaceId(spaceId);
    if (afterSeq != null && afterSeq < 0) {
      throw const FormatException('订阅起始序号非法');
    }
    if (epoch != null && (epoch.isEmpty || epoch.length > 64)) {
      throw const FormatException('订阅纪元非法');
    }
    try {
      final json = await connection.request(
        'POST',
        Routes.worldSpaceHomeSubscribe.replaceFirst(
          '{spaceId}',
          Uri.encodeComponent(id),
        ),
        body: {'afterSeq': ?afterSeq, 'epoch': ?epoch},
        retryAuthentication: false,
      );
      return WorldSubscriptionReceipt.fromJson(json);
    } on FormatException {
      throw const FormatException('首页订阅响应无效');
    }
  }

  /// R3/W2 主人撤销对某访客的待处理邀请，并立即结束其进行中的室内拜访。
  ///
  /// 幂等；有副作用（删除邀请、终止拜访并向访客推送终止帧），认证过期时不
  /// 重放。
  Future<WorldInvitationRevocation> revokeInvitation({
    required String spaceId,
    required String visitorId,
  }) async {
    final id = _spaceId(spaceId);
    final visitor = _visitorId(visitorId);
    try {
      final json = await connection.request(
        'DELETE',
        Routes.worldSpaceInvitationRevoke
            .replaceFirst('{spaceId}', Uri.encodeComponent(id))
            .replaceFirst('{visitorId}', Uri.encodeComponent(visitor)),
        retryAuthentication: false,
      );
      return WorldInvitationRevocation.fromJson(json);
    } on FormatException {
      throw const FormatException('撤销邀请响应无效');
    }
  }

  /// v1.6 开/关/切换/锁/解锁某扇门，返回宿主权威门状态。
  ///
  /// R3/W5：`locked` 是持久权威门状态（仅 owner 可锁/解锁；`open` 与 `locked`
  /// 互斥；locked 门不可被 open/toggle 打开）。`expectedRevision` 为门对象 CAS，
  /// [commandId] 为可选的幂等键。非 owner 锁门由宿主 403 拒绝，按既有风格表现
  /// 为「锁着」而绝不假装成功；带机器可读 `reason` 时保留在 [WorldDoorState.reason]。
  Future<WorldDoorState> interactDoor({
    required String spaceId,
    required String doorId,
    bool? open,
    bool? locked,
    int? expectedRevision,
    String? commandId,
  }) async {
    final id = _spaceId(spaceId);
    if (doorId.isEmpty ||
        doorId.length > 64 ||
        doorId.codeUnits.any((unit) => unit < 0x20 || unit == 0x7f)) {
      throw const FormatException('门标识非法');
    }
    if (open != null && locked != null) {
      throw const FormatException('门动作冲突');
    }
    if (expectedRevision != null && expectedRevision < 0) {
      throw const FormatException('门版本非法');
    }
    if (commandId != null && !_isBoundedId(commandId)) {
      throw const FormatException('门幂等键非法');
    }
    try {
      final json = await connection.request(
        'POST',
        Routes.worldSpaceDoor
            .replaceFirst('{spaceId}', Uri.encodeComponent(id))
            .replaceFirst('{doorId}', Uri.encodeComponent(doorId)),
        body: {
          'open': ?open,
          'locked': ?locked,
          'expectedRevision': ?expectedRevision,
          'commandId': ?commandId,
        },
        retryAuthentication: false,
      );
      final raw = json['doorState'];
      final state = raw == null
          // 权限拒绝同样携带 door-state；避免把它误当成门已打开。
          ? WorldDoorState.fromJson(json)
          : WorldDoorState.fromJson(raw);
      // R3/W3：延迟关门时宿主在 doorState 内带 pendingClose，并在顶层冗余给出
      // deferred/pendingClose；只回顶层（或旧中间版本）时也按 pendingClose 处理。
      final deferred = json['deferred'] == true || json['pendingClose'] == true;
      if (deferred && !state.pendingClose) {
        return WorldDoorState(
          doorId: state.doorId,
          state: state.state,
          revision: state.revision,
          pendingClose: true,
          reason: state.reason,
        );
      }
      return state;
    } on HostRequestException catch (error) {
      // 门权限被拒：HTTP 错误体会被网络层收敛；这里只表现「锁着」的状态，
      // 不假装开成功，也不回显任何正文。
      if (error.failure.code == FailureCode.forbidden) {
        final reason = error.failure.details['reason'];
        return WorldDoorState(
          doorId: doorId,
          state: 'locked',
          reason: reason is String ? reason : error.failure.message,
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

  /// R3/W5 固定交互动作：`POST /world/spaces/{spaceId}/interactions`。
  ///
  /// `commandId` 是幂等键（同 id 同 body 重放返回首次结果 + `duplicate:true`；
  /// 同 id 异 body → 409 `command_reused`），因此有副作用、认证过期时不重放。
  /// `slotId` 是页面的槽位提示：PR1 当前请求体白名单不含该字段（宿主按其权威
  /// 目录推导槽位），因此默认**不随 HTTP 请求发送**；宿主路由开始接受并回显
  /// `slotId` 后，把 [sendSlotId] 置 true 即原样上送。
  ///
  /// 返回统一回执：宿主成功或带机器可读 `reason` 的拒绝都解析为
  /// [WorldInteractReceipt]；没有机器可读正文的传输/协议失败原样抛出，由调用方
  /// 按「宿主没有回应」处理。
  Future<WorldInteractReceipt> interact({
    required String spaceId,
    required String commandId,
    required String action,
    required String objectId,
    String? slotId,
    int? expectedObjectRevision,
    int? layoutVersion,
    WorldInteractTarget? target,
    bool sendSlotId = false,
  }) async {
    final id = _spaceId(spaceId);
    if (!_isBoundedId(commandId)) {
      throw const FormatException('交互幂等键非法');
    }
    if (!WorldInteractActions.all.contains(action)) {
      throw const FormatException('交互动作非法');
    }
    if (!_worldObjectIdPattern.hasMatch(objectId)) {
      throw const FormatException('交互物件标识非法');
    }
    if (slotId != null && !_worldSlotIdPattern.hasMatch(slotId)) {
      throw const FormatException('交互槽位标识非法');
    }
    if (expectedObjectRevision != null && expectedObjectRevision < 0) {
      throw const FormatException('物件版本非法');
    }
    if (layoutVersion != null && layoutVersion < 0) {
      throw const FormatException('布局版本非法');
    }
    try {
      final json = await connection.request(
        'POST',
        Routes.worldInteractions.replaceFirst(
          '{spaceId}',
          Uri.encodeComponent(id),
        ),
        body: {
          'commandId': commandId,
          'action': action,
          'objectId': objectId,
          if (sendSlotId && slotId != null) 'slotId': slotId,
          'expectedObjectRevision': ?expectedObjectRevision,
          'layoutVersion': ?layoutVersion,
          if (target != null) 'target': target.toJson(),
        },
        retryAuthentication: false,
      );
      try {
        return WorldInteractReceipt._fromSuccess(json);
      } on FormatException {
        throw const FormatException('交互响应无效');
      }
    } on HostRequestException catch (error) {
      final details = error.failure.details;
      final reason = details['reason'];
      if (reason is! String || !_worldInteractReasons.contains(reason)) {
        rethrow;
      }
      try {
        return WorldInteractReceipt._fromFailure(
          commandId: commandId,
          action: action,
          objectId: objectId,
          reason: reason,
          details: details,
        );
      } on FormatException {
        throw const FormatException('交互拒绝响应无效');
      }
    }
  }

  /// R3/W5 交互 claim 续租：`POST /world/spaces/{spaceId}/interactions/heartbeat`。
  ///
  /// [claimIds] 为 null 表示续租本人全部活跃 claim 并返回清单（用于重连/重入
  /// 后发现当前占用）；非 null 时必须 1–16 个合法 claim id。宿主以 409
  /// `claim_expired` 拒绝时返回 `expired=true` 的回执；其余失败抛出。
  Future<WorldInteractHeartbeat> interactHeartbeat({
    required String spaceId,
    List<String>? claimIds,
  }) async {
    final id = _spaceId(spaceId);
    if (claimIds != null) {
      if (claimIds.isEmpty || claimIds.length > 16) {
        throw const FormatException('交互 claim 列表非法');
      }
      for (final claimId in claimIds) {
        if (!_isBoundedId(claimId)) {
          throw const FormatException('交互 claim 列表非法');
        }
      }
    }
    try {
      final json = await connection.request(
        'POST',
        Routes.worldInteractHeartbeat.replaceFirst(
          '{spaceId}',
          Uri.encodeComponent(id),
        ),
        body: {'claimIds': ?claimIds},
        retryAuthentication: false,
      );
      try {
        return WorldInteractHeartbeat.fromJson(json);
      } on FormatException {
        throw const FormatException('心跳响应无效');
      }
    } on HostRequestException catch (error) {
      final details = error.failure.details;
      final reason = details['reason'];
      if (error.failure.code == FailureCode.conflict &&
          reason == 'claim_expired') {
        final rawVersion = details['layoutVersion'];
        if (rawVersion != null && (rawVersion is! int || rawVersion < 0)) {
          throw const FormatException('心跳响应无效');
        }
        return WorldInteractHeartbeat(
          claims: const <WorldInteractClaim>[],
          layoutVersion: rawVersion as int?,
          expired: true,
        );
      }
      rethrow;
    }
  }

  /// R3/W5 启动恢复快照：`GET /world/spaces/{spaceId}/recovery`。
  ///
  /// 只返回调用者本人信息（`self`/`endedVisitIds`/`journeys`）与空间代次；
  /// owner 或曾在该空间有拜访/presence 记录者可读，其余 404 不泄露存在性。
  Future<WorldSpaceRecovery> recovery(String spaceId) async {
    final id = _spaceId(spaceId);
    try {
      final json = await connection.request(
        'GET',
        Routes.worldSpaceRecovery.replaceFirst(
          '{spaceId}',
          Uri.encodeComponent(id),
        ),
      );
      try {
        return WorldSpaceRecovery.fromJson(json);
      } on FormatException {
        throw const FormatException('恢复快照响应无效');
      }
    } on FormatException {
      throw const FormatException('恢复快照响应无效');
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
    if (displayName != null &&
        displayName.length > VrmPublicLimits.maxDisplayNameLength) {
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
      if (draft.assetId != assetId) {
        throw const FormatException('公开 VRM 初始化响应无效');
      }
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
        Routes.vrmAssetComplete.replaceFirst(
          '{assetId}',
          Uri.encodeComponent(assetId),
        ),
        body: {'sha256': sha256, 'sizeBytes': sizeBytes},
        retryAuthentication: false,
      );
      return VrmPublicAsset.fromJson(json);
    } on FormatException {
      throw const FormatException('公开 VRM 完成响应无效');
    }
  }

  Future<void> abortPublicVrmDraft(String assetId) async {
    if (!VrmPublicLimits.validAssetId(assetId)) {
      throw const FormatException('Invalid asset id');
    }
    final asset = Routes.vrmAsset.replaceFirst(
      '{assetId}',
      Uri.encodeComponent(assetId),
    );
    await connection.request(
      'DELETE',
      '$asset/draft',
      retryAuthentication: false,
      allowEmptySuccess: true,
    );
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
      Routes.vrmAssetVisibility.replaceFirst(
        '{assetId}',
        Uri.encodeComponent(assetId),
      ),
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
        Routes.vrmAssetBytes.replaceFirst(
          '{assetId}',
          Uri.encodeComponent(assetId),
        ),
        query: {'owner': ownerId},
        maxResponseBytes: maxResponseBytes,
      );
      final data = json['dataBase64'];
      if (data is! String) {
        throw const VrmDownloadException(
          VrmDownloadFailure.protocol,
          '好友 VRM 下载响应无效',
        );
      }
      try {
        return base64Decode(data);
      } on FormatException {
        throw const VrmDownloadException(
          VrmDownloadFailure.protocol,
          '好友 VRM 下载响应无效',
        );
      }
    } on HostRequestException catch (error) {
      if (error.failure.code == FailureCode.notFound) return null;
      throw VrmDownloadException(
        VrmDownloadFailure.unavailable,
        error.toString(),
      );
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
    String? transfer,
    bool cancel = false,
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
        query: {
          'owner': ownerId,
          'transfer': ?transfer,
          if (cancel) 'cancel': '1',
        },
        maxResponseBytes: VrmPublicLimits.chunkBytes,
        idleTimeout: vrmChunkIdleTimeout,
        cancellation: stop,
        onHeaders: (headers) {
          final contentType = (headers['content-type'] ?? '').toLowerCase();
          if (!contentType.startsWith('application/octet-stream')) {
            throw const VrmDownloadException(
              VrmDownloadFailure.protocol,
              '好友 VRM 分块响应类型无效',
            );
          }
          offset = int.tryParse(headers['x-vrm-offset'] ?? '') ?? -1;
          total = int.tryParse(headers['x-vrm-size'] ?? '') ?? -1;
          chunkSha = headers['x-vrm-chunk-sha256'] ?? '';
          if (offset < 0 ||
              total <= 0 ||
              !VrmPublicLimits.validSha256(chunkSha)) {
            throw const VrmDownloadException(
              VrmDownloadFailure.protocol,
              '好友 VRM 分块响应头无效',
            );
          }
          final claimed = headers['x-vrm-sha256'];
          if (claimed != null && !VrmPublicLimits.validSha256(claimed)) {
            throw const VrmDownloadException(
              VrmDownloadFailure.protocol,
              '好友 VRM 资产摘要无效',
            );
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
      throw VrmDownloadException(
        VrmDownloadFailure.unavailable,
        error.toString(),
      );
    } on TimeoutException catch (error) {
      throw VrmDownloadException(VrmDownloadFailure.timeout, error.message);
    } on HttpException catch (error) {
      throw VrmDownloadException(
        cancellation?.isCancelled == true
            ? VrmDownloadFailure.cancelled
            : VrmDownloadFailure.network,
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
