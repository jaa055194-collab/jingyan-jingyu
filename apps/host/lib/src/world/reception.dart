/// FR-37「主人不在时其 AI 可接待（默认开、可关）」的持久化设置。
///
/// 每个别墅主人（账号）一份设置；从未配置过的主人返回默认值「接待开」。
/// 开关只是拜访判定的一个输入：好友可进小院、室内需邀请等规则不变，
/// 关闭后主人在场时的正常拜访不受影响，只在主人不在时拒绝 AI 接待。
library;

import 'package:jingyu_core/jingyu_core.dart';

/// 一位主人的接待设置。
class ReceptionSettings {
  const ReceptionSettings({
    required this.ownerId,
    required this.aiReceivesWhileAbsent,
    required this.updatedAt,
  });

  final String ownerId;

  /// 主人不在时其 AI 是否接待来访（需求默认开）。
  final bool aiReceivesWhileAbsent;

  /// 默认设置（接待开）的时间戳；持久化行以 `world_reception_settings` 为准。
  final DateTime updatedAt;

  Map<String, Object?> toJson() => {
    'ownerId': ownerId,
    'aiReceivesWhileAbsent': aiReceivesWhileAbsent,
    'updatedAt': updatedAt.toUtc().toIso8601String(),
  };
}

/// 接待设置存取。SQLite 实现与 `DatabaseVisitAccessPolicy` 共用
/// `world_reception_settings` 表（迁移 907），保证开关真实影响拜访判定。
abstract interface class ReceptionSettingsStore {
  /// 读取设置；从未配置过的主人返回默认值（AI 接待开），不报错。
  Future<Result<ReceptionSettings>> get(String ownerId);

  /// 更新开关并持久化；返回落库后的设置。
  Future<Result<ReceptionSettings>> set({
    required String ownerId,
    required bool aiReceivesWhileAbsent,
  });
}

/// 内存实现，供默认模块装配与路由测试使用。
class InMemoryReceptionSettingsStore implements ReceptionSettingsStore {
  InMemoryReceptionSettingsStore({this.clock = const SystemClock()});

  final Clock clock;
  final Map<String, ReceptionSettings> _settings =
      <String, ReceptionSettings>{};

  @override
  Future<Result<ReceptionSettings>> get(String ownerId) async {
    try {
      validateId(ownerId, kind: 'owner');
    } on FormatException {
      return err(FailureCode.invalidArgument, 'bad owner id');
    }
    final existing = _settings[ownerId];
    if (existing != null) return Ok(existing);
    return Ok(_defaultSettings(ownerId));
  }

  @override
  Future<Result<ReceptionSettings>> set({
    required String ownerId,
    required bool aiReceivesWhileAbsent,
  }) async {
    try {
      validateId(ownerId, kind: 'owner');
    } on FormatException {
      return err(FailureCode.invalidArgument, 'bad owner id');
    }
    final settings = ReceptionSettings(
      ownerId: ownerId,
      aiReceivesWhileAbsent: aiReceivesWhileAbsent,
      updatedAt: clock.now().toUtc(),
    );
    _settings[ownerId] = settings;
    return Ok(settings);
  }

  ReceptionSettings _defaultSettings(String ownerId) => ReceptionSettings(
    ownerId: ownerId,
    aiReceivesWhileAbsent: true,
    updatedAt: clock.now().toUtc(),
  );
}
