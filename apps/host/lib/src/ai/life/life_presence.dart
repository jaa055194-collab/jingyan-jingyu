import 'dart:convert';

import 'package:jingyu_core/jingyu_core.dart';

import '../../../world_snapshot_port.dart';
import '../../storage/database.dart';
import '../../world/presence.dart';
import 'life_engine.dart';
import 'life_rules.dart';

/// Street-facing place derived from the life location enum.
///
/// `home` is her own space (the owner's villa), `street` the public street,
/// `friend` another owner's space and `villa` a separate villa. Only [kind] and
/// an optional [spaceId] are exposed to clients; the mapping never invents a
/// location that the life engine did not select.
final class LifePlace {
  const LifePlace({
    required this.kind,
    required this.spaceId,
    required this.label,
  });

  final String kind;
  final String spaceId;
  final String label;

  Map<String, Object?> toJson() => <String, Object?>{
    'kind': kind,
    'spaceId': spaceId,
    'label': label,
  };
}

/// Persisted projection of one AI's life state onto world presence.
final class LifePresenceSnapshot {
  const LifePresenceSnapshot({
    required this.place,
    required this.statusLabel,
    required this.presence,
    required this.updatedAt,
  });

  final LifePlace place;
  final String statusLabel;
  final String presence;
  final DateTime updatedAt;

  Map<String, Object?> toJson() => <String, Object?>{
    'place': place.toJson(),
    'statusLabel': statusLabel,
    'presence': presence,
    'updatedAt': updatedAt.toUtc().toIso8601String(),
  };
}

/// Bridges the rule life engine's state into the existing world presence service.
///
/// It reuses [PresenceService] (`registerResident` + `move`) and never mutates
/// visit/contact semantics. When the host is offline or the AI is away, only the
/// persisted label becomes "离开"; the last known position is frozen instead of
/// being fabricated.
final class LifePresenceBridge {
  LifePresenceBridge({
    required this.database,
    required this.presence,
    required this.clock,
    this.journeys,
    this.actions,
  });

  final Database database;
  final PresenceService presence;
  final Clock clock;
  final AiLifeJourneyService? journeys;

  /// R3/W4 动作服务：存在时心跳只提交活动意向/取消并读取公开动作相位来写标签；
  /// 位置权威完全交给动作状态机，心跳不直接写 world_presence 位置。
  final AiLifeActionService? actions;

  final Map<String, String> _lastIntentKeys = <String, String>{};
  final Map<String, ({String activity, DateTime start, DateTime end})>
  _fallbackWindows = <String, ({String activity, DateTime start, DateTime end})>{};

  static const Duration _fallbackWindowDuration = Duration(minutes: 20);

  static LifePlace placeFor(LifeLocation location, String owner) =>
      switch (location) {
        LifeLocation.home => LifePlace(
          kind: 'home',
          spaceId: owner,
          label: lifeLocationLabels[location]!,
        ),
        LifeLocation.neighborhood => LifePlace(
          kind: 'street',
          spaceId: 'street',
          label: lifeLocationLabels[location]!,
        ),
        LifeLocation.friendsHome => LifePlace(
          kind: 'friend',
          spaceId: 'friend',
          label: lifeLocationLabels[location]!,
        ),
        LifeLocation.villa => LifePlace(
          kind: 'villa',
          spaceId: 'villa',
          label: lifeLocationLabels[location]!,
        ),
      };

  /// Writes the mapping for one heartbeat record. Best effort: a world-presence
  /// failure must never break the life heartbeat.
  Future<void> sync({
    required String owner,
    required AiId ai,
    required String aiAccountId,
    required LifeState state,
    DateTime? windowStart,
    DateTime? windowEnd,
  }) async {
    final place = placeFor(state.location, owner);
    final statusLabel = _statusLabel(state, place);
    final now = clock.now().toUtc();
    final actionService = actions;
    final homeAwake =
        state.location == LifeLocation.home &&
        state.presence != LifePresence.offline &&
        state.presence != LifePresence.away;

    // W4：家中清醒时只提交“活动意向”，动作位置由宿主动作服务唯一写入；
    // 标签按真实动作相位输出（途中只显示“准备…”，开始动作后才显示当前活动）。
    if (actionService != null && homeAwake) {
      final window = _windowFor(
        aiAccountId,
        state.activity,
        now,
        windowStart,
        windowEnd,
      );
      final actionId =
          'life:$aiAccountId:${state.activity.name}:${window.start.millisecondsSinceEpoch}';
      final key =
          '${state.activity.name}|${window.start.millisecondsSinceEpoch}|${window.end.millisecondsSinceEpoch}';
      if (_lastIntentKeys[aiAccountId] != key) {
        String? fromRoom;
        try {
          final current = await presence.record(aiAccountId);
          if (current.isOk &&
              current.value.spaceId == owner &&
              current.value.cellId != null) {
            fromRoom = current.value.cellId;
          }
        } catch (_) {
          // 读取当前位置失败不编造起点；动作服务从既有位置或入口开始。
        }
        try {
          await actionService.submitIntent(
            AiLifeActivityIntent(
              actionId: actionId,
              residentId: aiAccountId,
              ownerId: owner,
              homeSpaceId: owner,
              activity: state.activity.name,
              windowStart: window.start,
              windowEnd: window.end,
              fromRoomId: fromRoom,
            ),
          );
          _lastIntentKeys[aiAccountId] = key;
        } catch (_) {
          // World presence is a display mirror; the life state stays authoritative.
        }
      }
      AiLifeActionView? actionView;
      try {
        actionView = await actionService.actionView(aiAccountId);
      } catch (_) {
        actionView = null;
      }
      final label = _shortLabel(state, place, actionView: actionView);
      await _writeLifePresenceRow(
        owner: owner,
        ai: ai,
        aiAccountId: aiAccountId,
        place: place,
        shortLabel: label,
        statusLabel: statusLabel,
        state: state,
        now: now,
      );
      return;
    }

    if (actionService != null) {
      _lastIntentKeys.remove(aiAccountId);
      _fallbackWindows.remove(aiAccountId);
      try {
        await actionService.cancelAction(aiAccountId, reason: 'life_not_home');
      } catch (_) {
        // Best effort; leaving home/offline must not break the heartbeat.
      }
    }

    final written = await _writeLifePresenceRow(
      owner: owner,
      ai: ai,
      aiAccountId: aiAccountId,
      place: place,
      shortLabel: _shortLabel(state, place),
      statusLabel: statusLabel,
      state: state,
      now: now,
    );
    if (!written) return;
    final journeyService = journeys;
    // A heartbeat may refresh persisted life metadata, but must never overwrite
    // an in-flight manual visit or stroll with its location projection.
    if (journeyService?.hasActive(aiAccountId) ?? false) return;
    final startsStroll =
        journeyService != null &&
        state.location == LifeLocation.neighborhood &&
        state.presence != LifePresence.offline &&
        state.presence != LifePresence.away;
    final presencePlace = startsStroll
        ? placeFor(LifeLocation.home, owner)
        : place;
    // 房间驻留（v2.1 §9.5）：AI 已在某房间（roomMove 留下的 cellId）时，心跳只
    // 刷新标签/动作，不把位置跳回哈希占位点——否则 roomMove 到达后会被心跳瞬移。
    Position presencePosition;
    if (startsStroll) {
      presencePosition = const Position(0, 0, 0.5);
    } else {
      presencePosition = _position(aiAccountId);
      try {
        final current = await presence.record(aiAccountId);
        final inRoom =
            current.isOk &&
            current.value.cellId != null &&
            current.value.spaceId == presencePlace.spaceId;
        if (inRoom) presencePosition = current.value.position;
      } catch (_) {
        // 读取失败退回哈希占位（旧行为）。
      }
    }
    try {
      final writer = presence is AiLifePresenceWriter
          ? presence as AiLifePresenceWriter
          : null;
      final label = _shortLabel(state, place);
      if (writer != null) {
        await writer.upsertAiPresence(
          aiAccountId: aiAccountId,
          homeSpaceId: owner,
          spaceId: presencePlace.spaceId,
          position: presencePosition,
          motion: _motion(state),
          label: label,
          status: _wireStatus(state.presence),
        );
      } else {
        await presence.registerResident(
          residentId: aiAccountId,
          homeSpaceId: owner,
        );
        await presence.move(
          residentId: aiAccountId,
          spaceId: presencePlace.spaceId,
          position: presencePosition,
          motion: _motion(state),
        );
      }
      if (startsStroll) {
        // 出发散步前显式清除室内标记：不要让过期房间随记录泄露/误导快照。
        try {
          await presence.clearIndoor(residentId: aiAccountId);
        } catch (_) {
          // best-effort；清除失败不阻断散步。
        }
        await journeyService.startStroll(
          residentId: aiAccountId,
          homeSpaceId: owner,
        );
      } else if (journeyService != null &&
          state.location == LifeLocation.home &&
          state.presence != LifePresence.offline &&
          state.presence != LifePresence.away) {
        // AI 自主房间移动（一期仅自家房间；串门默认关不执行）。目标由活动亲和
        // 解析（world 侧按布局房间名）；无目标/已在该房间时服务返回 Ok(null)。
        // 行程单飞：顶部 hasActive 守卫已保证此处无活动行程。
        await journeyService.startRoomMove(
          residentId: aiAccountId,
          homeSpaceId: owner,
          activity: state.activity.name,
        );
      }
    } catch (_) {
      // World presence is a display mirror; the life state stays authoritative.
    }
  }

  /// Persisted place/status, or null before the first heartbeat.
  Future<LifePresenceSnapshot?> record(String owner, AiId ai) async {
    final rows = await database.query(
      'SELECT * FROM life_presence WHERE owner_id=? AND ai_profile_id=?',
      [owner, ai.value],
    );
    if (rows.isEmpty) return null;
    final row = rows.single;
    final kind = row['place_kind'] as String?;
    final spaceId = row['space_id'] as String?;
    final label = row['status_label'] as String?;
    final updatedAt = DateTime.tryParse(row['updated_at'] as String? ?? '');
    if (kind == null || spaceId == null || label == null || updatedAt == null) {
      return null;
    }
    var statusLabel = label;
    var presenceName = 'offline';
    try {
      final decoded = jsonDecode(label);
      if (decoded is Map<String, dynamic>) {
        statusLabel =
            decoded['status'] as String? ??
            decoded['label'] as String? ??
            label;
        presenceName = decoded['presence'] as String? ?? 'offline';
      }
    } catch (_) {
      // Older rows store the bare label.
    }
    return LifePresenceSnapshot(
      place: LifePlace(kind: kind, spaceId: spaceId, label: _placeLabel(kind)),
      statusLabel: statusLabel,
      presence: presenceName,
      updatedAt: updatedAt,
    );
  }

  /// Marks every persisted AI as left without changing its last position.
  Future<void> markHostOffline() async {
    final rows = await database.query(
      'SELECT owner_id,ai_profile_id,status_label FROM life_presence',
    );
    for (final row in rows) {
      final raw = row['status_label'];
      var presenceName = 'offline';
      if (raw is String) {
        try {
          final decoded = jsonDecode(raw);
          if (decoded is Map<String, dynamic>) {
            presenceName = decoded['presence'] as String? ?? 'offline';
          }
        } catch (_) {}
      }
      await database.execute(
        'UPDATE life_presence SET status_label=?,updated_at=? WHERE owner_id=? AND ai_profile_id=?',
        [
          jsonEncode({'label': '离开', 'status': '离开', 'presence': presenceName}),
          clock.now().toUtc().toIso8601String(),
          row['owner_id'],
          row['ai_profile_id'],
        ],
      );
    }
  }

  ({DateTime start, DateTime end}) _windowFor(
    String residentId,
    LifeActivity activity,
    DateTime now,
    DateTime? windowStart,
    DateTime? windowEnd,
  ) {
    if (windowStart != null &&
        windowEnd != null &&
        windowEnd.isAfter(windowStart)) {
      return (start: windowStart.toUtc(), end: windowEnd.toUtc());
    }
    final existing = _fallbackWindows[residentId];
    if (existing != null &&
        existing.activity == activity.name &&
        now.isBefore(existing.end)) {
      return (start: existing.start, end: existing.end);
    }
    final start = now;
    final end = now.add(_fallbackWindowDuration);
    _fallbackWindows[residentId] = (
      activity: activity.name,
      start: start,
      end: end,
    );
    return (start: start, end: end);
  }

  Future<bool> _writeLifePresenceRow({
    required String owner,
    required AiId ai,
    required String aiAccountId,
    required LifePlace place,
    required String shortLabel,
    required String statusLabel,
    required LifeState state,
    required DateTime now,
  }) async {
    try {
      await database.execute(
        '''INSERT INTO life_presence
(owner_id,ai_profile_id,ai_account_id,place_kind,space_id,status_label,updated_at)
VALUES(?,?,?,?,?,?,?)
ON CONFLICT(owner_id,ai_profile_id) DO UPDATE SET
ai_account_id=excluded.ai_account_id,place_kind=excluded.place_kind,
space_id=excluded.space_id,status_label=excluded.status_label,updated_at=excluded.updated_at''',
        [
          owner,
          ai.value,
          aiAccountId,
          place.kind,
          place.spaceId,
          jsonEncode({
            'label': shortLabel,
            'status': statusLabel,
            'presence': state.presence.name,
          }),
          now.toIso8601String(),
        ],
      );
      return true;
    } catch (_) {
      return false;
    }
  }

  String _statusLabel(LifeState state, LifePlace place) {
    if (state.presence == LifePresence.offline ||
        state.presence == LifePresence.away) {
      return '离开';
    }
    final publicLabel = publicLifeActivityLabel(
      state.activity.name,
      actualLabel: lifeActivityLabels[state.activity] ?? state.activity.name,
    );
    return '${lifePresenceLabels[state.presence]} · $publicLabel · ${place.label}';
  }

  /// ≤32-character street label, e.g. "在家看书"; private actions use the public
  /// generic label only. With a live W4 action, in-flight phases say "准备…" and
  /// only `acting`/`completed` claim the actual activity.
  String _shortLabel(
    LifeState state,
    LifePlace place, {
    AiLifeActionView? actionView,
  }) {
    if (state.presence == LifePresence.offline ||
        state.presence == LifePresence.away) {
      return '离开';
    }
    final prefix = switch (place.kind) {
      'home' => '在家',
      'street' => '在街区',
      'friend' => '在朋友家',
      'villa' => '在别墅',
      _ => '在',
    };
    final actual = lifeActivityLabels[state.activity] ?? state.activity.name;
    final publicLabel = publicLifeActivityLabel(
      state.activity.name,
      actualLabel: actual,
    );
    if (place.kind == 'home' && actionView != null) {
      final label = actionView.redacted
          ? publicLabel
          : (actionView.publicLabel.isEmpty
                ? publicLabel
                : publicLifeActivityLabel(
                    state.activity.name,
                    actualLabel: actionView.publicLabel,
                  ));
      switch (actionView.phase) {
        case 'acting':
        case 'completed':
          return '$prefix$label';
        case 'beforeDeparture':
        case 'enRoute':
        case 'waitingAtDoor':
        case 'aligning':
          return actionView.redacted ? '$prefix$label' : '$prefix准备$label';
        case 'failed':
        case 'cancelled':
        case 'replaced':
        case 'idle':
          return prefix;
        default:
          return '$prefix$label';
      }
    }
    return '$prefix$publicLabel';
  }

  String _wireStatus(LifePresence presence) => switch (presence) {
    LifePresence.available => 'online',
    LifePresence.busy => 'busy',
    LifePresence.away => 'away',
    LifePresence.offline => 'offline',
  };

  String _placeLabel(String kind) => switch (kind) {
    'home' => '家里',
    'street' => '街区',
    'friend' => '朋友家',
    'villa' => '别墅',
    _ => '家里',
  };

  Position _position(String aiAccountId) {
    final bytes = utf8.encode(aiAccountId);
    var hash = 0;
    for (final byte in bytes) {
      hash = (hash * 33 + byte) & 0x7fffffff;
    }
    return Position(2 + (hash % 90) / 10, 0, 2 + ((hash >> 8) % 90) / 10);
  }

  PresenceMotion _motion(LifeState state) {
    if (state.presence == LifePresence.offline ||
        state.presence == LifePresence.away) {
      return PresenceMotion.idle;
    }
    if (state.location == LifeLocation.neighborhood) return PresenceMotion.walk;
    return switch (state.activity) {
      LifeActivity.sleeping => PresenceMotion.sit,
      LifeActivity.reading ||
      LifeActivity.writing ||
      LifeActivity.writingDiary => PresenceMotion.sit,
      _ => PresenceMotion.idle,
    };
  }
}
