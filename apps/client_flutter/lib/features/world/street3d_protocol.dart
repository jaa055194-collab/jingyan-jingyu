/// The app's half of the 3D street bridge, PROTOCOL.md v1.9 in
/// packages/jingyu_street3d_web: builds the envelopes the page expects and
/// reads the ones it posts. Pure Dart; web/src/protocol.js is the page's half.
library;

import 'dart:convert';
import 'dart:math' as math;

import '../../net/world_api.dart';

const street3dProtocolVersion = '1.9';
const street3dMaxSpaces = 12;
const street3dMaxResidents = 8;
const street3dMaxResidentsPerMessage = 32;
const street3dMaxMessageBytes = 256 * 1024;

/// R3/W5 交互物对象上限（与协议包 `maxWorldSnapshotObjects`/页面一致）。
const street3dMaxObjects = 96;

/// R3/W5 访客内景允许的交互范围：门/灯/座椅，绝不含 `item`（拿放）。
const List<String> street3dVisitorInteractions = ['door', 'light', 'seat'];

/// R3/W5 固定交互动作与状态枚举（与页面/宿主共用）。
const Set<String> street3dInteractActions = {
  'light.toggle',
  'seat.sit',
  'seat.stand',
  'item.pick',
  'item.place',
};
const Set<String> street3dObjectStates = {
  'on',
  'off',
  'available',
  'occupied',
  'placed',
  'held',
};
const Set<String> street3dInteractReasons = {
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
  // 客户端侧终态原因（断线/暂停/重载/离线/无宿主回应）；与宿主原因共用一张
  // 文案表，`interact-state.reason` 页面只校验非空 ≤64。
  'timeout',
  'disconnect',
  'pause',
  'reload',
  'offline',
};

/// R3/W5 统一拒绝/中断文案表（与页面 `objects.js` 的 REASON_TEXT 同口径）。
///
/// 交互回执、门锁、拜访/进入拒绝、断线/暂停/重载/重启提示都走这一张表，避免
/// 各入口自造文案。未知原因回退到 [fallback]。
String street3dReasonText(
  String? reason, {
  String fallback = '现在不能这样做',
}) =>
    switch (reason) {
      'seat_occupied' => '这个座位刚有人坐下',
      'item_held' => '有人正拿着它',
      'object_in_use' => '动作进行中，请稍候',
      'already_seated' => '已经坐下了',
      'not_seated' => '现在没有坐着',
      'not_holding' => '手里没有这个物件',
      'stale_object_revision' => '状态已变化，请重试',
      'stale_layout' => '房间布局已变化，请重试',
      'wrong_room' => '物件不在这个房间',
      'too_far' => '离得太远',
      'out_of_room' ||
      'furniture_collision' ||
      'door_zone_blocked' ||
      'object_overlap' ||
      'no_landing' ||
      'room_not_found' => '这里放不下',
      'object_not_found' => '找不到这个物件',
      'claim_expired' => '占用已过期，请重试',
      'command_reused' => '操作已失效，请重试',
      'forbidden' => '没有权限做这个动作',
      'indoor_requires_invitation' => '需要主人邀请才能进入',
      'blocked' => '已没有互动权限',
      'host_absent' => '主人不在，稍后再试',
      'timeout' => '宿主没有回应，请重试',
      'pause' => '已暂停，动作已取消',
      'disconnect' => '连接中断，位置已冻结；30 秒内可重连',
      'reload' => '页面重载，动作已取消',
      'host_restart' => '宿主已重启，已回到安全点',
      'door_locked' => '门已上锁',
      'offline' => '离线只读：物件互动已停用',
      _ => fallback,
    };

/// The page cuts longer name tags, so they are cut here first.
const street3dMaxLabelLength = 32;

/// W6 capture mode: both 3D entries send `statsIntervalMs = 1000` while
/// telemetry capture is enabled; the release default is 0 (no stats frames).
const street3dTelemetryIntervalMs = 1000;

/// Newest performance window kept by the in-memory telemetry buffer.
const street3dTelemetryWindowLimit = 120;

/// Plots on the street. A space without a slot in 0..11 gets one from the page.
const street3dSlotCount = 12;

final _idPattern = RegExp(r'^[A-Za-z0-9_-]{1,64}$');
final _objectIdPattern = RegExp(r'^[A-Za-z0-9_.:-]{1,64}$');
final _slotIdPattern = RegExp(r'^[A-Za-z0-9_.:@-]{1,64}$');

/// Whether [id] can name a space or a resident on the page.
bool isStreet3DId(String id) => _idPattern.hasMatch(id);

/// Room and furniture IDs come from host layouts, which allow any bounded text
/// rather than the street's ASCII id pattern. Keep the bridge, the visible room
/// list and the renderer on one non-empty, bounded, control-free rule.
bool isHomeRenderableId(String id) =>
    id.isNotEmpty &&
    id.length <= 64 &&
    !id.codeUnits.any((unit) => unit < 0x20 || unit == 0x7f);

/// [text] trimmed and cut to [street3dMaxLabelLength] characters; null when
/// nothing is left.
String? street3dLabel(String? text) {
  final trimmed = text?.trim();
  if (trimmed == null || trimmed.isEmpty) return null;
  final runes = trimmed.runes.toList();
  if (runes.length <= street3dMaxLabelLength) return trimmed;
  return String.fromCharCodes(runes.take(street3dMaxLabelLength));
}

/// How a villa's owner relates to the signed-in account.
enum Street3DRelation {
  self('self'),
  ownAi('own_ai'),
  friend('friend'),
  other('other');

  const Street3DRelation(this.wire);
  final String wire;
}

/// How a resident relates to the signed-in account. It decides who stays on
/// screen when more than the page's limit are around.
enum Street3DRole {
  self('self'),
  ownAi('own_ai'),
  friend('friend'),
  visitor('visitor'),
  other('other');

  const Street3DRole(this.wire);
  final String wire;
}

/// How much of a layout goes into a layout message.
enum _Detail { full, rooms, count }

/// One villa: the host's layout of a space plus where and how the street
/// shows it.
class Street3DSpace {
  const Street3DSpace({
    required this.layout,
    this.slot,
    this.label,
    this.relation = Street3DRelation.other,
    this.displayVersion,
  });

  final WorldSpaceLayout layout;
  final int? slot;
  final String? label;
  final Street3DRelation relation;

  /// Monotonic version shown to the page; the page only rebuilds a villa when
  /// this strictly increases. Null falls back to [layout.version].
  final int? displayVersion;

  /// The layout as GET /world/spaces/{spaceId}/layout serves it, plus the
  /// street fields slot, label and relation.
  Map<String, Object?> toJson() => _json(_Detail.full);

  Map<String, Object?> _json(_Detail detail) {
    final slot = this.slot;
    final label = street3dLabel(this.label);
    return {
      'spaceId': layout.spaceId,
      'version': displayVersion ?? layout.version,
      'style': layout.style,
      'mainColor': layout.mainColor,
      'rooms': [
        for (final room in layout.rooms)
          if (detail == _Detail.count)
            {'roomId': room.roomId}
          else
            {
              'roomId': room.roomId,
              'name': room.name,
              'furniture': [
                if (detail == _Detail.full)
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
      'updatedAt': layout.updatedAt.toUtc().toIso8601String(),
      if (slot != null && slot >= 0 && slot < street3dSlotCount) 'slot': slot,
      'label': ?label,
      'relation': relation.wire,
    };
  }
}

/// One resident's position, in the plot coordinates of its space.
class Street3DResident {
  const Street3DResident({
    required this.record,
    this.label,
    this.role = Street3DRole.other,
  });

  final WorldPresenceRecord record;
  final String? label;
  final Street3DRole role;

  Map<String, Object?> toJson() {
    final label = street3dLabel(this.label);
    return {
      'residentId': record.residentId,
      if (role == Street3DRole.friend && record.publicVrm != null)
        'publicVrm': record.publicVrm,
      'spaceId': record.spaceId,
      'x': record.x,
      'y': record.y,
      'z': record.z,
      'motion': record.motion,
      'updatedAt': record.updatedAt.toUtc().toIso8601String(),
      'label': ?label,
      'role': role.wire,
    };
  }
}

/// Builds host -> page envelopes {v: 1, type, id, ts, payload} as JSON text.
class Street3DHostMessages {
  Street3DHostMessages({DateTime Function()? clock})
    : _clock = clock ?? DateTime.now;

  final DateTime Function() _clock;
  int _sequence = 0;

  /// Answers the page's hello. Values outside the protocol's ranges become
  /// the nearest allowed one.
  ///
  /// [walk] turns on PROTOCOL.md v1.4's optional local-player reporting: the
  /// page then sends `input` intents and accepts `player` corrections. Old
  /// pages ignore the unknown key; old hosts never set it (defaults to false).
  ///
  /// W6 (protocol 1.8): [quality] accepts the explicit `low` / `mid` / `high`
  /// tiers and maps unknown values to `high`. [adaptiveResolution] is always
  /// sent; W6 hosts pass false so the tier alone decides the pixel ratio and
  /// the adaptive render-scale ladder is never entered. [statsIntervalMs]
  /// stays 0 (no stats) or >= 1000; capture mode passes 1000.
  String helloAck({
    String theme = 'light',
    String quality = 'high',
    int maxResidents = street3dMaxResidents,
    int statsIntervalMs = 0,
    bool walk = false,
    bool adaptiveResolution = false,
    bool interactions = false,
  }) => _encode('hello-ack', {
    'v': street3dProtocolVersion,
    'config': {
      'theme': _mode(theme),
      'quality': switch (quality) {
        'low' => 'low',
        'mid' => 'mid',
        _ => 'high',
      },
      'maxResidents': math.min(math.max(maxResidents, 1), street3dMaxResidents),
      'statsIntervalMs': statsIntervalMs <= 0
          ? 0
          : math.max(statsIntervalMs, street3dTelemetryIntervalMs),
      'adaptiveResolution': adaptiveResolution,
      // W5：只有在线且宿主具备固定交互能力时才开启物件互动；页面在 false 时
      // 禁用互动并提示「当前版本不支持物件互动」。显式写出（含 false），与
      // adaptiveResolution 同口径，旧页面忽略未知键。
      'interactions': interactions,
      if (walk) 'walk': true,
    },
  });

  /// v1.4 optional `player`: the host-authoritative position of the local
  /// player in street coordinates. [seq] echoes the accepted intent so the
  /// page can drop stale corrections; x/z must be finite.
  ///
  /// W3: [indoor]/[cellId] mark an interior correction. x/z are then room-local
  /// and [cellId] is the host-authoritative current cell; street corrections
  /// omit both keys so old pages see the v1.4 shape.
  String player({
    required int seq,
    required double x,
    required double z,
    double? yaw,
    bool indoor = false,
    String? cellId,
  }) {
    if (seq < 0 ||
        !x.isFinite ||
        !z.isFinite ||
        (yaw != null && !yaw.isFinite)) {
      throw const FormatException('player payload is invalid');
    }
    if (cellId != null && !isHomeRenderableId(cellId)) {
      throw ArgumentError('player cellId is not a bounded home id');
    }
    return _encode('player', {
      'seq': seq,
      'x': x,
      'z': z,
      'yaw': ?yaw,
      if (indoor) 'indoor': true,
      'cellId': ?cellId,
    });
  }

  /// v1.6 optional `door-state`: the host's authoritative state for one door.
  /// [reason] is optional and bounded to 120 UTF-16 code units.
  ///
  /// W3: [revision] is the host door object's monotonic version; the page drops
  /// a door-state whose revision is older than the last applied one.
  /// [pendingClose] tells the page the host keeps the door open because the
  /// doorway is still occupied. Both keys are omitted when not supplied.
  String doorState({
    required String doorId,
    required String state,
    String? reason,
    int? revision,
    bool? pendingClose,
  }) {
    if (!isHomeRenderableId(doorId)) {
      throw ArgumentError('doorId is not a bounded home id');
    }
    if (state != 'open' && state != 'closed' && state != 'locked') {
      throw ArgumentError('unknown door state $state');
    }
    if (reason != null && reason.length > 120) {
      throw ArgumentError('door reason is longer than 120 characters');
    }
    if (revision != null && revision < 0) {
      throw ArgumentError('door revision is negative');
    }
    return _encode('door-state', {
      'doorId': doorId,
      'state': state,
      'reason': ?reason,
      'revision': ?revision,
      'pendingClose': ?pendingClose,
    });
  }

  /// v1.9 `interact-state`：一次页面固定动作请求的终态回执。
  ///
  /// 页面只按匹配的 `requestId` 落座/持物/移动；`status` 为 `completed` 或
  /// `rejected`。`objectRevision`/`layoutVersion` 是页面校验旧回包的最低要求；
  /// `generation`/`controlGen` 让页面丢弃旧代次的迟到回包。[reason] 取统一
  /// 原因码（见 [street3dReasonText]）。
  String interactState({
    String? requestId,
    required String commandId,
    required String action,
    required String objectId,
    required String status,
    String? reason,
    String? state,
    required int objectRevision,
    String? claimId,
    String? slotId,
    WorldInteractLanding? landing,
    required int layoutVersion,
    int? generation,
    int? controlGen,
  }) {
    if (requestId != null && !isHomeRenderableId(requestId)) {
      throw ArgumentError('interact-state requestId is not a bounded home id');
    }
    if (!isHomeRenderableId(commandId)) {
      throw ArgumentError('interact-state commandId is not a bounded home id');
    }
    if (!street3dInteractActions.contains(action)) {
      throw ArgumentError('unknown interact action $action');
    }
    if (!_objectIdPattern.hasMatch(objectId)) {
      throw ArgumentError('interact-state objectId is invalid');
    }
    if (status != 'completed' && status != 'rejected') {
      throw ArgumentError('unknown interact status $status');
    }
    if (reason != null &&
        (reason.isEmpty ||
            reason.length > 64 ||
            !street3dInteractReasons.contains(reason))) {
      throw ArgumentError('unknown interact reason $reason');
    }
    if (state != null && !street3dObjectStates.contains(state)) {
      throw ArgumentError('unknown object state $state');
    }
    if (objectRevision < 0 || layoutVersion < 0) {
      throw ArgumentError('negative revision');
    }
    if (claimId != null && !isHomeRenderableId(claimId)) {
      throw ArgumentError('interact-state claimId is invalid');
    }
    if (slotId != null && !_slotIdPattern.hasMatch(slotId)) {
      throw ArgumentError('interact-state slotId is invalid');
    }
    if (generation != null && generation < 0) {
      throw ArgumentError('negative interaction generation');
    }
    if (controlGen != null && controlGen < 0) {
      throw ArgumentError('negative control generation');
    }
    if (status == 'completed' && state == null) {
      throw ArgumentError('completed interact-state needs a state');
    }
    if (status == 'rejected' && reason == null) {
      throw ArgumentError('rejected interact-state needs a reason');
    }
    return _encode('interact-state', {
      'requestId': ?requestId,
      'commandId': commandId,
      'action': action,
      'objectId': objectId,
      'status': status,
      'reason': ?reason,
      'state': ?state,
      'objectRevision': objectRevision,
      'claimId': ?claimId,
      'slotId': ?slotId,
      'landing': ?landing?.toJson(),
      'layoutVersion': layoutVersion,
      'generation': ?generation,
      'controlGen': ?controlGen,
    });
  }

  /// v1.9 `object-state`：交互物全量快照（任何对象变化/恢复后下发）。
  ///
  /// 页面按 `generation`/`layoutVersion` 整帧丢弃旧快照，并按每个对象的
  /// `revision` 防止单对象回退。空列表是合法的权威清空（例如恢复后无物件）。
  String objectState({
    required List<WorldObjectState> objects,
    required int layoutVersion,
    required int generation,
  }) {
    if (layoutVersion < 0 || generation < 0) {
      throw ArgumentError('negative object-state generation');
    }
    // 超限或非法项在边界拒绝，绝不把半成品发给页面；调用方负责裁剪。
    if (objects.length > street3dMaxObjects) {
      throw ArgumentError('object-state has too many objects');
    }
    final json = _encode('object-state', {
      'layoutVersion': layoutVersion,
      'generation': generation,
      'objects': [for (final object in objects) object.toJson()],
    });
    if (utf8.encode(json).length > street3dMaxMessageBytes) {
      throw ArgumentError('object-state is larger than 256 KiB');
    }
    return json;
  }

  /// The whole street; the page removes villas missing from it. The first
  /// [street3dMaxSpaces] spaces with a valid, unrepeated id go out. A message
  /// over [street3dMaxMessageBytes] is sent without furniture (v1 pages only
  /// count rooms), and if it is still too large, with bare room ids.
  String layout(List<Street3DSpace> spaces) {
    final seen = <String>{};
    final kept = [
      for (final space in spaces)
        if (isStreet3DId(space.layout.spaceId) &&
            seen.add(space.layout.spaceId))
          space,
    ].take(street3dMaxSpaces).toList();
    final envelope = _envelope('layout');
    var json = '';
    for (final detail in _Detail.values) {
      envelope['payload'] = {
        'spaces': [for (final space in kept) space._json(detail)],
      };
      json = jsonEncode(envelope);
      if (utf8.encode(json).length <= street3dMaxMessageBytes) break;
    }
    return json;
  }

  /// A full snapshot of the residents in the street's spaces; the page
  /// removes the ones missing from it. [t] must grow with every presence
  /// message of a page session. Residents with valid, unrepeated ids go out.
  /// Over [street3dMaxResidentsPerMessage], the ones kept are the account
  /// itself, then its AIs, then the most recently updated, as PROTOCOL.md
  /// ranks them; the host does not know where the page's camera is.
  String presence(int t, List<Street3DResident> residents) {
    final seen = <String>{};
    final valid = [
      for (final resident in residents)
        if (isStreet3DId(resident.record.residentId) &&
            isStreet3DId(resident.record.spaceId) &&
            seen.add(resident.record.residentId))
          resident,
    ];
    if (valid.length > street3dMaxResidentsPerMessage) valid.sort(_byPriority);
    return _encode('presence', {
      't': t,
      'residents': [
        for (final resident in valid.take(street3dMaxResidentsPerMessage))
          resident.toJson(),
      ],
    });
  }

  /// Self, then own AIs, then the newest update, then residentId. The ids are
  /// unrepeated, so the order is total and the sort needs no stability.
  static int _byPriority(Street3DResident a, Street3DResident b) {
    int rank(Street3DRole role) => switch (role) {
      Street3DRole.self => 0,
      Street3DRole.ownAi => 1,
      _ => 2,
    };
    final byRole = rank(a.role).compareTo(rank(b.role));
    if (byRole != 0) return byRole;
    final byTime = b.record.updatedAt.compareTo(a.record.updatedAt);
    if (byTime != 0) return byTime;
    return a.record.residentId.compareTo(b.record.residentId);
  }

  /// W3 optional `home-presence`: the host-authoritative residents of the
  /// interior currently on screen. Unlike the exterior `presence` message this
  /// keeps plot-local coordinates and carries the residents the host admitted
  /// to this home (self, own AIs and admitted visitors); [t] grows with every
  /// message of a page session so the page can drop stale frames.
  String homePresence(int t, List<Street3DResident> residents, {Set<String>? readyOwners}) {
    if (readyOwners != null) {
      final envelope = jsonDecode(homePresence(t, residents)) as Map;
      for (final row in envelope['payload']['residents'] as List) {
        if (!readyOwners.contains(row['residentId'])) row.remove('publicVrm');
      }
      return jsonEncode(envelope);
    }
    final seen = <String>{};
    final valid = [
      for (final resident in residents)
        if (isStreet3DId(resident.record.residentId) &&
            isStreet3DId(resident.record.spaceId) &&
            seen.add(resident.record.residentId))
          resident,
    ];
    if (valid.length > street3dMaxResidentsPerMessage) valid.sort(_byPriority);
    return _encode('home-presence', {
      't': t,
      'residents': [
        for (final resident in valid.take(street3dMaxResidentsPerMessage))
          resident.toJson(),
      ],
    });
  }

  /// Enters a real interior scene for [selfId]. Unlike the street's exterior
  /// layout message, this always carries full room and furniture data. The
  /// protocol is a second privacy boundary: friends, visitors, other spaces and
  /// duplicate residents are never sent to the home renderer.
  ///
  /// v1.7 optional [doors]: the host-authoritative door objects for the home,
  /// sent atomically with the scene so every (re-)entry restores doors without
  /// a separate race-prone message. The page validates them with the same
  /// door-state rules; later changes still go out as individual `door-state`.
  String home({
    Set<String>? readyOwners,
    required String selfId,
    required WorldSpaceLayout layout,
    required List<Street3DResident> residents,
    bool localDefault = false,
    String? roomId,
    List<WorldDoorState> doors = const <WorldDoorState>[],
    List<WorldObjectState> objects = const <WorldObjectState>[],
    WorldSafePoint? safePoint,
    int? layoutVersion,
    int? generation,
    int? epoch,
    int? controlGen,
    String? hostSpaceId,
    String? viewerId,
    List<String>? allowedInteractions,
    String? hostLabel,
  }) {
    // R3/W5：经授权的访客室内载荷。只有三个访客字段同时给出才按访客处理；
    // 自宅（relation=self）仍必须是本人空间，且不得夹带访客字段。
    final visitor =
        hostSpaceId != null || viewerId != null || allowedInteractions != null;
    List<String>? scopes;
    if (visitor) {
      if (!isStreet3DId(selfId) ||
          viewerId != selfId ||
          hostSpaceId == null ||
          !isStreet3DId(hostSpaceId) ||
          hostSpaceId != layout.spaceId ||
          hostSpaceId == selfId) {
        throw ArgumentError('visitor home needs viewerId and the authorized space');
      }
      if (allowedInteractions == null || allowedInteractions.isEmpty) {
        throw ArgumentError('visitor home needs allowedInteractions');
      }
      final seenScopes = <String>{};
      scopes = [
        for (final scope in allowedInteractions)
          if (seenScopes.add(scope)) scope,
      ];
      if (scopes.any(
        (scope) => scope != 'door' && scope != 'light' && scope != 'seat',
      )) {
        // 访客不得拿放（item）；页面/宿主同样拒绝。
        throw ArgumentError('visitor allowedInteractions must be door/light/seat');
      }
    } else if (!isStreet3DId(selfId) || layout.spaceId != selfId) {
      throw ArgumentError('home layout must belong to selfId');
    }
    if (layoutVersion != null && layoutVersion < 0) {
      throw ArgumentError('home layoutVersion is negative');
    }
    if (generation != null && generation < 0) {
      throw ArgumentError('home generation is negative');
    }
    if (epoch != null && epoch < 0) {
      throw ArgumentError('home epoch is negative');
    }
    if (controlGen != null && controlGen < 0) {
      throw ArgumentError('home controlGen is negative');
    }
    final renderable = renderableHomeLayout(layout);
    if (roomId != null &&
        !renderable.rooms.any((room) => room.roomId == roomId)) {
      throw ArgumentError('home roomId must exist in the own layout');
    }
    final seen = <String>{};
    const ownRoles = {Street3DRole.self, Street3DRole.ownAi};
    const visitorRoles = {
      Street3DRole.self,
      Street3DRole.ownAi,
      Street3DRole.friend,
      Street3DRole.visitor,
    };
    final allowedRoles = visitor ? visitorRoles : ownRoles;
    final keptResidents = [
      for (final resident in residents)
        if (allowedRoles.contains(resident.role) &&
            resident.record.spaceId == layout.spaceId &&
            isStreet3DId(resident.record.residentId) &&
            seen.add(resident.record.residentId))
          resident,
    ].take(street3dMaxResidents).toList(growable: false);
    // Same bounds as the page's home.doors reader: renderable, unique ids.
    final seenDoors = <String>{};
    final keptDoors = [
      for (final door in doors)
        if (isHomeRenderableId(door.doorId) && seenDoors.add(door.doorId)) door,
    ].take(64).toList(growable: false);
    // R3/W5 对象全量：≤96，唯一 objectId；页面按 generation/layoutVersion 应用。
    final seenObjects = <String>{};
    final keptObjects = [
      for (final object in objects)
        if (isHomeRenderableId(object.objectId) &&
            isHomeRenderableId(object.roomId) &&
            seenObjects.add(object.objectId))
          object,
    ].take(street3dMaxObjects).toList(growable: false);
    if (safePoint != null &&
        (!safePoint.x.isFinite ||
            !safePoint.z.isFinite ||
            (safePoint.yaw != null && !safePoint.yaw!.isFinite))) {
      throw ArgumentError('home safePoint is not finite');
    }
    final space = Street3DSpace(
      layout: renderable,
      label: visitor
          ? (hostLabel ?? '好友的家')
          : (localDefault ? '本机默认自宅（未保存）' : '我的家'),
      relation: visitor ? Street3DRelation.friend : Street3DRelation.self,
    );
    final json = _encode('home', {
      'space': space.toJson(),
      'residents': [for (final resident in keptResidents) (resident.toJson()..removeWhere((key, _) => key == 'publicVrm' && readyOwners?.contains(resident.record.residentId) != true))],
      if (keptDoors.isNotEmpty)
        'doors': [
          for (final door in keptDoors)
            {
              'doorId': door.doorId,
              'state': door.state,
              if (door.reason != null) 'reason': door.reason,
              'revision': door.revision,
              if (door.pendingClose) 'pendingClose': true,
            },
        ],
      // W5 additive：只有调用方给出对象/版本时才写出，旧自宅形状保持不变。
      if (keptObjects.isNotEmpty || layoutVersion != null || generation != null)
        'objects': [for (final object in keptObjects) object.toJson()],
      if (safePoint != null) 'safePoint': safePoint.toJson(),
      'layoutVersion': ?layoutVersion,
      'generation': ?generation,
      'epoch': ?epoch,
      'controlGen': ?controlGen,
      if (visitor) 'viewerId': selfId,
      if (visitor) 'hostSpaceId': hostSpaceId,
      if (visitor) 'allowedInteractions': scopes,
      'localDefault': localDefault,
      'roomId': ?roomId,
    });
    if (utf8.encode(json).length > street3dMaxMessageBytes) {
      throw ArgumentError('home layout is larger than 256 KiB');
    }
    return json;
  }

  static WorldSpaceLayout renderableHomeLayout(WorldSpaceLayout layout) {
    final rooms = <WorldRoomLayout>[];
    final roomIds = <String>{};
    for (final room in layout.rooms) {
      if (!isHomeRenderableId(room.roomId) || !roomIds.add(room.roomId)) {
        continue;
      }
      final itemIds = <String>{};
      final furniture = <WorldFurniturePlacement>[];
      for (final item in room.furniture) {
        if (isHomeRenderableId(item.itemId) && itemIds.add(item.itemId)) {
          furniture.add(item);
        }
      }
      rooms.add(
        WorldRoomLayout(
          roomId: room.roomId,
          name: room.name,
          furniture: List<WorldFurniturePlacement>.unmodifiable(furniture),
        ),
      );
    }
    if (rooms.isEmpty) {
      throw ArgumentError('home layout has no renderable room');
    }
    return WorldSpaceLayout(
      spaceId: layout.spaceId,
      version: layout.version,
      style: layout.style,
      mainColor: layout.mainColor,
      rooms: List<WorldRoomLayout>.unmodifiable(rooms),
      updatedAt: layout.updatedAt,
    );
  }

  /// Switches the existing interior to another cached room.
  String homeRoom(String roomId) {
    if (!isHomeRenderableId(roomId)) {
      throw ArgumentError('invalid home roomId');
    }
    return _encode('home-room', {'roomId': roomId});
  }

  /// Leaves the interior and restores the already cached street scene.
  String homeExit() => _encode('home-exit', const {});

  /// Stop drawing, for example while the app is in the background.
  String pause() => _encode('pause', const {});

  String resume() => _encode('resume', const {});

  String theme(String mode) => _encode('theme', {'mode': _mode(mode)});

  String focusOverview() => _encode('focus', const {'kind': 'overview'});

  String focusVilla(String spaceId) =>
      _encode('focus', {'kind': 'villa', 'id': spaceId});

  String focusResident(String residentId) =>
      _encode('focus', {'kind': 'resident', 'id': residentId});

  static String _mode(String mode) => mode == 'dark' ? 'dark' : 'light';

  String _encode(String type, Map<String, Object?> payload) =>
      jsonEncode(_envelope(type, payload));

  Map<String, Object?> _envelope(
    String type, [
    Map<String, Object?> payload = const {},
  ]) {
    _sequence += 1;
    return {
      'v': 1,
      'type': type,
      'id': 'h-$_sequence',
      'ts': _clock().millisecondsSinceEpoch,
      'payload': payload,
    };
  }
}

/// A message the page posted.
sealed class Street3DPageMessage {
  const Street3DPageMessage();

  /// Reads one page -> host envelope. Never throws: anything malformed,
  /// unknown or larger than [street3dMaxMessageBytes] becomes a
  /// [Street3DInvalidMessage].
  static Street3DPageMessage parse(String raw) {
    if (raw.length > street3dMaxMessageBytes ||
        utf8.encode(raw).length > street3dMaxMessageBytes) {
      return const Street3DInvalidMessage('message is larger than 256 KiB');
    }
    Object? envelope;
    try {
      envelope = jsonDecode(raw);
    } on FormatException {
      return const Street3DInvalidMessage('message is not JSON');
    }
    if (envelope is! Map<String, Object?>) {
      return const Street3DInvalidMessage('message is not an object');
    }
    final v = envelope['v'];
    final type = envelope['type'];
    // PROTOCOL.md: a missing payload counts as {}; the page treats null the same way.
    final payload = envelope['payload'] ?? const <String, Object?>{};
    if (v is! num || v != 1) {
      return const Street3DInvalidMessage('envelope v is not 1');
    }
    if (type is! String) {
      return const Street3DInvalidMessage('envelope type is not a string');
    }
    if (payload is! Map<String, Object?>) {
      return Street3DInvalidMessage('$type payload is not an object');
    }
    try {
      return switch (type) {
        'hello' => Street3DHello._fromPayload(payload),
        'ready' => Street3DReady._fromPayload(payload),
        'tap' => Street3DTap._fromPayload(payload),
        'input' => Street3DInput._fromPayload(payload),
        'enter-home' => Street3DEnterHome._fromPayload(payload),
        'door-interact' => Street3DDoorInteract._fromPayload(payload),
        'room-change' => Street3DRoomChange._fromPayload(payload),
        'interact' => Street3DInteract._fromPayload(payload),
        'camera' => Street3DCamera._fromPayload(payload),
        'error' => Street3DPageError._fromPayload(payload),
        'stats' => Street3DStats._fromPayload(payload),
        _ => Street3DInvalidMessage('unknown type $type'),
      };
    } on _BadField catch (bad) {
      return Street3DInvalidMessage('$type.${bad.field} is invalid');
    }
  }
}

/// The page has loaded, has a WebGL context and waits for hello-ack.
final class Street3DHello extends Street3DPageMessage {
  const Street3DHello({
    required this.version,
    required this.caps,
    required this.webgl,
  });

  factory Street3DHello._fromPayload(Map<String, Object?> payload) {
    final caps = payload['caps'];
    final renderer = payload['renderer'];
    final webgl = renderer is Map<String, Object?> ? renderer['webgl'] : null;
    return Street3DHello(
      version: _field<String>(payload, 'v'),
      caps: {
        if (caps is List<Object?>)
          for (final cap in caps)
            if (cap is String) cap,
      },
      webgl: webgl is int ? webgl : 0,
    );
  }

  /// The page's protocol version, such as '1.0'.
  final String version;
  final Set<String> caps;

  /// The WebGL version, 1 or 2; 0 when the page did not say.
  final int webgl;

  /// The page speaks protocol 1.x.
  bool get compatible => version.split('.').first == '1';
}

/// The page has drawn its first frame of the street, or redrawn it after
/// its WebGL context came back ([restored]).
final class Street3DReady extends Street3DPageMessage {
  const Street3DReady({
    required this.restored,
    required this.spaces,
    required this.residents,
  });

  factory Street3DReady._fromPayload(Map<String, Object?> payload) =>
      Street3DReady(
        restored: _field<bool>(payload, 'restored'),
        spaces: _countField(payload, 'spaces'),
        residents: _countField(payload, 'residents'),
      );

  final bool restored;
  final int spaces;
  final int residents;
}

/// A villa or a resident was tapped.
final class Street3DTap extends Street3DPageMessage {
  const Street3DTap({required this.kind, required this.id, this.spaceId});

  factory Street3DTap._fromPayload(Map<String, Object?> payload) {
    final kind = _field<String>(payload, 'kind');
    if (kind != 'villa' && kind != 'resident') throw const _BadField('kind');
    return Street3DTap(
      kind: kind,
      id: _idField(payload, 'id'),
      spaceId: _optionalIdField(payload, 'spaceId'),
    );
  }

  /// 'villa', where [id] is the spaceId, or 'resident'.
  final String kind;
  final String id;

  /// The space a tapped resident is in.
  final String? spaceId;
}

/// v1.4 optional `input`: a bounded local-player move intent.
///
/// The page sends this only when `hello-ack.config.walk` is true, at most 5Hz.
/// `move` is a ground vector in street coordinates with length 0..1 — it is
/// never an authoritative position. `pos` is the page's local prediction; the
/// app forwards neither as the authority. Unknown fields stay ignored.
///
/// W3: [indoor] marks an interior intent and [cellId] names the room cell the
/// page believes the player is in. `move` is then room-local. Both stay
/// optional so old pages keep the v1.4 shape.
final class Street3DInput extends Street3DPageMessage {
  const Street3DInput({
    required this.seq,
    required this.dx,
    required this.dz,
    this.posX,
    this.posZ,
    this.indoor = false,
    this.cellId,
  });

  factory Street3DInput._fromPayload(Map<String, Object?> payload) {
    final seq = payload['seq'];
    if (seq is! int || seq < 0) throw const _BadField('seq');
    final move = payload['move'];
    if (move is! Map<String, Object?>) throw const _BadField('move');
    final dx = move['x'];
    final dz = move['z'];
    if (dx is! num || dz is! num || !dx.isFinite || !dz.isFinite) {
      throw const _BadField('move');
    }
    final vector = math.sqrt(dx * dx + dz * dz);
    if (vector > 1 + 1e-9) throw const _BadField('move');
    final pos = payload['pos'];
    double? posX;
    double? posZ;
    if (pos != null) {
      if (pos is! Map<String, Object?>) throw const _BadField('pos');
      final rawX = pos['x'];
      final rawZ = pos['z'];
      if (rawX is! num || rawZ is! num || !rawX.isFinite || !rawZ.isFinite) {
        throw const _BadField('pos');
      }
      posX = rawX.toDouble();
      posZ = rawZ.toDouble();
    }
    final indoor = payload['indoor'];
    if (indoor != null && indoor is! bool) throw const _BadField('indoor');
    final cellId = payload['cellId'];
    if (cellId != null && (cellId is! String || !isHomeRenderableId(cellId))) {
      throw const _BadField('cellId');
    }
    return Street3DInput(
      seq: seq,
      dx: dx.toDouble(),
      dz: dz.toDouble(),
      posX: posX,
      posZ: posZ,
      indoor: indoor is bool ? indoor : false,
      cellId: cellId as String?,
    );
  }

  /// Page-local monotonic sequence; echoed back by `player`.
  final int seq;

  /// Ground vector in street coordinates, length 0..1.
  final double dx;
  final double dz;

  /// The page's local prediction, when sent.
  final double? posX;
  final double? posZ;

  /// W3: the intent is for the interior player, not the street.
  final bool indoor;

  /// W3: the room cell the page moves in; the host stays authoritative.
  final String? cellId;

  /// True when the intent means "standing still".
  bool get isStill => math.sqrt(dx * dx + dz * dz) < 0.05;
}

/// v1.6 optional `enter-home`: the player asks to enter a home through a door.
final class Street3DEnterHome extends Street3DPageMessage {
  const Street3DEnterHome({this.spaceId, this.doorId = 'front'});

  factory Street3DEnterHome._fromPayload(Map<String, Object?> payload) {
    final doorId = payload['doorId'];
    if (doorId != null && (doorId is! String || !isHomeRenderableId(doorId))) {
      throw const _BadField('doorId');
    }
    return Street3DEnterHome(
      spaceId: _optionalIdField(payload, 'spaceId'),
      doorId: doorId as String? ?? 'front',
    );
  }

  final String? spaceId;
  final String doorId;
}

/// v1.6 optional `door-interact`: request open/close/toggle of one door.
final class Street3DDoorInteract extends Street3DPageMessage {
  const Street3DDoorInteract({required this.doorId, this.open});

  factory Street3DDoorInteract._fromPayload(Map<String, Object?> payload) {
    final doorId = payload['doorId'];
    if (doorId is! String || !isHomeRenderableId(doorId)) {
      throw const _BadField('doorId');
    }
    final open = payload['open'];
    if (open != null && open is! bool) throw const _BadField('open');
    return Street3DDoorInteract(doorId: doorId, open: open as bool?);
  }

  final String doorId;
  final bool? open;
}

/// R3/W5 `interact`：页面请求一次固定动作（灯/坐/起/拿/放）。
///
/// 页面不发送 commandId：由 Flutter 生成并在重试时复用，作为宿主 HTTP 幂等键。
/// `target` 只是落点提议；`expectedObjectRevision`/`layoutVersion` 是页面看到的
/// 权威版本；`generation`/`controlGen` 是页面会话代次，用于丢弃旧代次请求。
final class Street3DInteract extends Street3DPageMessage {
  const Street3DInteract({
    required this.requestId,
    required this.action,
    required this.objectId,
    this.target,
    this.expectedObjectRevision,
    this.layoutVersion,
    this.slotId,
    this.generation,
    this.controlGen,
  });

  factory Street3DInteract._fromPayload(Map<String, Object?> payload) {
    final requestId = payload['requestId'];
    if (requestId is! String || !isHomeRenderableId(requestId)) {
      throw const _BadField('requestId');
    }
    final action = payload['action'];
    if (action is! String || !street3dInteractActions.contains(action)) {
      throw const _BadField('action');
    }
    final objectId = payload['objectId'];
    if (objectId is! String || !_objectIdPattern.hasMatch(objectId)) {
      throw const _BadField('objectId');
    }
    final rawTarget = payload['target'];
    WorldInteractTarget? target;
    if (rawTarget != null) {
      try {
        target = WorldInteractTarget.fromJson(rawTarget);
      } on FormatException {
        throw const _BadField('target');
      }
    }
    int? optionalCount(String field) {
      final raw = payload[field];
      if (raw == null) return null;
      if (raw is! int || raw < 0) throw _BadField(field);
      return raw;
    }

    final slotId = payload['slotId'];
    if (slotId != null &&
        (slotId is! String || !_slotIdPattern.hasMatch(slotId))) {
      throw const _BadField('slotId');
    }
    return Street3DInteract(
      requestId: requestId,
      action: action,
      objectId: objectId,
      target: target,
      expectedObjectRevision: optionalCount('expectedObjectRevision'),
      layoutVersion: optionalCount('layoutVersion'),
      slotId: slotId as String?,
      generation: optionalCount('generation'),
      controlGen: optionalCount('controlGen'),
    );
  }

  /// 页面会话内唯一的请求号（`req-1` 等）；回执按它匹配。
  final String requestId;

  /// `light.toggle | seat.sit | seat.stand | item.pick | item.place`。
  final String action;
  final String objectId;
  final WorldInteractTarget? target;
  final int? expectedObjectRevision;
  final int? layoutVersion;
  final String? slotId;
  final int? generation;
  final int? controlGen;
}

/// v1.6 optional `room-change`: player reports entering a different room cell.
final class Street3DRoomChange extends Street3DPageMessage {
  const Street3DRoomChange({required this.roomId});

  factory Street3DRoomChange._fromPayload(Map<String, Object?> payload) {
    final roomId = payload['roomId'];
    if (roomId is! String || !isHomeRenderableId(roomId)) {
      throw const _BadField('roomId');
    }
    return Street3DRoomChange(roomId: roomId);
  }

  final String roomId;
}

/// The camera finished flying to the overview or to one villa.
final class Street3DCamera extends Street3DPageMessage {
  const Street3DCamera({required this.mode, this.spaceId});

  factory Street3DCamera._fromPayload(Map<String, Object?> payload) {
    final mode = _field<String>(payload, 'mode');
    if (mode != 'overview' && mode != 'villa') throw const _BadField('mode');
    return Street3DCamera(
      mode: mode,
      spaceId: _optionalIdField(payload, 'spaceId'),
    );
  }

  /// 'overview' or 'villa'.
  final String mode;
  final String? spaceId;
}

/// Something went wrong in the page. A [fatal] error ends the page session.
final class Street3DPageError extends Street3DPageMessage {
  const Street3DPageError({
    required this.code,
    required this.message,
    required this.fatal,
    this.ref,
  });

  factory Street3DPageError._fromPayload(Map<String, Object?> payload) {
    final code = _field<String>(payload, 'code');
    final ref = payload['ref'];
    return Street3DPageError(
      code: code,
      message: _field<String>(payload, 'message'),
      // These two are fatal by definition, whatever the page says.
      fatal:
          payload['fatal'] == true ||
          code == 'protocol_mismatch' ||
          code == 'webgl_unavailable',
      ref: ref is String ? ref : null,
    );
  }

  final String code;
  final String message;
  final bool fatal;

  /// The id of the host message the error is about.
  final String? ref;
}

/// One page-side action round trip sample (`kind`: input, door, tap,
/// enter-home or room-change; `ms`: page submission to authoritative state
/// applied). Diagnostic only; the dual-device P95 is measured across both ends.
final class Street3DActionSample {
  const Street3DActionSample({required this.kind, required this.ms});

  final String kind;
  final double ms;

  Map<String, Object?> toJson() => {'kind': kind, 'ms': ms};
}

/// One W6 stats window (PROTOCOL.md v1.8 `stats.window`).
///
/// [frames] and [durationMs] give the 30 fps acceptance ratio
/// (`1000 * sum(frames) / sum(durationMs)` over running windows); the
/// interval fields are the stutter diagnostic (P50/P95/P99, slowest 1% mean,
/// 1% low). [intervalsUs] keeps the raw integer-microsecond submit intervals
/// so an archived sample can be recomputed offline.
final class Street3DStatsWindow {
  const Street3DStatsWindow({
    required this.frames,
    required this.durationMs,
    required this.windowSeq,
    required this.segment,
    required this.dropped,
    required this.intervalCount,
    required this.intervalsUs,
    this.fps,
    this.p50Ms,
    this.p95Ms,
    this.p99Ms,
    this.worstMs,
    this.meanMs,
    this.slow1MeanMs,
    this.low1Fps,
    this.low1Unavailable,
    this.cpuStepMeanMs,
    this.cpuStepPeakMs,
    this.callsMean,
    this.callsPeak = 0,
    this.triangles = 0,
    this.geometries = 0,
    this.textures = 0,
    this.programs = 0,
  });

  factory Street3DStatsWindow._from(Object? raw) {
    final m = _optMap(raw);
    if (m == null) {
      return const Street3DStatsWindow(
        frames: 0, durationMs: 0, windowSeq: 0, segment: 0, dropped: 0,
        intervalCount: 0, intervalsUs: <int>[],
      );
    }
    final intervals = <int>[];
    final rawIntervals = m['intervalsUs'];
    if (rawIntervals is List) {
      for (final v in rawIntervals) {
        if (v is int && v > 0 && v <= 10000000 && intervals.length < 600) {
          intervals.add(v);
        }
      }
    }
    return Street3DStatsWindow(
      frames: _optCount(m, 'frames') ?? 0,
      durationMs: _optCount(m, 'durationMs') ?? 0,
      windowSeq: _optCount(m, 'windowSeq') ?? 0,
      segment: _optCount(m, 'segment') ?? 0,
      dropped: _optCount(m, 'dropped') ?? 0,
      intervalCount: _optCount(m, 'intervalCount') ?? intervals.length,
      intervalsUs: List<int>.unmodifiable(intervals),
      fps: _optNumber(m, 'fps'),
      p50Ms: _optNumber(m, 'p50Ms'),
      p95Ms: _optNumber(m, 'p95Ms'),
      p99Ms: _optNumber(m, 'p99Ms'),
      worstMs: _optNumber(m, 'worstMs'),
      meanMs: _optNumber(m, 'meanMs'),
      slow1MeanMs: _optNumber(m, 'slow1MeanMs'),
      low1Fps: _optNumber(m, 'low1Fps'),
      low1Unavailable: _optString(m, 'low1Unavailable'),
      cpuStepMeanMs: _optNumber(m, 'cpuStepMeanMs'),
      cpuStepPeakMs: _optNumber(m, 'cpuStepPeakMs'),
      callsMean: _optNumber(m, 'callsMean'),
      callsPeak: _optCount(m, 'callsPeak') ?? 0,
      triangles: _optCount(m, 'triangles') ?? 0,
      geometries: _optCount(m, 'geometries') ?? 0,
      textures: _optCount(m, 'textures') ?? 0,
      programs: _optCount(m, 'programs') ?? 0,
    );
  }

  final int frames;
  final int durationMs;
  final int windowSeq;
  final int segment;
  final int dropped;
  final int intervalCount;
  final List<int> intervalsUs;
  final double? fps;
  final double? p50Ms;
  final double? p95Ms;
  final double? p99Ms;
  final double? worstMs;
  final double? meanMs;
  final double? slow1MeanMs;
  final double? low1Fps;
  final String? low1Unavailable;
  final double? cpuStepMeanMs;
  final double? cpuStepPeakMs;
  final double? callsMean;
  final int callsPeak;
  final int triangles;
  final int geometries;
  final int textures;
  final int programs;

  Map<String, Object?> toJson() => {
    'frames': frames,
    'durationMs': durationMs,
    'windowSeq': windowSeq,
    'segment': segment,
    'dropped': dropped,
    'intervalCount': intervalCount,
    'intervalsUs': intervalsUs,
    'fps': ?fps,
    'p50Ms': ?p50Ms,
    'p95Ms': ?p95Ms,
    'p99Ms': ?p99Ms,
    'worstMs': ?worstMs,
    'meanMs': ?meanMs,
    'slow1MeanMs': ?slow1MeanMs,
    'low1Fps': ?low1Fps,
    'low1Unavailable': ?low1Unavailable,
    'cpuStepMeanMs': ?cpuStepMeanMs,
    'cpuStepPeakMs': ?cpuStepPeakMs,
    'callsMean': ?callsMean,
    'callsPeak': callsPeak,
    'triangles': triangles,
    'geometries': geometries,
    'textures': textures,
    'programs': programs,
  };
}

/// Effective render profile reported by the page (`stats.profile`).
final class Street3DStatsProfile {
  const Street3DStatsProfile({
    required this.quality,
    required this.profileVersion,
    required this.adaptiveResolution,
    required this.pixelRatio,
    required this.renderScale,
    required this.bufferWidth,
    required this.bufferHeight,
    required this.antialias,
    required this.shadowMapSize,
    this.pageEpochMs,
  });

  factory Street3DStatsProfile._from(Object? raw) {
    final m = _optMap(raw);
    if (m == null) {
      return const Street3DStatsProfile(
        quality: 'high', profileVersion: 1, adaptiveResolution: false,
        pixelRatio: 1, renderScale: 1, bufferWidth: 0, bufferHeight: 0,
        antialias: false, shadowMapSize: 2048,
      );
    }
    final quality = _optString(m, 'quality');
    return Street3DStatsProfile(
      quality: quality == 'low' || quality == 'mid' ? quality! : 'high',
      profileVersion: _optCount(m, 'profileVersion') ?? 1,
      adaptiveResolution: _optBool(m, 'adaptiveResolution') ?? false,
      pixelRatio: _optNumber(m, 'pixelRatio') ?? 1,
      renderScale: _optNumber(m, 'renderScale') ?? 1,
      bufferWidth: _optCount(m, 'bufferWidth') ?? 0,
      bufferHeight: _optCount(m, 'bufferHeight') ?? 0,
      antialias: _optBool(m, 'antialias') ?? false,
      shadowMapSize: _optCount(m, 'shadowMapSize') ?? 0,
      pageEpochMs: _optNumber(m, 'pageEpochMs'),
    );
  }

  final String quality;
  final int profileVersion;
  final bool adaptiveResolution;
  final double pixelRatio;
  final double renderScale;
  final int bufferWidth;
  final int bufferHeight;
  final bool antialias;
  final int shadowMapSize;
  final double? pageEpochMs;

  Map<String, Object?> toJson() => {
    'quality': quality,
    'profileVersion': profileVersion,
    'adaptiveResolution': adaptiveResolution,
    'pixelRatio': pixelRatio,
    'renderScale': renderScale,
    'bufferWidth': bufferWidth,
    'bufferHeight': bufferHeight,
    'antialias': antialias,
    'shadowMapSize': shadowMapSize,
    'pageEpochMs': ?pageEpochMs,
  };
}

/// Interior asset/loading facts reported by the page (`stats.assets`).
final class Street3DStatsAssets {
  const Street3DStatsAssets({
    required this.mode,
    required this.shellReady,
    required this.currentCellReady,
    required this.loadedCells,
    required this.doorLeaves,
    required this.loadedVrm,
    required this.visibleActors,
    required this.vrmInstances,
  });

  factory Street3DStatsAssets._from(Object? raw) {
    final m = _optMap(raw);
    if (m == null) {
      return const Street3DStatsAssets(
        mode: 'none', shellReady: false, currentCellReady: false,
        loadedCells: 0, doorLeaves: 0, loadedVrm: false,
        visibleActors: 0, vrmInstances: 0,
      );
    }
    final mode = _optString(m, 'mode');
    return Street3DStatsAssets(
      mode: const {'glb', 'procedural', 'legacy', 'none'}.contains(mode)
          ? mode!
          : 'none',
      shellReady: _optBool(m, 'shellReady') ?? false,
      currentCellReady: _optBool(m, 'currentCellReady') ?? false,
      loadedCells: _optCount(m, 'loadedCells') ?? 0,
      doorLeaves: _optCount(m, 'doorLeaves') ?? 0,
      loadedVrm: _optBool(m, 'loadedVrm') ?? false,
      visibleActors: _optCount(m, 'visibleActors') ?? 0,
      vrmInstances: _optCount(m, 'vrmInstances') ?? 0,
    );
  }

  final String mode;
  final bool shellReady;
  final bool currentCellReady;
  final int loadedCells;
  final int doorLeaves;
  final bool loadedVrm;
  final int visibleActors;
  final int vrmInstances;

  Map<String, Object?> toJson() => {
    'mode': mode,
    'shellReady': shellReady,
    'currentCellReady': currentCellReady,
    'loadedCells': loadedCells,
    'doorLeaves': doorLeaves,
    'loadedVrm': loadedVrm,
    'visibleActors': visibleActors,
    'vrmInstances': vrmInstances,
  };
}

/// Page-side action round-trip diagnostics (`stats.actions`).
final class Street3DStatsActions {
  const Street3DStatsActions({
    required this.submitted,
    required this.applied,
    required this.failed,
    required this.pending,
    required this.samples,
  });

  factory Street3DStatsActions._from(Object? raw) {
    final m = _optMap(raw);
    if (m == null) {
      return const Street3DStatsActions(
        submitted: 0, applied: 0, failed: 0, pending: 0,
        samples: <Street3DActionSample>[],
      );
    }
    final samples = <Street3DActionSample>[];
    final rawSamples = m['samples'];
    if (rawSamples is List) {
      for (final item in rawSamples) {
        final s = _optMap(item);
        if (s == null || samples.length >= 50) continue;
        final kind = _optString(s, 'kind');
        final ms = _optNumber(s, 'ms');
        if (kind == null || ms == null || ms < 0) continue;
        if (!const {
          'input',
          'door',
          'tap',
          'enter-home',
          'room-change',
          'interact',
        }.contains(kind)) {
          continue;
        }
        samples.add(Street3DActionSample(kind: kind, ms: ms));
      }
    }
    return Street3DStatsActions(
      submitted: _optCount(m, 'submitted') ?? 0,
      applied: _optCount(m, 'applied') ?? 0,
      failed: _optCount(m, 'failed') ?? 0,
      pending: _optCount(m, 'pending') ?? 0,
      samples: List<Street3DActionSample>.unmodifiable(samples),
    );
  }

  final int submitted;
  final int applied;
  final int failed;
  final int pending;
  final List<Street3DActionSample> samples;

  Map<String, Object?> toJson() => {
    'submitted': submitted,
    'applied': applied,
    'failed': failed,
    'pending': pending,
    'samples': [for (final s in samples) s.toJson()],
  };
}

/// Rendering statistics, sent when hello-ack asked for them.
///
/// The v1.3/v1.5 core fields ([fps], [frameMs], [calls], [mode], residents)
/// stay required; the v1.8 W6 blocks ([window], [profile], [assets],
/// [milestones], [actions], [heapUsedMb]) are optional and invalid optional
/// values are dropped instead of rejecting the whole message.
final class Street3DStats extends Street3DPageMessage {
  const Street3DStats({
    required this.fps,
    required this.frameMs,
    required this.calls,
    required this.mode,
    required this.shown,
    required this.culled,
    required this.unplaced,
    this.pixelRatio,
    this.renderScale,
    this.heapUsedMb,
    this.window,
    this.profile,
    this.assets,
    this.milestones = const <String, double>{},
    this.actions,
  });

  factory Street3DStats._fromPayload(Map<String, Object?> payload) {
    final residents = _field<Map<String, Object?>>(payload, 'residents');
    final milestones = <String, double>{};
    final rawMilestones = payload['milestones'];
    if (rawMilestones is Map) {
      for (final key in const [
        'pageReadyMs', 'homeReceivedMs', 'shellAttachedMs', 'cellAttachedMs',
        'firstContentSubmitMs', 'visualConfirmedMs', 'interactiveReadyMs',
      ]) {
        final value = rawMilestones[key];
        if (value is num && value.isFinite && value >= 0) {
          milestones[key] = value.toDouble();
        }
      }
    }
    return Street3DStats(
      fps: _numberField(payload, 'fps'),
      frameMs: _numberField(payload, 'frameMs'),
      calls: _countField(payload, 'calls'),
      mode: _field<String>(payload, 'mode'),
      shown: _countField(residents, 'shown'),
      culled: _countField(residents, 'culled'),
      unplaced: _countField(residents, 'unplaced'),
      pixelRatio: _optNumber(payload, 'pixelRatio'),
      renderScale: _optNumber(payload, 'renderScale'),
      heapUsedMb: _optNumber(payload, 'heapUsedMb'),
      window: payload['window'] == null
          ? null
          : Street3DStatsWindow._from(payload['window']),
      profile: payload['profile'] == null
          ? null
          : Street3DStatsProfile._from(payload['profile']),
      assets: payload['assets'] == null
          ? null
          : Street3DStatsAssets._from(payload['assets']),
      milestones: Map<String, double>.unmodifiable(milestones),
      actions: payload['actions'] == null
          ? null
          : Street3DStatsActions._from(payload['actions']),
    );
  }

  final double fps;
  final double frameMs;
  final int calls;

  /// 'running', 'idle', 'paused' or 'hidden'.
  final String mode;
  final int shown;
  final int culled;
  final int unplaced;

  /// v1.3 optional renderer fields; null when an old page did not send them.
  final double? pixelRatio;
  final double? renderScale;

  /// v1.8 optional Chromium JS heap sample in MiB.
  final double? heapUsedMb;

  /// v1.8 optional window block (frames/durationMs + raw submit intervals).
  final Street3DStatsWindow? window;

  /// v1.8 optional effective render profile.
  final Street3DStatsProfile? profile;

  /// v1.8 optional interior asset facts.
  final Street3DStatsAssets? assets;

  /// v1.8 page-epoch-relative content milestones (ms), known keys only.
  final Map<String, double> milestones;

  /// v1.8 action round-trip diagnostics.
  final Street3DStatsActions? actions;

  /// One `web_stats.json` sample (tool/perf format) for this window, or null
  /// for old pages without a window block. `mode` stays the page's wire mode
  /// (`running` counts toward the 30 fps target; idle/paused/hidden do not).
  Map<String, Object?>? toWebStatsSample() {
    final w = window;
    if (w == null) return null;
    return <String, Object?>{
      'frames': w.frames,
      'durationMs': w.durationMs,
      'mode': mode,
      'shown': shown,
      'culled': culled,
    };
  }
}

/// A message that could not be used; [reason] says why.
final class Street3DInvalidMessage extends Street3DPageMessage {
  const Street3DInvalidMessage(this.reason);

  final String reason;
}

class _BadField implements Exception {
  const _BadField(this.field);

  final String field;
}

T _field<T>(Map<String, Object?> payload, String field) {
  final value = payload[field];
  if (value is T) return value;
  throw _BadField(field);
}

String _idField(Map<String, Object?> payload, String field) {
  final value = _field<String>(payload, field);
  if (!isStreet3DId(value)) throw _BadField(field);
  return value;
}

String? _optionalIdField(Map<String, Object?> payload, String field) =>
    payload[field] == null ? null : _idField(payload, field);

double _numberField(Map<String, Object?> payload, String field) {
  final value = payload[field];
  if (value is num && value.isFinite) return value.toDouble();
  throw _BadField(field);
}

int _countField(Map<String, Object?> payload, String field) {
  final value = payload[field];
  if (value is num && value.isFinite && value >= 0 && value == value.floor()) {
    return value.toInt();
  }
  throw _BadField(field);
}

// v1.8 optional stats fields: an invalid or absent optional value is dropped
// (null) rather than rejecting the whole stats message, so old pages and
// partially written fields stay readable.
Map<String, Object?>? _optMap(Object? value) =>
    value is Map ? value.cast<String, Object?>() : null;

double? _optNumber(Map<String, Object?> map, String field) {
  final value = map[field];
  if (value is num && value.isFinite && value >= 0) return value.toDouble();
  return null;
}

int? _optCount(Map<String, Object?> map, String field) {
  final value = map[field];
  if (value is num && value.isFinite && value >= 0 && value == value.floor()) {
    return value.toInt();
  }
  return null;
}

bool? _optBool(Map<String, Object?> map, String field) {
  final value = map[field];
  return value is bool ? value : null;
}

String? _optString(Map<String, Object?> map, String field) {
  final value = map[field];
  return value is String && value.isNotEmpty ? value : null;
}
