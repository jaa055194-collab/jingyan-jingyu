import 'package:jingyu_core/jingyu_core.dart';

import 'life_engine.dart';
import 'life_plan.dart';
import 'life_scheduler.dart';

/// One trusted proactive-message context assembled from her day.
final class ProactiveMessageContext {
  const ProactiveMessageContext({
    this.planScene,
    this.followupWhat,
    this.followupId,
    this.worldScene,
  });

  /// A factual sentence about today's plan item (activity/place/note).
  final String? planScene;

  /// An owner-related follow-up that is due; never invented by the model.
  final String? followupWhat;
  final String? followupId;

  /// 世界快照段（事实/派生/意向/未知四级，≤1024 字符，自带措辞纪律）。
  /// 只作为附加接地参考；null 表示无快照（不编造）。不改变 isEmpty 判定。
  final String? worldScene;

  bool get isEmpty => planScene == null && followupWhat == null;
}

/// Trusted bridge from the life slice to the proactive sender.
abstract interface class ProactiveLifeContext {
  Future<ProactiveMessageContext?> contextFor({
    required String ownerId,
    required AiId ai,
    required DateTime now,
  });

  Future<void> markFollowupAsked({
    required String ownerId,
    required AiId ai,
    required String followupId,
  });
}

/// Default implementation backed by the daily plan and follow-up queue.
final class LifeProactiveContext implements ProactiveLifeContext {
  LifeProactiveContext({required this.scheduler});

  final LifeScheduler scheduler;

  @override
  Future<ProactiveMessageContext?> contextFor({
    required String ownerId,
    required AiId ai,
    required DateTime now,
  }) async {
    String? planScene;
    try {
      final snapshot = await scheduler.snapshot(ownerId, ai);
      final plan = snapshot.valueOrNull?.plan;
      if (plan != null && plan.items.isNotEmpty) {
        final wall = scheduler.timeZone.toLocalWall(now);
        final minute = wall.hour * 60 + wall.minute;
        final current =
            plan.itemAt(minute) ??
            plan.items.lastWhere(
              (item) => item.end <= minute,
              orElse: () => plan.items.first,
            );
        final note = current.note.trim();
        planScene =
            '今天${lifeMinuteLabel(current.start)}左右，我在${placeLabel(current.place)}${activityLabel(current.activity)}'
            '${note.isEmpty ? '' : '，$note'}';
      }
    } catch (_) {
      planScene = null;
    }
    String? followupWhat;
    String? followupId;
    try {
      final followups = await scheduler.followups(ownerId, ai);
      final nowUtc = now.toUtc();
      final candidate =
          followups
              .where((item) => item.askedAt == null)
              .where(
                (item) =>
                    item.dueAt.isBefore(nowUtc.add(const Duration(hours: 12))),
              )
              .toList()
            ..sort((a, b) => a.dueAt.compareTo(b.dueAt));
      if (candidate.isNotEmpty) {
        followupWhat = candidate.first.what;
        followupId = candidate.first.id;
      }
    } catch (_) {
      followupWhat = null;
      followupId = null;
    }
    if (planScene == null && followupWhat == null) return null;
    // 附加世界快照段（复用 scheduler 上已挂载的中立端口）；失败为 null，不阻断。
    final worldScene = await scheduler.worldContextFor(ownerId, ai);
    return ProactiveMessageContext(
      planScene: planScene,
      followupWhat: followupWhat,
      followupId: followupId,
      worldScene: worldScene,
    );
  }

  @override
  Future<void> markFollowupAsked({
    required String ownerId,
    required AiId ai,
    required String followupId,
  }) => scheduler.markFollowupAsked(ownerId, ai, followupId);

  String activityLabel(LifeActivity activity) => switch (activity) {
    LifeActivity.sleeping => '睡觉',
    LifeActivity.waking => '起床',
    LifeActivity.washing => '洗漱',
    LifeActivity.cooking => '做饭',
    LifeActivity.eating => '吃饭',
    LifeActivity.reading => '看书',
    LifeActivity.writing => '写字',
    LifeActivity.daydreaming => '发呆',
    LifeActivity.tidying => '整理房间',
    LifeActivity.wateringPlants => '浇花',
    LifeActivity.lookingOutside => '看窗外',
    LifeActivity.listeningToMusic => '听歌',
    LifeActivity.bathing => '洗澡',
    LifeActivity.writingDiary => '写日记',
    LifeActivity.waitingForYou => '等你消息',
  };

  String placeLabel(LifeLocation place) => switch (place) {
    LifeLocation.home => '家里',
    LifeLocation.neighborhood => '街区',
    LifeLocation.friendsHome => '朋友家',
    LifeLocation.villa => '别墅',
  };
}
