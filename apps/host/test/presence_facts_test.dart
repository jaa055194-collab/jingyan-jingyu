import 'dart:convert';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/ai/context/activity_evidence.dart';
import 'package:jingyu_host/src/ai/context/presence_facts.dart';
import 'package:jingyu_host/world_snapshot_port.dart';
import 'package:test/test.dart';

final _now = DateTime.utc(2026, 12, 25, 4);

void main() {
  test('owner-private presence keeps room, current action and generic occupants', () {
    final facts = projectPresenceFacts(
      snapshot: _snapshot(),
      currentActivity: _activity(),
      projectedAction: _projectedAction(),
      now: _now,
    );

    expect(facts.toShortTermP2(), const <String, String>{
      '当前所在': '书房',
      '当前动作': '正在看书',
      '在场者': '主人、访客',
    });
    final rendered = facts.toShortTermP2().toString();
    expect(rendered, isNot(contains('owner-account')));
    expect(rendered, isNot(contains('visitor-secret-id')));
  });

  test('planned, completed, unknown and out-of-window actions are not current', () {
    final cases = <String, (CurrentActivityEvidence, PresenceActionEvidence)>{
      'planned': (
        _activity(
          state: 'reserved',
          phase: 'beforeDeparture',
          performing: false,
          currentActivity: null,
          noActingAt: true,
        ),
        _projectedAction(state: 'planned', sourceRevision: 1),
      ),
      'completed': (
        _activity(state: 'completed', phase: 'completed', performing: false),
        _projectedAction(state: 'completed', sourceRevision: 5),
      ),
      'unknown': (
        _activity(state: 'failed', phase: 'failed', performing: false),
        _projectedAction(state: 'result_unknown', sourceRevision: 3),
      ),
      'outside window': (
        _activity(windowEnd: _now.subtract(const Duration(seconds: 1))),
        _projectedAction(),
      ),
      'latest revision is not in progress': (
        _activity(),
        _projectedAction(state: 'failed', sourceRevision: 4),
      ),
    };

    for (final entry in cases.entries) {
      final facts = projectPresenceFacts(
        snapshot: _snapshot(),
        currentActivity: entry.value.$1,
        projectedAction: entry.value.$2,
        now: _now,
      );
      expect(facts.currentAction, isNull, reason: entry.key);
      expect(facts.room, '书房', reason: 'room is independent: ${entry.key}');
    }
  });

  test('stale snapshot drops room and occupants without erasing valid action', () {
    final facts = projectPresenceFacts(
      snapshot: _snapshot(asOf: _now.subtract(const Duration(minutes: 3))),
      currentActivity: _activity(),
      projectedAction: _projectedAction(),
      now: _now,
    );

    expect(facts.room, isNull);
    expect(facts.occupants, isEmpty);
    expect(facts.currentAction, '正在看书');
  });

  test('public private-experience variants produce identical safe prompts', () {
    String promptFor(String activity, String room, String visitorId) {
      final facts = projectPresenceFacts(
        snapshot: _snapshot(
          roomName: room,
          visitorId: visitorId,
          action: _activity(
            activity: activity,
            currentActivity: activity,
            publicLabel: activity == 'writingDiary' ? '写日记' : '睡觉',
          ),
        ),
        currentActivity: _activity(
          activity: activity,
          currentActivity: activity,
          publicLabel: activity == 'writingDiary' ? '写日记' : '睡觉',
        ),
        projectedAction: _projectedAction(activity: activity),
        now: _now,
        audience: PresenceAudience.publicOnly,
      );
      return const PersonaPromptAssembler().assemble(
        engineRules: 'RULES',
        layers: <String, Map<String, String>>{
          'p0': const <String, String>{},
          'p1': const <String, String>{},
          'p2': facts.toShortTermP2(),
        },
      );
    }

    final first = promptFor('writingDiary', '私密卧室', 'visitor-one');
    final second = promptFor('sleeping', '另一私密房间', 'visitor-two');
    expect(first, second);
    expect(first, isNot(contains('写日记')));
    expect(first, isNot(contains('睡觉')));
    expect(first, isNot(contains('visitor-')));
    expect(first, isNot(contains('私密')));
  });

  test('presence serialization stays inside its UTF-8 byte budget', () {
    final facts = projectPresenceFacts(
      snapshot: _snapshot(roomName: List.filled(8, '很长房间名').join()),
      currentActivity: _activity(publicLabel: List.filled(5, '很长的活动名称').join()),
      projectedAction: _projectedAction(),
      now: _now,
    );

    final values = facts.toShortTermP2();
    final bytes = utf8.encode(
      values.entries.map((entry) => '${entry.key}:${entry.value}').join('|'),
    ).length;
    expect(bytes, lessThanOrEqualTo(presenceMaxUtf8Bytes));
    expect(values['当前所在'], isNotNull);
  });
}

WorldSnapshot _snapshot({
  DateTime? asOf,
  String roomName = '书房',
  String visitorId = 'visitor-secret-id',
  CurrentActivityEvidence? action,
}) => WorldSnapshot(
  asOf: (asOf ?? _now).toIso8601String(),
  selfResidentId: 'ai-account',
  selfSpaceId: 'owner',
  selfMotion: 'sit',
  selfRoomId: 'study',
  rooms: <WorldSnapshotRoom>[
    WorldSnapshotRoom(roomId: 'study', name: roomName, furniture: const []),
    const WorldSnapshotRoom(roomId: 'master', name: '卧室', furniture: []),
  ],
  occupants: <WorldSnapshotOccupant>[
    const WorldSnapshotOccupant(
      residentId: 'ai-account',
      role: 'other',
      motion: 'sit',
      roomId: 'study',
    ),
    const WorldSnapshotOccupant(
      residentId: 'owner-account',
      role: 'owner',
      motion: 'sit',
      roomId: 'study',
    ),
    WorldSnapshotOccupant(
      residentId: visitorId,
      role: 'visitor',
      motion: 'stand',
      roomId: 'study',
    ),
    const WorldSnapshotOccupant(
      residentId: 'approximate-person',
      role: 'other',
      motion: 'stand',
      roomId: 'study',
      onlineApproximate: true,
    ),
    const WorldSnapshotOccupant(
      residentId: 'other-room-owner',
      role: 'owner',
      motion: 'stand',
      roomId: 'master',
    ),
  ],
  visitActiveCount: 1,
  visitCapacity: 4,
  reachableRooms: const ['study'],
  action: action == null
      ? null
      : WorldSnapshotAction(
          actionId: action.actionId,
          state: action.state,
          phase: action.phase,
          currentRoomId: 'study',
          targetRoomId: 'study',
          plannedActivity: action.activity,
          currentActivity: action.currentActivity,
          arrived: action.actingAt != null,
          performing: action.performing,
          redacted: action.redacted,
          publicLabel: action.publicLabel,
          evidence: const {'activity': 'fact'},
          statement: '',
        ),
);

CurrentActivityEvidence _activity({
  String actionId = 'reading-1',
  String activity = 'reading',
  String state = 'acting',
  String phase = 'acting',
  String? currentActivity = 'reading',
  String? publicLabel = '看书',
  bool performing = true,
  bool redacted = false,
  DateTime? windowStart,
  DateTime? windowEnd,
  DateTime? actingAt,
  bool noActingAt = false,
}) => CurrentActivityEvidence(
  actionId: actionId,
  activity: activity,
  state: state,
  phase: phase,
  currentActivity: currentActivity,
  publicLabel: publicLabel,
  performing: performing,
  redacted: redacted,
  revision: 7,
  windowStart: windowStart ?? _now.subtract(const Duration(minutes: 5)),
  windowEnd: windowEnd ?? _now.add(const Duration(minutes: 25)),
  actingAt: noActingAt ? null : (actingAt ?? _now.subtract(const Duration(minutes: 4))),
  updatedAt: _now,
);

PresenceActionEvidence _projectedAction({
  String activity = 'reading',
  String state = 'in_progress',
  int sourceRevision = 2,
}) => PresenceActionEvidence(
  stableSourceId: 'action:reading-1',
  operation: 'action',
  activity: activity,
  state: state,
  sourceRevision: sourceRevision,
  instanceSeq: 9,
  occurredAt: _now.subtract(const Duration(minutes: 4)),
);
