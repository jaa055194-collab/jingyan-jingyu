/// 纯 M12 上传配额策略；本策略不执行磁盘 I/O、上传或持久化。
///
/// 所有大小均为字节。默认每账号聊天配额 1 GiB = 1024^3，
/// 满额拦截阈值 50 MiB = 50 * 1024^2，分片 8 MiB = 8 * 1024^2
/// （二进制单位，避免 GB/MB 十进制歧义）。
///
/// R3/A4 口径（GPT大人 2026-12-20 对齐）：
/// * 聊天配额计量视频、语音、普通文件；图片与文字排除；VRM/Live2D 独立计量。
/// * 并发准入使用 `effectiveUsed = usedBytes + reservedBytes`，由调用方在
///   SQLite 写事务内串行化。
/// * 达到 80% 告警；达到 100% 只拦截大于 50 MiB 的新视频/普通文件；满额后
///   ≤ 50 MiB 文件、语音、文字与图片仍可发送（允许的小文件如实计量）。
/// * 全局磁盘剩余严格低于 10% 时停止全部新上传并告警，优先保护数据库。
library;

import 'package:jingyu_core/jingyu_core.dart';

import '../storage/database.dart';

/// 上传路径使用的配额账本端口。
///
/// 纯策略与持久化实现分离：实现（SQLite 账本）由生命周期模块装配，
/// 附件服务只依赖这里声明的端口，避免引入新的跨模块依赖。
abstract interface class UploadQuotaLedger {
  /// 当前磁盘剩余/总量（字节）。
  Future<({int freeBytes, int totalBytes})> diskSpace();

  /// 在调用方事务内评估并预占一次上传（按 `(owner, uploadId)` 唯一）。
  Future<Result<QuotaDecision>> reserveInTransaction(
    Tx tx, {
    required String ownerAccountId,
    required String uploadId,
    required UploadKind kind,
    required int declaredBytes,
    required ({int freeBytes, int totalBytes}) disk,
    DateTime? at,
    Duration? ttl,
  });

  /// 预占状态：`reserved` / `settled` / `released` / `expired` / null。
  Future<String?> reservationStatus(
    Tx tx, {
    required String ownerAccountId,
    required String uploadId,
    DateTime? at,
  });

  /// 完成结算：把预占转换为 `(owner, attachmentId)` 对象。
  Future<Result<void>> settleInTransaction(
    Tx tx, {
    required String ownerAccountId,
    required String uploadId,
    required String attachmentId,
    DateTime? at,
  });

  /// 释放一次预占（中止/失败，幂等）。
  Future<void> releaseInTransaction(
    Tx tx, {
    required String ownerAccountId,
    required String uploadId,
    DateTime? at,
  });

  /// 对象被删除后重算用量与阈值状态。
  Future<void> onAttachmentDeletedInTransaction(
    Tx tx, {
    required String ownerAccountId,
    DateTime? at,
  });
}

/// 磁盘剩余/总容量探测（字节）。生产装配接入真实存储卷探测，测试可注入假实现。
typedef QuotaDiskProbe = Future<({int freeBytes, int totalBytes})> Function();

/// FR-63 明确列出的上传与消息类别。
enum UploadKind { text, image, video, voice, file, live2d }

/// 一次策略评估的可观察结果。
class QuotaDecision {
  const QuotaDecision({
    required this.quotaWarning,
    required this.diskWarning,
    required this.countedBytes,
    required this.chunkSizeBytes,
    this.effectiveUsedBytes = 0,
  });

  final bool quotaWarning;
  final bool diskWarning;
  final int countedBytes;
  final int chunkSizeBytes;

  /// 评估时的 `usedBytes + reservedBytes`（已用 + 在途预占）。
  final int effectiveUsedBytes;
}

/// 纯函数式配额与磁盘上传闸门。
class QuotaPolicy {
  QuotaPolicy._();

  /// 默认每账号聊天配额：1 GiB（老板 2026-12-20 由 20 GB 调整为每人 1G）。
  static const int defaultQuotaBytes = 1024 * 1024 * 1024;
  static const int maximumFileBytesAtFullQuota = 50 * 1024 * 1024;
  static const int chunkSizeBytes = 8 * 1024 * 1024;

  /// 计入聊天配额的类别：视频、语音、普通文件。
  ///
  /// 图片与文字不计量；VRM/Live2D 按独立通道计量，不计入聊天配额。
  static bool isMetered(UploadKind kind) => switch (kind) {
    UploadKind.video || UploadKind.voice || UploadKind.file => true,
    UploadKind.text || UploadKind.image || UploadKind.live2d => false,
  };

  /// 是否达到 80% 告警阈值。用除法/余数比较避免大整数乘 100 溢出。
  static bool isWarning(int effectiveUsedBytes, int quotaBytes) =>
      effectiveUsedBytes >=
      quotaBytes ~/ 5 * 4 + (quotaBytes % 5 * 4 + 4) ~/ 5;

  /// 是否达到/超过 100% 配额。
  static bool isFull(int effectiveUsedBytes, int quotaBytes) =>
      effectiveUsedBytes >= quotaBytes;

  /// 磁盘剩余是否严格低于 10%。避免 `free * 10` 溢出。
  static bool isDiskBelowTenPercent(int freeBytes, int totalBytes) =>
      freeBytes < totalBytes ~/ 10 ||
      (totalBytes % 10 != 0 && freeBytes == totalBytes ~/ 10);

  static Result<QuotaDecision> evaluate({
    required int usedBytes,
    int reservedBytes = 0,
    int quotaBytes = defaultQuotaBytes,
    required UploadKind kind,
    required int uploadBytes,
    required int diskFreeBytes,
    required int diskTotalBytes,
  }) {
    if (usedBytes < 0 ||
        reservedBytes < 0 ||
        quotaBytes <= 0 ||
        uploadBytes < 0 ||
        diskFreeBytes < 0 ||
        diskTotalBytes <= 0 ||
        diskFreeBytes > diskTotalBytes) {
      return err(FailureCode.invalidArgument, '配额策略输入不合法');
    }

    // Division/remainder comparisons avoid overflowing when multiplying
    // otherwise-valid native integers by 100 or 10.
    final diskBelowTenPercent = isDiskBelowTenPercent(
      diskFreeBytes,
      diskTotalBytes,
    );
    final diskWarning = diskBelowTenPercent;
    final effectiveUsed = usedBytes + reservedBytes;
    final quotaWarning = isWarning(effectiveUsed, quotaBytes);
    final countedBytes = isMetered(kind) ? uploadBytes : 0;
    final decision = QuotaDecision(
      quotaWarning: quotaWarning,
      diskWarning: diskWarning,
      countedBytes: countedBytes,
      chunkSizeBytes: chunkSizeBytes,
      effectiveUsedBytes: effectiveUsed,
    );

    if (diskBelowTenPercent) {
      return Err(
        Failure(
          FailureCode.budgetExhausted,
          '磁盘剩余空间低于 10%',
          details: {'reason': 'disk', 'diskWarning': true},
        ),
      );
    }

    // Full means effectiveUsed >= quota. Only new video/ordinary files larger
    // than 50 MiB are blocked; small files and voice remain permitted and are
    // still metered truthfully (actual usage may exceed the default quota).
    final atOrAboveQuota = isFull(effectiveUsed, quotaBytes);
    if (atOrAboveQuota &&
        (kind == UploadKind.video || kind == UploadKind.file) &&
        uploadBytes > maximumFileBytesAtFullQuota) {
      return Err(
        Failure(
          FailureCode.budgetExhausted,
          '配额已满，拒绝大于 50 MiB 的新文件',
          details: {'reason': 'quota', 'quotaWarning': true},
        ),
      );
    }
    return Ok(decision);
  }
}

/// 每个账号独立的进程内并发上传计数闸门。
///
/// 调用方必须在上传结束或失败时释放取得的 permit；permit 由创建它的
/// gate 校验，重复释放、跨 gate 释放均返回失败，不会增加可用名额。
class UploadGate {
  UploadGate({this.maximumConcurrentPerAccount = 3})
    : assert(maximumConcurrentPerAccount > 0);

  final int maximumConcurrentPerAccount;
  final Map<String, Set<UploadPermit>> _active = {};

  Result<UploadPermit> acquire(String accountId) {
    if (accountId.trim().isEmpty) {
      return err(FailureCode.invalidArgument, '账号标识不能为空');
    }
    final permits = _active.putIfAbsent(accountId, () => <UploadPermit>{});
    if (permits.length >= maximumConcurrentPerAccount) {
      return err(FailureCode.rateLimited, '该账号并发上传数已达上限');
    }
    final permit = UploadPermit._(this, accountId);
    permits.add(permit);
    return Ok(permit);
  }

  Result<void> release(UploadPermit permit) {
    if (!identical(permit._owner, this) || !permit._active) {
      return err(FailureCode.invalidArgument, '上传许可无效或已释放');
    }
    final permits = _active[permit.accountId];
    if (permits == null || !permits.remove(permit)) {
      return err(FailureCode.invalidArgument, '上传许可无效或已释放');
    }
    permit._active = false;
    if (permits.isEmpty) _active.remove(permit.accountId);
    return const Ok<void>(null);
  }
}

/// 一次上传闸门名额；不可自行构造。
class UploadPermit {
  UploadPermit._(this._owner, this.accountId);

  final UploadGate _owner;
  final String accountId;
  bool _active = true;
}
