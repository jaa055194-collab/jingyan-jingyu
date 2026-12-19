/// R3/W4 活动映射表与可见性纯核心测试。
library;

import 'package:jingyu_host/src/world/activity_mapping.dart';
import 'package:jingyu_host/src/world/interior_manifest.dart';
import 'package:jingyu_host/src/world/presence.dart';
import 'package:jingyu_host/src/world/room_move.dart';
import 'package:test/test.dart';

const _allActivities = <String>[
  'sleeping',
  'waking',
  'washing',
  'cooking',
  'eating',
  'reading',
  'writing',
  'daydreaming',
  'tidying',
  'wateringPlants',
  'lookingOutside',
  'listeningToMusic',
  'bathing',
  'writingDiary',
  'waitingForYou',
];

void main() {
  group('R3/W4 活动映射表', () {
    test('15 项生活活动全部映射到 canonical 房间且与 room_move 同源', () {
      expect(worldActivityMappings.keys.toSet(), _allActivities.toSet());
      final manifest = InteriorManifest.canonical;
      for (final activity in _allActivities) {
        final mapping = worldActivityMappings[activity];
        expect(mapping, isNotNull, reason: activity);
        expect(mapping!.roomId, isNotEmpty);
        expect(
          manifest.rooms.containsKey(mapping.roomId),
          isTrue,
          reason: '$activity -> ${mapping.roomId}',
        );
        expect(roomActivityDestinations[activity], mapping.roomId);
        for (final fallback in mapping.fallbackRoomIds) {
          expect(manifest.rooms.containsKey(fallback), isTrue, reason: fallback);
        }
        expect(
          mapping.candidateRoomIds.toSet().length,
          mapping.candidateRoomIds.length,
          reason: 'candidate rooms must be unique for $activity',
        );
      }
      expect(worldActivityMappings['reading']!.roomId, 'study');
      expect(worldActivityMappings['writing']!.roomId, 'study');
      expect(worldActivityMappings['cooking']!.roomId, 'ldk');
      expect(worldActivityMappings['eating']!.roomId, 'ldk');
      expect(worldActivityMappings['wateringPlants']!.roomId, 'ldk');
      expect(worldActivityMappings['daydreaming']!.roomId, 'gallery');
      expect(worldActivityMappings['lookingOutside']!.roomId, 'foyer');
      expect(worldActivityMappings['listeningToMusic']!.roomId, 'ldk');
    });

    test('读书/写字可回退到客厅；吃饭可回退到茶室，回退仅来自同一映射表', () {
      expect(worldActivityMappings['reading']!.candidateRoomIds, ['study', 'ldk']);
      expect(worldActivityMappings['writing']!.candidateRoomIds, ['study', 'ldk']);
      expect(worldActivityMappings['eating']!.candidateRoomIds, ['ldk', 'tea']);
      expect(worldActivityMappings['sleeping']!.candidateRoomIds, ['master']);
    });

    test('私密动作对非特权视图脱敏：不泄露房间与实际动作', () {
      for (final activity in [
        'sleeping',
        'waking',
        'washing',
        'bathing',
        'writingDiary',
      ]) {
        final mapping = worldActivityMappings[activity]!;
        expect(mapping.isPrivate, isTrue, reason: activity);
        final publicView = projectActivity(activity, privileged: false);
        expect(publicView, isNotNull, reason: activity);
        expect(publicView!.redacted, isTrue, reason: activity);
        expect(publicView.roomId, isNull, reason: activity);
        expect(publicView.activity, isNot(activity), reason: activity);
        expect(publicView.label, isNot(mapping.label), reason: activity);
        expect(publicView.visibility, ActivityVisibility.private);
        final json = publicView.toJson();
        expect(json.containsKey('roomId') && json['roomId'] != null, isFalse);
        expect(json.toString(), isNot(contains(mapping.roomId)));
      }
      expect(
        projectActivity('sleeping', privileged: false)!.activity,
        'resting',
      );
      expect(
        projectActivity('sleeping', privileged: false)!.label,
        '休息',
      );
      expect(
        projectActivity('bathing', privileged: false)!.activity,
        'privateTime',
      );
      expect(
        projectActivity('writingDiary', privileged: false)!.label,
        '私人时间',
      );
    });

    test('特权视图保留实际动作/房间/朝向，公开动作不脱敏', () {
      final privateView = projectActivity('bathing', privileged: true)!;
      expect(privateView.redacted, isFalse);
      expect(privateView.activity, 'bathing');
      expect(privateView.roomId, 'masterbath');
      final publicView = projectActivity('reading', privileged: false)!;
      expect(publicView.redacted, isFalse);
      expect(publicView.activity, 'reading');
      expect(publicView.label, '看书');
      expect(publicView.roomId, 'study');
    });

    test('未知活动返回 null（不猜测映射）', () {
      expect(activityMappingOf('flying'), isNull);
      expect(projectActivity('flying', privileged: true), isNull);
      expect(projectActivity('flying', privileged: false), isNull);
    });

    test('映射项包含动作姿态与朝向，朝向有限且动作非空', () {
      for (final mapping in worldActivityMappings.values) {
        expect(mapping.action, isNotEmpty);
        expect(mapping.motion, isA<PresenceMotion>());
        expect(mapping.facingYaw.isFinite, isTrue);
        expect(mapping.toJson()['activity'], mapping.activity);
        expect(mapping.toJson()['visibility'], mapping.visibility.wire);
      }
      expect(worldActivityMappings['reading']!.motion, PresenceMotion.sit);
      expect(worldActivityMappings['sleeping']!.motion, PresenceMotion.sit);
    });
  });
}
