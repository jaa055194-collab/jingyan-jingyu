/// R3/E2 备份配置（FR-64）。
///
/// 只含公开配置：备份根目录、独立证据目录、`age` 可执行文件路径与**公钥**
/// 收件人、保留天数、可选远端目录。绝不包含 `age` 身份（私钥）、口令或任何
/// 明文秘密；身份只属于操作者/恢复流程，不在宿主配置里。
library;

import 'dart:io';

/// 配置不完整/不安全（fail-closed：备份不运行，绝不降级为明文）。
class BackupConfigException implements Exception {
  const BackupConfigException(this.problems);

  final List<String> problems;

  @override
  String toString() => 'BackupConfigException(${problems.join('; ')})';
}

/// 备份配置。
class BackupConfig {
  const BackupConfig({
    required this.dataDir,
    required this.backupRoot,
    this.backupRootExplicit = true,
    this.enabled = true,
    this.evidenceDir,
    this.databasePath,
    this.mediaDir,
    this.vrmDir,
    this.requireSecondDisk = true,
    this.allowSameVolumeOverride = false,
    this.agePath,
    this.recipientPublicKey,
    this.retentionDays = 30,
    this.includeVrm = true,
    this.excludeVrmFlagged = false,
    this.remoteRoot,
    this.scheduleTime = '03:30',
    this.holdTtl = const Duration(hours: 1),
    this.evidenceSyncTimeout = const Duration(seconds: 5),
  });

  /// 数据目录（含 host.sqlite 与 media/、vrm/）。
  final String dataDir;

  /// 第二物理磁盘上的备份根目录；归档写到 `<backupRoot>/snapshots/`。
  final String backupRoot;
  final bool backupRootExplicit;
  final bool enabled;

  /// 独立证据日志目录；默认 `<backupRoot>/evidence/`（第二磁盘，且不在任何 tar 内）。
  final String? evidenceDir;

  /// 活库文件路径；默认 `<dataDir>/host.sqlite`。
  final String? databasePath;

  /// 附件媒体根；默认 `<dataDir>/media`。
  final String? mediaDir;

  /// 已上传 VRM 模型字节根；默认 `<dataDir>/vrm`。
  final String? vrmDir;

  /// 是否强制备份根与数据目录不在同一存储卷（默认 true）。
  final bool requireSecondDisk;

  /// 操作者显式覆盖同卷限制；使用时在台账 `manifest_json` 记录。
  final bool allowSameVolumeOverride;

  /// 受信任 `age` 可执行文件绝对路径（不随包分发）。
  final String? agePath;

  /// `age` 收件人公钥（`age1...`）。
  final String? recipientPublicKey;

  /// 本地/远端保留天数（默认 30）。
  final int retentionDays;

  /// 是否备份已上传 VRM 模型（字节 + 索引摘要）。设备本地模型从不上传宿主，
  /// 因此天然不在备份内。
  final bool includeVrm;

  /// 为 true 时跳过 `vrm_assets.backup_excluded = 1` 的行（默认 false：宿主上
  /// 已上传的模型字节纳入 FR-64 备份；该标志只用于导出/导入索引排除）。
  final bool excludeVrmFlagged;

  /// 可选远端目录（ciphertext-only 目录 sink）；null 表示不启用远端。
  final String? remoteRoot;

  /// 每日调度时刻（`HH:mm`，宿主本地时区；调度器由装配层实现）。
  final String scheduleTime;

  /// 备份期间 A4 持有的 TTL。
  final Duration holdTtl;

  /// 步骤 0 证据同步的等待上限。
  final Duration evidenceSyncTimeout;

  String get resolvedDatabasePath =>
      databasePath ?? _join(dataDir, 'host.sqlite');

  String get resolvedMediaDir => mediaDir ?? _join(dataDir, 'media');

  String get resolvedVrmDir => vrmDir ?? _join(dataDir, 'vrm');

  String get resolvedEvidenceDir =>
      evidenceDir ?? _join(backupRoot, 'evidence');

  /// 归档目录。
  String get snapshotsDir => _join(backupRoot, 'snapshots');

  /// 下一个每日调度时刻（严格晚于 [now]）；[now] 为 UTC 时返回 UTC，否则本地。
  DateTime nextScheduledRun(DateTime now) {
    final parts = scheduleTime.split(':');
    final hour = int.parse(parts[0]);
    final minute = int.parse(parts[1]);
    DateTime at(int dayOffset) => now.isUtc
        ? DateTime.utc(now.year, now.month, now.day + dayOffset, hour, minute)
        : DateTime(now.year, now.month, now.day + dayOffset, hour, minute);
    final today = at(0);
    return today.isAfter(now) ? today : at(1);
  }

  /// 配置问题列表（空表示可用）。
  List<String> problems() {
    final out = <String>[];
    if (!enabled) return out;
    if (!_isAbsolute(dataDir)) out.add('data_dir_not_absolute');
    if (!_isAbsolute(backupRoot)) out.add('backup_root_not_absolute');
    if (!backupRootExplicit) out.add('backup_root_unset');
    if (retentionDays < 1 || retentionDays > 3650) {
      out.add('retention_days_out_of_range');
    }
    final evidence = resolvedEvidenceDir;
    if (!_isInside(backupRoot, evidence)) {
      out.add('evidence_dir_outside_backup_root');
    }
    final age = agePath;
    if (age == null || age.isEmpty || !_isAbsolute(age)) {
      out.add('age_path_not_absolute');
    } else if (Platform.isWindows && !age.toLowerCase().endsWith('.exe')) {
      out.add('age_path_not_executable');
    }
    final recipient = recipientPublicKey;
    if (recipient == null || !_recipientPattern.hasMatch(recipient)) {
      out.add('age_recipient_invalid');
    }
    final remote = remoteRoot;
    if (remote != null &&
        (remote.isEmpty ||
            !_isAbsolute(remote) ||
            _isInside(backupRoot, remote))) {
      out.add('remote_root_invalid');
    }
    final schedule = scheduleTime;
    if (!_schedulePattern.hasMatch(schedule)) out.add('schedule_time_invalid');
    return out;
  }

  /// 配置无效时抛 [BackupConfigException]。
  void validate() {
    final issues = problems();
    if (issues.isNotEmpty) throw BackupConfigException(issues);
  }

  /// 从环境变量构造配置；只读公开配置（无身份/口令/明文秘密）。
  factory BackupConfig.fromEnvironment(
    Map<String, String> env, {
    required String dataDir,
  }) {
    String? envValue(String key) {
      final value = env[key];
      if (value == null) return null;
      final trimmed = value.trim();
      return trimmed.isEmpty ? null : trimmed;
    }

    bool flag(String key, {bool fallback = false}) {
      final value = envValue(key)?.toLowerCase();
      if (value == null) return fallback;
      return value == '1' || value == 'true' || value == 'yes';
    }

    final root = envValue('JINGYU_BACKUP_ROOT');
    final retentionRaw = envValue('JINGYU_BACKUP_RETENTION_DAYS');
    final retention = retentionRaw == null
        ? 30
        : (int.tryParse(retentionRaw) ?? -1);
    return BackupConfig(
      dataDir: dataDir,
      backupRoot: root ?? _join(dataDir, 'backup-unset'),
      backupRootExplicit: root != null,
      enabled: flag('JINGYU_BACKUP_ENABLED', fallback: root != null),
      evidenceDir: envValue('JINGYU_BACKUP_EVIDENCE_DIR'),
      requireSecondDisk: flag(
        'JINGYU_BACKUP_REQUIRE_SECOND_DISK',
        fallback: true,
      ),
      allowSameVolumeOverride: flag('JINGYU_BACKUP_ALLOW_SAME_VOLUME'),
      agePath: envValue('JINGYU_AGE_PATH'),
      recipientPublicKey: envValue('JINGYU_BACKUP_AGE_RECIPIENT'),
      retentionDays: retention,
      includeVrm: flag('JINGYU_BACKUP_INCLUDE_VRM', fallback: true),
      excludeVrmFlagged: flag('JINGYU_BACKUP_EXCLUDE_VRM_FLAGGED'),
      remoteRoot: envValue('JINGYU_BACKUP_REMOTE_DIR'),
      scheduleTime: envValue('JINGYU_BACKUP_SCHEDULE') ?? '03:30',
    );
  }

  static final RegExp _recipientPattern = RegExp(r'^age1[0-9a-z]{58}$');
  static final RegExp _schedulePattern = RegExp(r'^([01]\d|2[0-3]):[0-5]\d$');

  static String _join(String root, String leaf) {
    if (root.endsWith('/') || root.endsWith('\\')) return '$root$leaf';
    return '$root${Platform.pathSeparator}$leaf';
  }
}

bool _isAbsolute(String path) {
  if (path.isEmpty) return false;
  if (path.startsWith('/') || path.startsWith('\\')) return true;
  if (path.length >= 3 &&
      path[1] == ':' &&
      (path[2] == '\\' || path[2] == '/')) {
    return true;
  }
  return false;
}

String _normalize(String path) {
  final replaced = path.replaceAll('\\', '/');
  final parts = <String>[];
  for (final segment in replaced.split('/')) {
    if (segment.isEmpty || segment == '.') continue;
    if (segment == '..') {
      if (parts.isNotEmpty) parts.removeLast();
      continue;
    }
    parts.add(segment);
  }
  return parts.join('/');
}

/// [child] 是否等于或位于 [parent] 之内（按规范化路径，大小写不敏感比较）。
bool _isInside(String parent, String child) {
  final p = _normalize(parent).toLowerCase();
  final c = _normalize(child).toLowerCase();
  return c == p || c.startsWith('$p/');
}
