/// The app's half of the 3D street bridge, PROTOCOL.md v1.0 in
/// packages/jingyu_street3d_web: builds the envelopes the page expects and
/// reads the ones it posts. Pure Dart; web/src/protocol.js is the page's half.
library;

import 'dart:convert';
import 'dart:math' as math;

import '../../net/world_api.dart';

const street3dProtocolVersion = '1.0';
const street3dMaxSpaces = 12;
const street3dMaxResidents = 8;
const street3dMaxResidentsPerMessage = 32;
const street3dMaxMessageBytes = 256 * 1024;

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
  String homePresence(int t, List<Street3DResident> residents) {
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
    required String selfId,
    required WorldSpaceLayout layout,
    required List<Street3DResident> residents,
    bool localDefault = false,
    String? roomId,
    List<WorldDoorState> doors = const <WorldDoorState>[],
  }) {
    if (!isStreet3DId(selfId) || layout.spaceId != selfId) {
      throw ArgumentError('home layout must belong to selfId');
    }
    final renderable = renderableHomeLayout(layout);
    if (roomId != null &&
        !renderable.rooms.any((room) => room.roomId == roomId)) {
      throw ArgumentError('home roomId must exist in the own layout');
    }
    final seen = <String>{};
    final ownResidents = [
      for (final resident in residents)
        if ((resident.role == Street3DRole.self ||
                resident.role == Street3DRole.ownAi) &&
            resident.record.spaceId == selfId &&
            isStreet3DId(resident.record.residentId) &&
            seen.add(resident.record.residentId))
          resident,
    ].take(street3dMaxResidents).toList(growable: false);
    // Same bounds as the page's home.doors reader: renderable, unique ids.
    final seenDoors = <String>{};
    final ownDoors = [
      for (final door in doors)
        if (isHomeRenderableId(door.doorId) && seenDoors.add(door.doorId)) door,
    ].take(64).toList(growable: false);
    final json = _encode('home', {
      'space': Street3DSpace(
        layout: renderable,
        label: localDefault ? '本机默认自宅（未保存）' : '我的家',
        relation: Street3DRelation.self,
      ).toJson(),
      'residents': [for (final resident in ownResidents) resident.toJson()],
      if (ownDoors.isNotEmpty)
        'doors': [
          for (final door in ownDoors)
            {
              'doorId': door.doorId,
              'state': door.state,
              if (door.reason != null) 'reason': door.reason,
              'revision': door.revision,
              if (door.pendingClose) 'pendingClose': true,
            },
        ],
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
        if (!const {'input', 'door', 'tap', 'enter-home', 'room-change'}
            .contains(kind)) {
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
