/// M12 lifecycle 宿主模块：装配 quota / 清理 / 导出导入 / 离开，并挂载 HTTP 路由。
///
/// 路由常量来自 `Routes.lifecycle*`（只追加，未改既有路径）。所有路由默认要求登录；
/// 处理函数一律以 `request.principal!.accountId` 作为 owner，绝不信任请求体里的账号，
/// 从而实现 owner 隔离；"不存在/无权"统一 404（防探测）。
///
/// 上传预检复用既有 [QuotaService] 的 `UploadGate`：预检占用一个并发名额并返回
/// permitId，记用量时释放名额并累加已用字节；未知/跨账号 permit 一律 404。
library;

import 'dart:async';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import '../audit/audit_log.dart';
import 'backup_drill.dart';
import 'backup_models.dart';
import 'backup_rotation.dart';
import 'backup_snapshot_service.dart';
import 'cleanup.dart';
import 'departure.dart';
import 'export.dart';
import 'export_package.dart';
import 'import.dart';
import 'import_package.dart';
import 'quota.dart';
import 'quota_service.dart';

/// 一次已预检、待记用量的上传。
class _PendingUpload {
  _PendingUpload({
    required this.accountId,
    required this.permit,
    required this.decision,
    required this.kind,
    required this.uploadBytes,
  });

  final String accountId;
  final UploadPermit permit;
  final QuotaDecision decision;
  final UploadKind kind;
  final int uploadBytes;
}

/// 生命周期模块。
class LifecycleModule extends HostModule {
  factory LifecycleModule({
    Clock clock = const SystemClock(),
    AuditLog? audit,
    QuotaService? quota,
    CleanupService? cleanup,
    ExportService? exportService,
    ExportPackageService? exportPackageService,
    ImportService? importService,
    DepartureService? departure,
    ImportSink? importSink,
    ImportPackageService? importPackageService,
    BackupSnapshotService? backupSnapshots,
    BackupRotationService? backupRotations,
    BackupDrillService? backupDrills,
  }) {
    final effectiveAudit = audit ?? InMemoryAuditLog(clock: clock);
    return LifecycleModule._(
      clock: clock,
      quota: quota ?? QuotaService(store: InMemoryQuotaStore()),
      cleanup:
          cleanup ??
          CleanupService(
            store: InMemoryCleanupStore(),
            clock: clock,
            audit: effectiveAudit,
          ),
      exportService:
          exportService ??
          ExportService(source: InMemoryExportSource(), clock: clock),
      exportPackageService:
          exportPackageService ??
          ExportPackageService(
            source: InMemoryExportSource(),
            clock: clock,
            store: InMemoryExportPackageStore(),
          ),
      importService: importService ?? ImportService(),
      departure:
          departure ??
          DepartureService(
            store: InMemoryDepartureStore(),
            clock: clock,
            audit: effectiveAudit,
          ),
      importSink: importSink ?? InMemoryImportSink(),
      importPackageService: importPackageService,
      backupSnapshots: backupSnapshots,
      backupRotations: backupRotations,
      backupDrills: backupDrills,
    );
  }

  LifecycleModule._({
    required this.clock,
    required this.quota,
    required this.cleanup,
    required this.exportService,
    required this.exportPackageService,
    required this.importService,
    required this.departure,
    required this.importSink,
    required this.importPackageService,
    required this.backupSnapshots,
    required this.backupRotations,
    required this.backupDrills,
  });

  final Clock clock;
  final QuotaService quota;
  final CleanupService cleanup;
  final ExportService exportService;
  final ExportPackageService exportPackageService;
  final ImportService importService;
  final DepartureService departure;
  final ImportSink importSink;

  /// R3/E1 PR2：v2 导入包服务（默认装配注入；内存默认装配为 null，路由返回不可用）。
  final ImportPackageService? importPackageService;

  /// R3/E2：备份/轮转/演练服务（默认装配按环境配置注入；未启用为 null）。
  final BackupSnapshotService? backupSnapshots;
  final BackupRotationService? backupRotations;
  final BackupDrillService? backupDrills;

  final Map<String, _PendingUpload> _pendingUploads =
      <String, _PendingUpload>{};
  var _uploadSeq = 0;

  Timer? _cleanupTimer;
  Future<void>? _cleanupInFlight;
  Timer? _backupTimer;
  Future<void>? _backupInFlight;
  bool _running = false;

  @override
  String get name => 'lifecycle';

  @override
  List<String> get dependsOn => const <String>['storage', 'messages'];

  @override
  Future<void> configure(HostServices services) async {
    services
      ..provide<QuotaService>(quota, owner: name)
      ..provide<CleanupService>(cleanup, owner: name)
      ..provide<ExportService>(exportService, owner: name)
      ..provide<ExportPackageService>(exportPackageService, owner: name)
      ..provide<ImportService>(importService, owner: name)
      ..provide<DepartureService>(departure, owner: name);
    if (importPackageService != null) {
      services.provide<ImportPackageService>(
        importPackageService!,
        owner: name,
      );
    }
  }

  @override
  void mount(Router router) {
    router.get(Routes.lifecycleQuota, _quotaState);
    router.get(Routes.lifecycleCleanupPreview, _cleanupPreview);
    router.post(Routes.lifecycleUploadPreview, _previewUpload);
    router.post(Routes.lifecycleUploadCommit, _commitUpload);
    router.post(Routes.lifecycleExport, _exportData);
    router.post(Routes.lifecycleExportPreflight, _exportPreflight);
    router.post(Routes.lifecycleExportPackages, _createExportPackage);
    router.get(Routes.lifecycleExportPackage, _exportPackageStatus);
    router.get(Routes.lifecycleExportPackageFile, _exportPackageFileChunk);
    router.post(Routes.lifecycleImport, _importData);
    router.post(Routes.lifecycleImportPreflight, _importPreflight);
    // R3/E1 PR2：v2 导入包闭环（只追加路由）。
    router.post(Routes.lifecycleImportPackages, _importPackageRegister);
    router.get(Routes.lifecycleImportPackage, _importPackageStatus);
    router.post(Routes.lifecycleImportPackageChunks, _importPackageChunk);
    router.post(
      Routes.lifecycleImportPackagePreflight,
      _importPackagePreflight,
    );
    router.post(Routes.lifecycleImportPackageMapping, _importPackageMapping);
    router.post(Routes.lifecycleImportPackageCommit, _importPackageCommit);
    router.get(Routes.lifecycleDepartureSurvey, _departureSurvey);
    router.post(Routes.lifecycleDepartureReceipt, _departureReceipt);
    // R3/E2：离开作业状态/幂等续跑（owner-only，当前账号）。
    router.get(Routes.lifecycleDepartureJob, _departureJob);
    router.post(Routes.lifecycleDepartureJob, _departureResume);
    router.get(
      Routes.lifecycleAdminDepartureJob,
      _adminDepartureJob,
      access: Access.admin,
    );
    router.post(
      Routes.lifecycleAdminDepartureJob,
      _adminDepartureResume,
      access: Access.admin,
    );
    // R3/E2：备份快照/轮转/演练（admin-only）与只读状态（已登录）。
    router.post(
      Routes.lifecycleBackupSnapshots,
      _backupSnapshotRun,
      access: Access.admin,
    );
    router.post(
      Routes.lifecycleBackupRotate,
      _backupRotate,
      access: Access.admin,
    );
    router.post(
      Routes.lifecycleBackupDrill,
      _backupDrillRun,
      access: Access.admin,
    );
    router.get(Routes.lifecycleBackupStatus, _backupStatus);
  }

  @override
  Future<void> start() async {
    _running = true;
    // R3/E1 PR2：崩溃遗留的 publishing 批次回退为可重试（published 批次不受影响）。
    try {
      await importPackageService?.recover();
    } catch (_) {}
    // R3/A4: release stale upload reservations and recompute cached usage /
    // alert state before serving uploads. Failures must not block boot; the
    // next upload reservation or daily run reconciles again.
    try {
      await quota.reconcile();
    } catch (_) {}
    // R3/E2：每日一致性快照调度（默认 03:30；同 UTC 日幂等）。
    _startBackupSchedule();
    // R3/A4-2 启动漏跑检查：今天的 03:30 已过且今天尚未运行时立即补跑一次。
    try {
      final now = clock.now();
      final todayRun = now.isUtc
          ? DateTime.utc(now.year, now.month, now.day, 3, 30)
          : DateTime(now.year, now.month, now.day, 3, 30);
      if (now.isAfter(todayRun) && !await cleanup.ranOn(dayKey(now.toUtc()))) {
        _cleanupInFlight = _runScheduledCleanup();
        return;
      }
    } catch (_) {}
    _scheduleNextCleanup();
  }

  @override
  Future<void> stop() async {
    _running = false;
    _cleanupTimer?.cancel();
    _cleanupTimer = null;
    _backupTimer?.cancel();
    _backupTimer = null;
    // 存储依赖在本模块停止后才关闭。
    await _cleanupInFlight;
    await _backupInFlight;
    // R3/E1：导出任务是临时凭据，停止时清理任务与包私有字节。
    try {
      await exportPackageService.clear();
    } catch (_) {}
  }

  void _scheduleNextCleanup() {
    if (!_running) return;
    final now = clock.now();
    final delay = CleanupService.nextScheduledRun(now).difference(now);
    _cleanupTimer = Timer(delay, () {
      _cleanupTimer = null;
      _cleanupInFlight = _runScheduledCleanup();
    });
  }

  Future<void> _runScheduledCleanup() async {
    try {
      await cleanup.run();
    } catch (_) {
      // 单次清理失败不终止调度；次日继续。
    } finally {
      _cleanupInFlight = null;
      _scheduleNextCleanup();
    }
  }

  /// 启动备份调度：今天已过配置时刻则立即补跑一次（`runDaily` 同 UTC 日幂等），
  /// 否则安排到下一个每日时刻；备份未配置时为空操作。
  void _startBackupSchedule() {
    final service = backupSnapshots;
    if (!_running || service == null) return;
    final now = clock.now();
    final parts = service.config.scheduleTime.split(':');
    final hour = int.parse(parts[0]);
    final minute = int.parse(parts[1]);
    final today = now.isUtc
        ? DateTime.utc(now.year, now.month, now.day, hour, minute)
        : DateTime(now.year, now.month, now.day, hour, minute);
    if (now.isAfter(today)) {
      _backupInFlight = _runScheduledBackup();
      return;
    }
    _scheduleNextBackup();
  }

  void _scheduleNextBackup() {
    final service = backupSnapshots;
    if (!_running || service == null) return;
    final now = clock.now();
    final delay = service.config.nextScheduledRun(now).difference(now);
    _backupTimer = Timer(delay, () {
      _backupTimer = null;
      _backupInFlight = _runScheduledBackup();
    });
  }

  Future<void> _runScheduledBackup() async {
    try {
      await backupSnapshots?.runDaily();
    } catch (_) {
      // 单次备份失败不终止调度；真实失败原因已写台账/报告。
    } finally {
      _backupInFlight = null;
      _scheduleNextBackup();
    }
  }

  UploadKind? _uploadKind(String raw) {
    for (final kind in UploadKind.values) {
      if (kind.name == raw) return kind;
    }
    return null;
  }

  // --- HTTP 处理函数 ---------------------------------------------------------

  Future<HostResponse> _quotaState(HostRequest request) async {
    final accountId = request.principal!.accountId;
    final usage = await quota.usage(accountId);
    final disk = await quota.diskSpace();
    return HostResponse.ok({
      'usedBytes': usage.usedBytes,
      'quotaBytes': usage.quotaBytes,
      'reservedBytes': usage.reservedBytes,
      'quotaWarning': usage.quotaWarning,
      'diskWarning': QuotaPolicy.isDiskBelowTenPercent(
        disk.freeBytes,
        disk.totalBytes,
      ),
      'diskFreeBytes': disk.freeBytes,
      'diskTotalBytes': disk.totalBytes,
      'alerts': [for (final alert in usage.alerts) alert.toJson()],
    });
  }

  Future<HostResponse> _cleanupPreview(HostRequest request) async {
    if (request.query.isNotEmpty || request.body != null) {
      return HostResponse.failure(
        const Failure(FailureCode.invalidArgument, 'Invalid cleanup preview'),
      );
    }
    try {
      final preview = await cleanup.retentionPreview(
        ownerAccountId: request.principal!.accountId,
      );
      return HostResponse.ok(preview.toJson());
    } catch (_) {
      // Never surface store/transport details; preview is read-only.
      return HostResponse.failure(
        const Failure(FailureCode.internal, 'Cleanup preview unavailable'),
      );
    }
  }

  Future<HostResponse> _previewUpload(HostRequest request) async {
    final accountId = request.principal!.accountId;
    final body = request.jsonObject();
    if (body is Err<Map<String, Object?>>) {
      return HostResponse.failure(body.failure);
    }
    final json = body.value;
    final kindRaw = json['kind'];
    final bytesRaw = json['uploadBytes'];
    final kind = kindRaw is String ? _uploadKind(kindRaw) : null;
    if (kind == null || bytesRaw is! int || bytesRaw < 0) {
      return HostResponse.failure(
        const Failure(FailureCode.invalidArgument, 'bad upload preview'),
      );
    }

    final slot = quota.acquireUploadSlot(accountId);
    if (slot.isErr) return HostResponse.failure(slot.failureOrNull!);
    final permit = slot.value;

    final permitId = 'up-${++_uploadSeq}';
    // R3/A4: the legacy preview/commit route shares the same quota service as
    // real attachment uploads; in ledger mode this creates a real reservation
    // (short TTL) so it cannot bypass effectiveUsed or double count.
    final decision = await quota.reserveCompat(
      accountId: accountId,
      permitId: permitId,
      kind: kind,
      uploadBytes: bytesRaw,
    );
    if (decision.isErr) {
      quota.releaseUploadSlot(permit);
      return HostResponse.failure(decision.failureOrNull!);
    }

    _pendingUploads[permitId] = _PendingUpload(
      accountId: accountId,
      permit: permit,
      decision: decision.value,
      kind: kind,
      uploadBytes: bytesRaw,
    );
    return HostResponse.ok({
      'permitId': permitId,
      'chunkSizeBytes': decision.value.chunkSizeBytes,
      'countedBytes': decision.value.countedBytes,
      'quotaWarning': decision.value.quotaWarning,
      'diskWarning': decision.value.diskWarning,
    });
  }

  Future<HostResponse> _commitUpload(HostRequest request) async {
    final accountId = request.principal!.accountId;
    final body = request.jsonObject();
    if (body is Err<Map<String, Object?>>) {
      return HostResponse.failure(body.failure);
    }
    final permitId = body.value['permitId'];
    if (permitId is! String || permitId.isEmpty) {
      return HostResponse.failure(
        const Failure(FailureCode.invalidArgument, 'bad permitId'),
      );
    }
    final pending = _pendingUploads[permitId];
    if (pending == null || pending.accountId != accountId) {
      // 未知或跨账号的 permit 都按"不存在"回答，避免探测。
      return HostResponse.failure(
        const Failure(FailureCode.notFound, 'permit not found'),
      );
    }
    _pendingUploads.remove(permitId);
    quota.releaseUploadSlot(pending.permit);
    final committed = await quota.settleCompat(
      accountId: accountId,
      permitId: permitId,
      kind: pending.kind,
      countedBytes: pending.decision.countedBytes,
      decision: pending.decision,
    );
    if (committed.isErr) {
      await quota.releaseCompat(accountId: accountId, permitId: permitId);
      return HostResponse.failure(committed.failureOrNull!);
    }
    return HostResponse.ok({
      'countedBytes': pending.decision.countedBytes,
      'usedBytes': await quota.usedBytes(accountId),
      'reservedBytes': await quota.reservedBytes(accountId),
    });
  }

  Future<HostResponse> _exportData(HostRequest request) async {
    final accountId = request.principal!.accountId;
    final result = await exportService.export(accountId);
    return HostResponse.fromResult(
      result,
      (bundle) => {
        'ownerAccountId': bundle.ownerAccountId,
        'files': bundle.files,
        'manifest': bundle.manifest(),
        'sha256sums': bundle.sha256Sums(),
      },
    );
  }

  Future<HostResponse> _exportPreflight(HostRequest request) async {
    final accountId = request.principal!.accountId;
    // R3/E1：`{"packageFormat":2}` 走 v2 二进制包预检；无该字段时保持 v1 行为。
    final body = request.body;
    if (body is Map && body['packageFormat'] == 2) {
      final result = await exportPackageService.preflight(accountId);
      return HostResponse.fromResult(result);
    }
    final result = await exportService.preflightExport(accountId);
    return HostResponse.fromResult(result);
  }

  Future<HostResponse> _createExportPackage(HostRequest request) async {
    final accountId = request.principal!.accountId;
    final result = await exportPackageService.create(accountId);
    return HostResponse.fromResult(result, (job) => job.toJson());
  }

  Future<HostResponse> _exportPackageStatus(HostRequest request) async {
    final accountId = request.principal!.accountId;
    final packageId = request.pathParams['packageId'] ?? '';
    final result = await exportPackageService.status(accountId, packageId);
    return HostResponse.fromResult(result, (job) => job.toJson());
  }

  Future<HostResponse> _exportPackageFileChunk(HostRequest request) async {
    final accountId = request.principal!.accountId;
    final packageId = request.pathParams['packageId'] ?? '';
    final path = request.query['path'] ?? '';
    final index = int.tryParse(request.query['chunk'] ?? '') ?? -1;
    final result = await exportPackageService.readChunk(
      accountId,
      packageId,
      path,
      index,
    );
    if (result.isErr) return HostResponse.failure(result.failureOrNull!);
    final chunk = result.value;
    return HostResponse(
      200,
      bytes: chunk.bytes,
      headers: {
        'content-type': chunk.contentType,
        'cache-control': 'no-store',
        'x-content-type-options': 'nosniff',
        'x-export-package-id': packageId,
        'x-export-path': chunk.path,
        'x-export-chunk-index': '${chunk.index}',
        'x-export-chunk-count': '${chunk.chunkCount}',
        'x-export-offset': '${chunk.offset}',
        'x-export-chunk-size': '${chunk.bytes.length}',
        'x-export-file-size': '${chunk.fileSize}',
        'x-export-file-sha256': chunk.fileSha256,
        'x-export-chunk-sha256': chunk.chunkSha256,
      },
    );
  }

  Future<HostResponse> _importData(HostRequest request) async {
    final accountId = request.principal!.accountId;
    final parsed = _parseImportBody(request, modeRequired: true);
    if (parsed.failure != null) return HostResponse.failure(parsed.failure!);
    final result = await importService.import(
      bundle: ExportBundle(ownerAccountId: accountId, files: parsed.files!),
      mode: parsed.mode!,
      ownerAccountId: accountId,
      sink: importSink,
    );
    return HostResponse.fromResult(result, (report) => report.toJson());
  }

  Future<HostResponse> _importPreflight(HostRequest request) async {
    final accountId = request.principal!.accountId;
    final parsed = _parseImportBody(request, modeRequired: false);
    if (parsed.failure != null) return HostResponse.failure(parsed.failure!);
    final result = await importService.preflight(
      bundle: ExportBundle(ownerAccountId: accountId, files: parsed.files!),
      ownerAccountId: accountId,
      sink: importSink,
      mode: parsed.mode!,
    );
    return HostResponse.fromResult(result);
  }

  ({ImportMode? mode, Map<String, String>? files, Failure? failure})
  _parseImportBody(HostRequest request, {required bool modeRequired}) {
    final body = request.jsonObject();
    if (body is Err<Map<String, Object?>>) {
      return (mode: null, files: null, failure: body.failure);
    }
    final json = body.value;
    final modeRaw = json['mode'];
    final ImportMode? mode;
    if (modeRaw == null && !modeRequired) {
      mode = ImportMode.personaAndConversations;
    } else {
      mode = switch (modeRaw) {
        'personaOnly' => ImportMode.personaOnly,
        'personaAndConversations' => ImportMode.personaAndConversations,
        _ => null,
      };
    }
    final filesRaw = json['files'];
    if (mode == null || filesRaw is! Map) {
      return (
        mode: null,
        files: null,
        failure: const Failure(
          FailureCode.invalidArgument,
          'bad import request',
        ),
      );
    }
    final files = <String, String>{};
    for (final entry in filesRaw.entries) {
      final key = entry.key;
      final value = entry.value;
      if (key is! String || value is! String) {
        return (
          mode: null,
          files: null,
          failure: const Failure(FailureCode.invalidArgument, 'bad files map'),
        );
      }
      files[key] = value;
    }
    return (mode: mode, files: files, failure: null);
  }

  // --- R3/E1 PR2：v2 导入包闭环 ------------------------------------------------

  HostResponse _importPackageUnavailable() => HostResponse.failure(
    const Failure(FailureCode.unavailable, 'import packages unavailable'),
  );

  ImportPackageService? get _importPackages => importPackageService;

  Future<HostResponse> _importPackageRegister(HostRequest request) async {
    final service = _importPackages;
    if (service == null) return _importPackageUnavailable();
    final accountId = request.principal!.accountId;
    final body = request.jsonObject();
    if (body is Err<Map<String, Object?>>) {
      return HostResponse.failure(body.failure);
    }
    final result = await service.register(accountId, body.value);
    if (result.isErr) {
      final failure = result.failureOrNull!;
      if (failure.code == FailureCode.conflict &&
          failure.message == 'confirmCreateCopyRequired') {
        // 新映射版本会再创建一份数据副本（不是替换旧批次）：明确告知，需客户端显式确认。
        return HostResponse(
          409,
          json: <String, Object?>{
            'error': ErrorCode.fromFailure(FailureCode.conflict).wire,
            'reason': 'confirmCreateCopyRequired',
            'willCreateCopy': true,
            'mappingVersion': body.value['mappingVersion'],
          },
        );
      }
      return HostResponse.failure(failure);
    }
    return HostResponse.fromResult(result);
  }

  Future<HostResponse> _importPackageChunk(HostRequest request) async {
    final service = _importPackages;
    if (service == null) return _importPackageUnavailable();
    final accountId = request.principal!.accountId;
    final batchId = request.pathParams['batchId'] ?? '';
    final body = request.jsonObject();
    if (body is Err<Map<String, Object?>>) {
      return HostResponse.failure(body.failure);
    }
    final result = await service.uploadChunk(accountId, batchId, body.value);
    return HostResponse.fromResult(result);
  }

  Future<HostResponse> _importPackagePreflight(HostRequest request) async {
    final service = _importPackages;
    if (service == null) return _importPackageUnavailable();
    final accountId = request.principal!.accountId;
    final result = await service.preflight(
      accountId,
      request.pathParams['batchId'] ?? '',
    );
    return HostResponse.fromResult(result);
  }

  Future<HostResponse> _importPackageMapping(HostRequest request) async {
    final service = _importPackages;
    if (service == null) return _importPackageUnavailable();
    final accountId = request.principal!.accountId;
    final body = request.jsonObject();
    if (body is Err<Map<String, Object?>>) {
      return HostResponse.failure(body.failure);
    }
    final result = await service.freezeMapping(
      accountId,
      request.pathParams['batchId'] ?? '',
      body.value,
    );
    return HostResponse.fromResult(result);
  }

  Future<HostResponse> _importPackageCommit(HostRequest request) async {
    final service = _importPackages;
    if (service == null) return _importPackageUnavailable();
    final accountId = request.principal!.accountId;
    final result = await service.commit(
      accountId,
      request.pathParams['batchId'] ?? '',
    );
    return HostResponse.fromResult(result);
  }

  Future<HostResponse> _importPackageStatus(HostRequest request) async {
    final service = _importPackages;
    if (service == null) return _importPackageUnavailable();
    final accountId = request.principal!.accountId;
    final result = await service.status(
      accountId,
      request.pathParams['batchId'] ?? '',
    );
    return HostResponse.fromResult(result);
  }

  Future<HostResponse> _departureSurvey(HostRequest request) async {
    final accountId = request.principal!.accountId;
    final result = await departure.survey(accountId);
    return HostResponse.fromResult(
      result,
      (survey) => {
        'objectCounts': survey.objectCounts,
        'momentsToAnonymize': survey.momentsToAnonymize,
        'totalObjects': survey.objectCounts.values.fold<int>(
          0,
          (sum, count) => sum + count,
        ),
      },
    );
  }

  Future<HostResponse> _departureReceipt(HostRequest request) async {
    final accountId = request.principal!.accountId;
    final body = request.jsonObject();
    if (body is Err<Map<String, Object?>>) {
      return HostResponse.failure(body.failure);
    }
    final disposition = switch (body.value['aiDisposition']) {
      'transfer' => AiDisposition.transfer,
      'retain' => AiDisposition.retain,
      'delete' => AiDisposition.delete,
      _ => null,
    };
    if (disposition == null) {
      return HostResponse.failure(
        const Failure(FailureCode.invalidArgument, 'bad aiDisposition'),
      );
    }
    final result = await departure.depart(
      accountId: accountId,
      aiDisposition: disposition,
    );
    if (result.isOk) {
      // R3/A4-2: departure deletes attachments directly; recompute cached
      // usage and threshold state for the departed account.
      try {
        await quota.reconcile(ownerAccountId: accountId);
      } catch (_) {}
    }
    return HostResponse.fromResult(result, (receipt) => receipt.toJson());
  }

  // --- R3/E2：备份/轮转/演练与离开作业 ----------------------------------------

  HostResponse _backupUnavailable(String what) => HostResponse.failure(
    Failure(FailureCode.unavailable, '$what unavailable'),
  );

  Future<HostResponse> _backupSnapshotRun(HostRequest request) async {
    final service = backupSnapshots;
    if (service == null) return _backupUnavailable('backup snapshots');
    if (request.query.isNotEmpty || request.body != null) {
      return HostResponse.failure(
        const Failure(
          FailureCode.invalidArgument,
          'Invalid backup snapshot request',
        ),
      );
    }
    try {
      final report = await service.runDaily();
      return HostResponse.ok(report.toJson());
    } catch (_) {
      return HostResponse.failure(
        const Failure(FailureCode.internal, 'backup snapshot failed'),
      );
    }
  }

  Future<HostResponse> _backupRotate(HostRequest request) async {
    final service = backupRotations;
    if (service == null) return _backupUnavailable('backup rotation');
    if (request.query.isNotEmpty || request.body != null) {
      return HostResponse.failure(
        const Failure(
          FailureCode.invalidArgument,
          'Invalid backup rotation request',
        ),
      );
    }
    try {
      final report = await service.run();
      return HostResponse.ok(report.toJson());
    } catch (_) {
      return HostResponse.failure(
        const Failure(FailureCode.internal, 'backup rotation failed'),
      );
    }
  }

  Future<HostResponse> _backupDrillRun(HostRequest request) async {
    final service = backupDrills;
    if (service == null) return _backupUnavailable('backup drill');
    if (request.query.isNotEmpty || request.body != null) {
      return HostResponse.failure(
        const Failure(
          FailureCode.invalidArgument,
          'Invalid backup drill request',
        ),
      );
    }
    try {
      final report = await service.runLatest();
      if (report == null) {
        return HostResponse.failure(
          const Failure(FailureCode.notFound, 'no verified backup snapshot'),
        );
      }
      return HostResponse.ok(report.toJson());
    } catch (_) {
      return HostResponse.failure(
        const Failure(FailureCode.internal, 'backup drill failed'),
      );
    }
  }

  Future<HostResponse> _backupStatus(HostRequest request) async {
    final service = backupSnapshots;
    if (service == null) {
      return HostResponse.ok(const {'enabled': false});
    }
    try {
      final snapshots = await service.listSnapshots(limit: 100);
      final latestVerified = await service.latestVerified();
      Map<String, Object?>? summary(BackupSnapshot snapshot) => {
        'id': snapshot.id,
        'createdAt': backupIso(snapshot.createdAt),
        'state': snapshot.state.name,
        'failureReason': snapshot.failureReason,
        'evidenceSeq': snapshot.evidenceSeq,
        'remoteVerified': snapshot.remoteVerified,
      };
      return HostResponse.ok({
        'enabled': true,
        'retentionDays': service.config.retentionDays,
        'snapshotCount': snapshots.length,
        'latest': snapshots.isEmpty ? null : summary(snapshots.first),
        'latestVerified': latestVerified == null
            ? null
            : summary(latestVerified),
      });
    } catch (_) {
      return HostResponse.failure(
        const Failure(FailureCode.internal, 'backup status unavailable'),
      );
    }
  }

  Future<HostResponse> _departureJob(HostRequest request) async {
    final accountId = request.principal!.accountId;
    if (request.query.isNotEmpty || request.body != null) {
      return HostResponse.failure(
        const Failure(
          FailureCode.invalidArgument,
          'Invalid departure job request',
        ),
      );
    }
    return _departureJobFor(accountId);
  }

  Future<HostResponse> _adminDepartureJob(HostRequest request) async {
    final accountId = request.pathParams['accountId'] ?? '';
    if (accountId.trim().isEmpty ||
        request.query.isNotEmpty ||
        request.body != null) {
      return HostResponse.failure(
        const Failure(
          FailureCode.invalidArgument,
          'Invalid departure job request',
        ),
      );
    }
    return _departureJobFor(accountId);
  }

  Future<HostResponse> _departureJobFor(String accountId) async {
    try {
      final status = await departure.jobStatus(accountId);
      if (status == null) {
        // 只读状态查询：没有离开作业同样是可核对的结论（运维巡检/回归扫描
        // 需要稳定的 200 语义），不返回任何用户内容。
        return HostResponse.ok({
          'accountId': accountId,
          'state': 'none',
          'receipt': null,
        });
      }
      return HostResponse.ok(status.toJson());
    } catch (_) {
      return HostResponse.failure(
        const Failure(FailureCode.internal, 'departure job unavailable'),
      );
    }
  }

  Future<HostResponse> _departureResume(HostRequest request) async {
    final accountId = request.principal!.accountId;
    if (request.query.isNotEmpty || request.body != null) {
      return HostResponse.failure(
        const Failure(
          FailureCode.invalidArgument,
          'Invalid departure resume request',
        ),
      );
    }
    return _departureResumeFor(accountId);
  }

  Future<HostResponse> _adminDepartureResume(HostRequest request) async {
    final accountId = request.pathParams['accountId'] ?? '';
    if (accountId.trim().isEmpty ||
        request.query.isNotEmpty ||
        request.body != null) {
      return HostResponse.failure(
        const Failure(
          FailureCode.invalidArgument,
          'Invalid departure resume request',
        ),
      );
    }
    return _departureResumeFor(accountId);
  }

  Future<HostResponse> _departureResumeFor(String accountId) async {
    try {
      final result = await departure.resumeDeparture(accountId);
      if (result.isOk) {
        try {
          await quota.reconcile(ownerAccountId: accountId);
        } catch (_) {}
      }
      return HostResponse.fromResult(result, (receipt) => receipt.toJson());
    } catch (_) {
      return HostResponse.failure(
        const Failure(FailureCode.internal, 'departure resume failed'),
      );
    }
  }
}
