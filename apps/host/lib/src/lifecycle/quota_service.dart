/// M12 quota 接入层：把纯 [QuotaPolicy] 与账号用量账本、磁盘状态、并发闸门接在一起。
///
/// R3/A4：生产装配注入 [QuotaLedger]（SQLite 对象计量 + 上传预占/结算 +
/// 阈值事件 + 真实磁盘探测）；未注入账本的独立夹具继续使用 [QuotaStore]
/// 内存/SQLite 累加账本，保持既有契约测试兼容。
library;

import 'package:jingyu_core/jingyu_core.dart';

import 'quota.dart';
import 'quota_ledger.dart';

/// 磁盘剩余/总量（字节）。
class DiskSpace {
  const DiskSpace({required this.freeBytes, required this.totalBytes});

  final int freeBytes;
  final int totalBytes;

  /// 未知磁盘信息时的保守默认：100% 空闲，不触发磁盘告警。
  static const DiskSpace unknown = DiskSpace(freeBytes: 1, totalBytes: 1);
}

/// 每账号配额用量账本 + 全局磁盘状态（旧累加式实现）。
///
/// 实现只做计数，不做策略判断；非法输入（负字节、free > total）抛
/// [ArgumentError]，属于调用方编程缺陷，不是可预期业务失败。
abstract class QuotaStore {
  Future<int> usedBytes(String accountId);

  Future<void> addUsage(String accountId, int bytes);

  Future<void> setUsedBytes(String accountId, int bytes);

  Future<DiskSpace> diskSpace();

  Future<void> setDiskSpace({required int freeBytes, required int totalBytes});
}

/// 内存实现：框架与测试使用。
class InMemoryQuotaStore implements QuotaStore {
  final Map<String, int> _used = <String, int>{};
  DiskSpace _disk = DiskSpace.unknown;

  @override
  Future<int> usedBytes(String accountId) async => _used[accountId] ?? 0;

  @override
  Future<void> addUsage(String accountId, int bytes) async {
    if (bytes < 0) {
      throw ArgumentError.value(bytes, 'bytes', '用量增量不能为负');
    }
    _used[accountId] = (_used[accountId] ?? 0) + bytes;
  }

  @override
  Future<void> setUsedBytes(String accountId, int bytes) async {
    if (bytes < 0) {
      throw ArgumentError.value(bytes, 'bytes', '用量不能为负');
    }
    _used[accountId] = bytes;
  }

  @override
  Future<DiskSpace> diskSpace() async => _disk;

  @override
  Future<void> setDiskSpace({
    required int freeBytes,
    required int totalBytes,
  }) async {
    if (freeBytes < 0 || totalBytes <= 0 || freeBytes > totalBytes) {
      throw ArgumentError('非法磁盘空间：free=$freeBytes total=$totalBytes');
    }
    _disk = DiskSpace(freeBytes: freeBytes, totalBytes: totalBytes);
  }
}

/// 面向路由/上传流程的 quota 门面。
class QuotaService {
  QuotaService({
    QuotaStore? store,
    QuotaLedger? ledger,
    int? quotaBytes,
    UploadGate? gate,
  }) : _store = store ?? InMemoryQuotaStore(),
       _ledger = ledger,
       _quotaBytes =
           quotaBytes ?? ledger?.quotaBytes ?? QuotaPolicy.defaultQuotaBytes,
       gate = gate ?? UploadGate();

  final QuotaStore _store;
  final QuotaLedger? _ledger;
  final int _quotaBytes;

  /// 当前生效的每账号聊天配额（字节）。
  int get quotaBytes => _ledger?.quotaBytes ?? _quotaBytes;

  /// 注入的 SQLite 账本；未注入时为 null。
  QuotaLedger? get ledger => _ledger;

  /// 单账号并发上传 ≤3（B-6）。
  final UploadGate gate;

  /// 结合账本用量与磁盘状态评估一次上传；不写账、不预占。
  Future<Result<QuotaDecision>> evaluate({
    required String accountId,
    required UploadKind kind,
    required int uploadBytes,
  }) async {
    if (accountId.trim().isEmpty) {
      return err(FailureCode.invalidArgument, '账号标识不能为空');
    }
    final ledger = _ledger;
    if (ledger != null) {
      final usage = await ledger.usage(accountId);
      final disk = await diskSpace();
      return QuotaPolicy.evaluate(
        usedBytes: usage.usedBytes,
        reservedBytes: usage.reservedBytes,
        quotaBytes: ledger.quotaBytes,
        kind: kind,
        uploadBytes: uploadBytes,
        diskFreeBytes: disk.freeBytes,
        diskTotalBytes: disk.totalBytes,
      );
    }
    final used = await _store.usedBytes(accountId);
    final disk = await _store.diskSpace();
    return QuotaPolicy.evaluate(
      usedBytes: used,
      quotaBytes: quotaBytes,
      kind: kind,
      uploadBytes: uploadBytes,
      diskFreeBytes: disk.freeBytes,
      diskTotalBytes: disk.totalBytes,
    );
  }

  /// 旧累加账本的上传记账（文字/图片/VRM 为 0，不累加）。
  Future<Result<void>> commit({
    required String accountId,
    required QuotaDecision decision,
  }) async {
    if (decision.countedBytes > 0) {
      await _store.addUsage(accountId, decision.countedBytes);
    }
    return const Ok<void>(null);
  }

  /// 当前已用配额字节（只读；账本模式下按对象实时聚合）。
  Future<int> usedBytes(String accountId) async {
    final ledger = _ledger;
    if (ledger != null) return (await ledger.usage(accountId)).usedBytes;
    return _store.usedBytes(accountId);
  }

  /// 当前在途预占字节（旧累加账本无预占，恒为 0）。
  Future<int> reservedBytes(String accountId) async {
    final ledger = _ledger;
    if (ledger != null) return (await ledger.usage(accountId)).reservedBytes;
    return 0;
  }

  /// 当前用量快照（含告警与阈值事件）。
  Future<QuotaUsage> usage(String accountId) async {
    final ledger = _ledger;
    if (ledger != null) return ledger.usage(accountId);
    final used = await _store.usedBytes(accountId);
    return QuotaUsage(
      usedBytes: used,
      reservedBytes: 0,
      quotaBytes: quotaBytes,
      quotaWarning: QuotaPolicy.isWarning(used, quotaBytes),
      aboveFull: QuotaPolicy.isFull(used, quotaBytes),
      alerts: const <QuotaAlert>[],
    );
  }

  /// 最近阈值告警事件（旧累加账本没有持久化事件）。
  Future<List<QuotaAlert>> alerts(String accountId, {int limit = 20}) async {
    final ledger = _ledger;
    if (ledger == null) return const <QuotaAlert>[];
    return ledger.alerts(accountId, limit: limit);
  }

  /// 当前磁盘状态（账本模式使用真实卷探测/注入探针）。
  Future<DiskSpace> diskSpace() async {
    final ledger = _ledger;
    if (ledger != null) {
      final value = await ledger.diskSpace();
      return DiskSpace(freeBytes: value.freeBytes, totalBytes: value.totalBytes);
    }
    return _store.diskSpace();
  }

  Result<UploadPermit> acquireUploadSlot(String accountId) =>
      gate.acquire(accountId);

  Result<void> releaseUploadSlot(UploadPermit permit) => gate.release(permit);

  /// 启动/按需对账（释放超时预占、重算缓存用量与阈值状态）。
  Future<QuotaReconcileReport> reconcile({String? ownerAccountId}) async {
    final ledger = _ledger;
    if (ledger == null) {
      return const QuotaReconcileReport(
        releasedReservations: 0,
        syncedOwners: 0,
        alertsCreated: 0,
      );
    }
    return ledger.reconcile(ownerAccountId: ownerAccountId);
  }

  /// 兼容旧上传预检路由：账本模式下真实预占；旧模式仅评估。
  Future<Result<QuotaDecision>> reserveCompat({
    required String accountId,
    required String permitId,
    required UploadKind kind,
    required int uploadBytes,
  }) {
    final ledger = _ledger;
    if (ledger == null) {
      return evaluate(
        accountId: accountId,
        kind: kind,
        uploadBytes: uploadBytes,
      );
    }
    return ledger.reserveCompat(
      ownerAccountId: accountId,
      permitId: permitId,
      kind: kind,
      declaredBytes: uploadBytes,
    );
  }

  /// 兼容旧上传记用量路由：账本模式下真实结算；旧模式累加。
  Future<Result<void>> settleCompat({
    required String accountId,
    required String permitId,
    required UploadKind kind,
    required int countedBytes,
    required QuotaDecision decision,
  }) {
    final ledger = _ledger;
    if (ledger == null) {
      return commit(accountId: accountId, decision: decision);
    }
    return ledger.settleCompat(
      ownerAccountId: accountId,
      permitId: permitId,
      kind: kind,
      actualBytes: countedBytes,
    );
  }

  /// 释放兼容预占（账本模式）。
  Future<void> releaseCompat({
    required String accountId,
    required String permitId,
  }) async {
    await _ledger?.releaseCompat(ownerAccountId: accountId, permitId: permitId);
  }
}
