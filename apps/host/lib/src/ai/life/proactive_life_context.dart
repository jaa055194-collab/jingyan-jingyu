import 'package:jingyu_core/jingyu_core.dart';

import '../../storage/database.dart';
import '../organism/commitment_followup_projection.dart';
import '../organism/commitment_followup_service.dart';
import '../organism/organism_commitment_switch.dart';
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
  ///
  /// PR-1 试点实例上来自约定追问投影（`followupId` 形如
  /// `commitment:<root>:g<代次>`）；其余实例仍来自旧 `life_followups`
  /// （`lf_...`），且只取**已到期**的条目（不再提前 12 小时进提示）。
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

/// 可选能力：在**投递事务内**写"追问已完成"标记（PR-1 事务原子性）。
///
/// 生产实现是 [LifeProactiveContext]；旧测试替身不实现它时，旧
/// `life_followups` 路径仍保留提交后的 [ProactiveLifeContext.markFollowupAsked]
/// 兜底。约定追问（`commitment:<root>:g<代次>`）的占位始终由
/// `OwnerModelProactive` 经 organism 服务在提交事务内写入，不依赖本接口。
abstract interface class ProactiveFollowupCommitter {
  Future<void> markFollowupAskedInTx(
    Tx tx, {
    required String ownerId,
    required AiId ai,
    required String followupId,
    required DateTime askedAt,
  });
}

/// Default implementation backed by the daily plan and follow-up queue.
///
/// PR-1 起可选注入 [organism]（约定追问投影服务）：
/// * `off` / 未注入：旧 `life_followups` 路径（仅到期条目）；
/// * `shadow`：旁路记录事件并计算投影，但消息仍走旧路径（零额外模型调用 /
///   投递 / 配额）；
/// * `pilot`（仅匹配的 owner+ai）：追问候选由投影提供，旧 `life_followups`
///   不参与该实例的追问；候选锚点 = 有 ends_at 用 ends_at、否则 starts_at。
final class LifeProactiveContext
    implements ProactiveLifeContext, ProactiveFollowupCommitter {
  LifeProactiveContext({required this.scheduler, this.organism});

  final LifeScheduler scheduler;

  /// 约定追问投影服务；null 表示不启用投影（等价 off）。
  final OrganismCommitmentFollowups? organism;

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
        final current = plan.itemAt(minute);
        if (current != null) {
          // 只有"当前分钟确实落在计划项内"才写成正在发生。
          planScene = _scene(
            prefix: '今天${lifeMinuteLabel(current.start)}左右，我在',
            item: current,
          );
        } else {
          // 不在任何计划项内：过去项用"今天早些时候"，未来首项用"接下来"，
          // 绝不把未来计划写成正在发生（PR-1 回归修复）。
          LifePlanItem? past;
          for (final item in plan.items) {
            if (item.end <= minute) past = item;
          }
          LifePlanItem? future;
          for (final item in plan.items) {
            if (item.start > minute) {
              future = item;
              break;
            }
          }
          if (past != null) {
            planScene = _scene(
              prefix: '今天早些时候（${lifeMinuteLabel(past.start)}左右），我在',
              item: past,
            );
          } else if (future != null) {
            planScene = _scene(
              prefix: '接下来${lifeMinuteLabel(future.start)}左右，我打算在',
              item: future,
            );
          }
        }
      }
    } catch (_) {
      planScene = null;
    }

    // 约定追问投影：off 实例不采集、不推理；shadow 旁路计算但不驱动消息；
    // pilot 匹配实例用投影候选替代旧 life_followups。
    final organism = this.organism;
    final mode =
        organism?.modeFor(ownerId: ownerId, aiProfileId: ai.value) ??
        OrganismCommitmentMode.off;
    List<CommitmentFollowupCandidate>? projected;
    if (organism != null && mode != OrganismCommitmentMode.off) {
      try {
        await organism.syncCommitmentEvents(
          ownerId: ownerId,
          aiProfileId: ai.value,
        );
        projected = await organism.candidates(
          ownerId: ownerId,
          aiProfileId: ai.value,
          now: now,
        );
      } catch (_) {
        // 旁路失败不阻断既有路径；pilot 下没有候选就不追问。
        projected = null;
      }
    }

    String? followupWhat;
    String? followupId;
    if (mode == OrganismCommitmentMode.pilot) {
      final candidates = projected;
      if (candidates != null) {
        for (final candidate in candidates) {
          if (candidate.title.trim().isEmpty) continue;
          followupWhat = candidate.title;
          followupId = candidate.ref;
          break;
        }
      }
    } else {
      try {
        final followups = await scheduler.followups(ownerId, ai);
        final nowUtc = now.toUtc();
        final candidate =
            followups
                .where((item) => item.askedAt == null)
                // 到期才进提示：不再把未来 12 小时内的跟进提前写进 prompt。
                .where((item) => !item.dueAt.isAfter(nowUtc))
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
  }) async {
    if (isCommitmentFollowupRef(followupId)) {
      // 约定追问的占位只能在投递事务内写（原子）；事务外调用不落任何状态。
      return;
    }
    await scheduler.markFollowupAsked(ownerId, ai, followupId);
  }

  /// 投递事务内标记追问已完成。
  ///
  /// * 约定追问引用：写 `organism_commitment_followups` 唯一占位 + 追问事件；
  /// * 旧 `life_followups`：在同一事务内 `UPDATE life_followups SET asked_at`，
  ///   不再依赖提交后补写（崩溃不会导致重复追问）。
  @override
  Future<void> markFollowupAskedInTx(
    Tx tx, {
    required String ownerId,
    required AiId ai,
    required String followupId,
    required DateTime askedAt,
  }) async {
    if (isCommitmentFollowupRef(followupId)) {
      final organism = this.organism;
      if (organism == null) return;
      await organism.markFollowupAskedInTx(
        tx,
        ownerId: ownerId,
        aiProfileId: ai.value,
        ref: followupId,
        askedAt: askedAt,
      );
      return;
    }
    await tx.execute(
      'UPDATE life_followups SET asked_at=? WHERE id=? AND owner_id=? '
      'AND ai_profile_id=?',
      [askedAt.toUtc().toIso8601String(), followupId, ownerId, ai.value],
    );
  }

  String _scene({required String prefix, required LifePlanItem item}) {
    final note = item.note.trim();
    final place = placeLabel(item.place);
    final activity = activityLabel(item.activity);
    return '$prefix$place$activity${note.isEmpty ? '' : '，$note'}';
  }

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
