/// R3/W4 生活活动 → 空间/动作/占用/可见性的单一映射表。
///
/// 本表是纯数据 + 纯函数：日程推进、房间寻路、动作状态机和事实问答都从这里取
/// 同一份口径，不在别处再写活动→房间/标签的 if/switch。活动名沿用
/// `LifeActivity.name` 字符串（world 模块不 import ai 模块，避免新增跨模块边）。
///
/// 可见性分两层：
/// * 特权视图（本人/AI 自己/主人的内部快照）：可看到真实活动、房间与对齐锚点；
/// * 公开视图（街景/访客/非特权事实）：私密动作只显示通用标签（`休息`/`私人时间`），
///   不返回房间或实际动作，避免路径与问答泄露。
library;

import 'presence.dart' show PresenceMotion;

/// 活动可见性级别。
enum ActivityVisibility {
  public('public'),
  private('private');

  const ActivityVisibility(this.wire);
  final String wire;
}

/// 一项活动的完整映射。所有字段不可变、无 IO、无模型。
final class ActivityMapping {
  const ActivityMapping({
    required this.activity,
    required this.label,
    required this.action,
    required this.roomId,
    required this.visibility,
    required this.publicActivity,
    required this.publicLabel,
    required this.motion,
    this.fallbackRoomIds = const <String>[],
    this.capacity = 1,
    this.facingYaw = 0,
  });

  /// `LifeActivity.name` wire（稳定机器名）。
  final String activity;

  /// 中文表达标签（与 `lifeActivityLabels` 同口径）。
  final String label;

  /// 动作实例的固定动作类型（如 `read`/`cook`/`rest`）。
  final String action;

  /// 主目标房间（canonical manifest roomId）。
  final String roomId;

  /// 回退房间（仅用于有限重算：锁门/被占时按顺序尝试，不越权/不猜）。
  final List<String> fallbackRoomIds;

  final ActivityVisibility visibility;

  /// 公开投影使用的活动名；私密动作不得暴露真实活动名。
  final String publicActivity;

  /// 公开投影使用的标签。
  final String publicLabel;

  /// 动作对齐后（执行动作时）的 presence 动画姿态。
  final PresenceMotion motion;

  /// 单个动作占用点容量（W4 为 1；抽象占用点，不建 W5 座位实体）。
  final int capacity;

  /// 对齐朝向（弧度，three.js rotation.y 语义；0 朝 +z）。确定性值，非随机。
  final double facingYaw;

  bool get isPrivate => visibility == ActivityVisibility.private;

  /// 按优先级排列的候选房间：主房间在前，回退在后，去重且顺序稳定。
  List<String> get candidateRoomIds {
    final seen = <String>{};
    return <String>[
      for (final id in <String>[roomId, ...fallbackRoomIds])
        if (seen.add(id)) id,
    ];
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'activity': activity,
    'label': label,
    'action': action,
    'roomId': roomId,
    'fallbackRoomIds': fallbackRoomIds,
    'visibility': visibility.wire,
    'publicActivity': publicActivity,
    'publicLabel': publicLabel,
    'motion': motion.wire,
    'capacity': capacity,
    'facingYaw': facingYaw,
  };
}

/// 按受众裁剪后的活动投影；非特权视图对私密动作脱敏。
final class ActivityProjection {
  const ActivityProjection({
    required this.activity,
    required this.label,
    required this.action,
    required this.roomId,
    required this.visibility,
    required this.redacted,
  });

  /// 可公开的活动名（公开动作 = 真实值；私密动作 = publicActivity）。
  final String activity;
  final String label;

  /// 可公开的动作类型。
  final String action;

  /// 私密动作在非特权视图中为 null。
  final String? roomId;
  final ActivityVisibility visibility;

  /// 是否因私密动作而脱敏。
  final bool redacted;

  Map<String, Object?> toJson() => <String, Object?>{
    'activity': activity,
    'label': label,
    'action': action,
    if (roomId != null) 'roomId': roomId,
    'visibility': visibility.wire,
    'redacted': redacted,
  };
}

/// 15 项生活活动的 canonical 映射表。
///
/// 房间只使用 W1 canonical manifest 的稳定 roomId；私密动作（睡觉/起床/洗漱/
/// 洗澡/写日记）在公开投影中只保留通用状态，不泄露房间与实际动作。
const Map<String, ActivityMapping> worldActivityMappings =
    <String, ActivityMapping>{
      'sleeping': ActivityMapping(
        activity: 'sleeping',
        label: '睡觉',
        action: 'rest',
        roomId: 'master',
        visibility: ActivityVisibility.private,
        publicActivity: 'resting',
        publicLabel: '休息',
        motion: PresenceMotion.sit,
      ),
      'waking': ActivityMapping(
        activity: 'waking',
        label: '起床',
        action: 'wake',
        roomId: 'master',
        visibility: ActivityVisibility.private,
        publicActivity: 'resting',
        publicLabel: '休息',
        motion: PresenceMotion.sit,
      ),
      'washing': ActivityMapping(
        activity: 'washing',
        label: '洗漱',
        action: 'wash',
        roomId: 'guestbath',
        visibility: ActivityVisibility.private,
        publicActivity: 'privateTime',
        publicLabel: '私人时间',
        motion: PresenceMotion.idle,
      ),
      'cooking': ActivityMapping(
        activity: 'cooking',
        label: '做饭',
        action: 'cook',
        roomId: 'ldk',
        visibility: ActivityVisibility.public,
        publicActivity: 'cooking',
        publicLabel: '做饭',
        motion: PresenceMotion.idle,
      ),
      'eating': ActivityMapping(
        activity: 'eating',
        label: '吃饭',
        action: 'eat',
        roomId: 'ldk',
        fallbackRoomIds: <String>['tea'],
        visibility: ActivityVisibility.public,
        publicActivity: 'eating',
        publicLabel: '吃饭',
        motion: PresenceMotion.sit,
      ),
      'reading': ActivityMapping(
        activity: 'reading',
        label: '看书',
        action: 'read',
        roomId: 'study',
        fallbackRoomIds: <String>['ldk'],
        visibility: ActivityVisibility.public,
        publicActivity: 'reading',
        publicLabel: '看书',
        motion: PresenceMotion.sit,
      ),
      'writing': ActivityMapping(
        activity: 'writing',
        label: '写字',
        action: 'write',
        roomId: 'study',
        fallbackRoomIds: <String>['ldk'],
        visibility: ActivityVisibility.public,
        publicActivity: 'writing',
        publicLabel: '写字',
        motion: PresenceMotion.sit,
      ),
      'daydreaming': ActivityMapping(
        activity: 'daydreaming',
        label: '发呆',
        action: 'daydream',
        roomId: 'gallery',
        fallbackRoomIds: <String>['tea'],
        visibility: ActivityVisibility.public,
        publicActivity: 'daydreaming',
        publicLabel: '发呆',
        motion: PresenceMotion.idle,
      ),
      'tidying': ActivityMapping(
        activity: 'tidying',
        label: '整理房间',
        action: 'tidy',
        roomId: 'ldk',
        fallbackRoomIds: <String>['gallery'],
        visibility: ActivityVisibility.public,
        publicActivity: 'tidying',
        publicLabel: '整理房间',
        motion: PresenceMotion.idle,
      ),
      'wateringPlants': ActivityMapping(
        activity: 'wateringPlants',
        label: '浇花',
        action: 'waterPlants',
        roomId: 'ldk',
        fallbackRoomIds: <String>['gallery'],
        visibility: ActivityVisibility.public,
        publicActivity: 'wateringPlants',
        publicLabel: '浇花',
        motion: PresenceMotion.idle,
      ),
      'lookingOutside': ActivityMapping(
        activity: 'lookingOutside',
        label: '看窗外',
        action: 'lookOutside',
        roomId: 'foyer',
        visibility: ActivityVisibility.public,
        publicActivity: 'lookingOutside',
        publicLabel: '看窗外',
        motion: PresenceMotion.idle,
      ),
      'listeningToMusic': ActivityMapping(
        activity: 'listeningToMusic',
        label: '听歌',
        action: 'listenMusic',
        roomId: 'ldk',
        fallbackRoomIds: <String>['gallery'],
        visibility: ActivityVisibility.public,
        publicActivity: 'listeningToMusic',
        publicLabel: '听歌',
        motion: PresenceMotion.idle,
      ),
      'bathing': ActivityMapping(
        activity: 'bathing',
        label: '洗澡',
        action: 'bathe',
        roomId: 'masterbath',
        visibility: ActivityVisibility.private,
        publicActivity: 'privateTime',
        publicLabel: '私人时间',
        motion: PresenceMotion.idle,
      ),
      'writingDiary': ActivityMapping(
        activity: 'writingDiary',
        label: '写日记',
        action: 'writeDiary',
        roomId: 'study',
        visibility: ActivityVisibility.private,
        publicActivity: 'privateTime',
        publicLabel: '私人时间',
        motion: PresenceMotion.sit,
      ),
      'waitingForYou': ActivityMapping(
        activity: 'waitingForYou',
        label: '等你消息',
        action: 'waitForYou',
        roomId: 'foyer',
        visibility: ActivityVisibility.public,
        publicActivity: 'waitingForYou',
        publicLabel: '等你消息',
        motion: PresenceMotion.sit,
      ),
    };

/// 查映射；未知活动返回 null（不猜测默认房间）。
ActivityMapping? activityMappingOf(String activity) =>
    worldActivityMappings[activity];

/// 按受众裁剪映射；未知活动返回 null。
///
/// [privileged] 为 true 表示本人/AI 自己/主人的内部事实视图；false 表示公开视图，
/// 私密动作只返回通用标签且不带房间。
ActivityProjection? projectActivity(
  String activity, {
  required bool privileged,
}) {
  final mapping = worldActivityMappings[activity];
  if (mapping == null) return null;
  if (privileged || !mapping.isPrivate) {
    return ActivityProjection(
      activity: mapping.activity,
      label: mapping.label,
      action: mapping.action,
      roomId: mapping.roomId,
      visibility: mapping.visibility,
      redacted: false,
    );
  }
  return ActivityProjection(
    activity: mapping.publicActivity,
    label: mapping.publicLabel,
    action: mapping.publicActivity,
    roomId: null,
    visibility: mapping.visibility,
    redacted: true,
  );
}
