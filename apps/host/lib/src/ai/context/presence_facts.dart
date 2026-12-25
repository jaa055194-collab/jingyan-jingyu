/// Small, model-neutral presence projection for direct-conversation P2 facts.
///
/// Room, current action and occupants are extracted independently. Public or
/// visitor projection deliberately omits private rooms, private activities and
/// all occupant identities rather than attempting to infer a safe narrative.
library;

import 'dart:convert';

import '../../../world_snapshot_port.dart';
import 'activity_evidence.dart';

const int presenceMaxUtf8Bytes = 240;
const Duration _maxSnapshotAge = Duration(minutes: 2);

enum PresenceAudience { ownerPrivate, publicOnly }

final class PresenceFacts {
  PresenceFacts({this.room, this.currentAction, List<String> occupants = const []})
    : occupants = List<String>.unmodifiable(occupants);

  final String? room;
  final String? currentAction;
  final List<String> occupants;

  /// Stable key order is part of the public-prompt contract. Optional occupant
  /// detail yields first when the small presence budget is exceeded; room and
  /// validated current action do not depend on life mood/energy freshness.
  Map<String, String> toShortTermP2() {
    final values = <String, String>{
      '当前所在': ?room,
      '当前动作': ?currentAction,
      if (occupants.isNotEmpty) '在场者': occupants.join('、'),
    };
    if (_utf8Budget(values) > presenceMaxUtf8Bytes) values.remove('在场者');
    if (_utf8Budget(values) > presenceMaxUtf8Bytes) values.remove('当前动作');
    if (_utf8Budget(values) > presenceMaxUtf8Bytes) values.remove('当前所在');
    return Map<String, String>.unmodifiable(values);
  }
}

PresenceFacts projectPresenceFacts({
  required DateTime now,
  WorldSnapshot? snapshot,
  CurrentActivityEvidence? currentActivity,
  PresenceActionEvidence? projectedAction,
  PresenceAudience audience = PresenceAudience.ownerPrivate,
}) {
  final freshSnapshot = snapshot != null && _freshSnapshot(snapshot, now);
  final room = freshSnapshot && audience == PresenceAudience.ownerPrivate
      ? _room(snapshot)
      : null;
  final occupants = freshSnapshot && audience == PresenceAudience.ownerPrivate
      ? _occupants(snapshot)
      : const <String>[];
  return PresenceFacts(
    room: room,
    currentAction: _currentAction(
      currentActivity,
      projectedAction,
      now,
      audience,
    ),
    occupants: occupants,
  );
}

bool _freshSnapshot(WorldSnapshot snapshot, DateTime now) {
  final asOf = DateTime.tryParse(snapshot.asOf);
  if (asOf == null) return false;
  final age = now.toUtc().difference(asOf.toUtc());
  return !age.isNegative && age <= _maxSnapshotAge;
}

String? _room(WorldSnapshot snapshot) {
  final roomId = snapshot.selfRoomId;
  if (roomId == null || roomId.isEmpty) return null;
  for (final room in snapshot.rooms) {
    if (room.roomId == roomId) return _safeLabel(room.name);
  }
  return null;
}

List<String> _occupants(WorldSnapshot snapshot) {
  final roomId = snapshot.selfRoomId;
  if (roomId == null || roomId.isEmpty) return const <String>[];
  const priority = <String, int>{'主人': 0, '访客': 1, '其他在场者': 2};
  final labels = <String>{};
  for (final occupant in snapshot.occupants) {
    if (occupant.residentId == snapshot.selfResidentId ||
        occupant.residentId.trim().isEmpty ||
        occupant.roomId != roomId ||
        occupant.onlineApproximate) {
      continue;
    }
    final label = switch (occupant.role) {
      'owner' => '主人',
      'visitor' || 'friend_visitor' => '访客',
      'other' => '其他在场者',
      _ => null,
    };
    if (label != null) labels.add(label);
  }
  final ordered = labels.toList()
    ..sort((a, b) => priority[a]!.compareTo(priority[b]!));
  return ordered;
}

String? _currentAction(
  CurrentActivityEvidence? current,
  PresenceActionEvidence? projected,
  DateTime now,
  PresenceAudience audience,
) {
  if (current == null ||
      projected == null ||
      !current.isCurrentAt(now) ||
      projected.stableSourceId != current.stableSourceId ||
      projected.operation != 'action' ||
      projected.activity != current.activity ||
      projected.state != 'in_progress' ||
      projected.sourceRevision != 2 ||
      projected.occurredAt.isAfter(now)) {
    return null;
  }
  // A public prompt gets no private-activity signal at all. In particular,
  // sleeping vs diary/privateTime cannot reorder candidates or change text.
  if (audience == PresenceAudience.publicOnly &&
      (current.redacted || privateLifeActivities.contains(current.activity))) {
    return null;
  }
  final label = audience == PresenceAudience.publicOnly
      ? publicLifeActivityLabel(
          current.activity,
          actualLabel: current.publicLabel ?? current.currentActivity,
        )
      : (current.publicLabel ?? current.currentActivity);
  final safe = _safeLabel(label);
  return safe == null ? null : '正在$safe';
}

String? _safeLabel(String? raw, {int maxRunes = 32}) {
  final value = raw?.trim();
  if (value == null || value.isEmpty) return null;
  if (value.runes.any((rune) => rune < 0x20 || rune == 0x7f)) return null;
  final runes = value.runes;
  return runes.length <= maxRunes
      ? value
      : String.fromCharCodes(runes.take(maxRunes));
}

int _utf8Budget(Map<String, String> values) {
  if (values.isEmpty) return 0;
  return utf8.encode(
    values.entries.map((entry) => '${entry.key}:${entry.value}').join('|'),
  ).length;
}
