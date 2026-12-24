/// M12 用户离开与删除回执（口径 C-4 / FR-65 / AC-15 / NFR-11）。
///
/// 离开流程：清点对象 → 冻结新任务认领 → 撤销授权与在途执行资格 → 删除
/// （会话/消息/记忆/附件索引/…）→ 独占附件删除、其动态匿名化 → 备份轮转后
/// 清除 → 生成删除回执。
///
/// R3/E2（FR-64）：离开由持久化作业 [DepartureJob] 驱动，步骤进度写入
/// `departure_jobs`，中断/重试可幂等恢复；回执列出实际处理计数、
/// cleaned / pending / failed 项与原因、以及备份保留状态与轮转到期日。
/// 回执只含对象计数/标识与原因，不含任何正文；措辞沿用诚实口径
/// "轮转后清除"，不宣称"瞬间不可恢复"。
///
/// 审计 A-01：`purge` 必须是真实的逐资源删除/移交，不得用台账行冒充删除。
/// 缺少必要存储或跨模块不可变数据（如 persona 历史触发器）阻塞时，存储实现
/// 必须抛出 [DepartureRefused]，由 [DepartureService] 显式拒绝且**不生成回执**。
library;

import 'package:jingyu_core/jingyu_core.dart';

import '../audit/audit_log.dart';
import 'departure_job.dart';
import 'sqlite_departure_store.dart';

/// 其 AI 的处置方式（由 operator 决定）。
///
/// * [delete]：删除该用户拥有的 AI 账号及其数据。
/// * [transfer]：把 AI 账号转交给唯一管理员继续运营。
/// * [retain]：把 AI 账号转交管理员但停用（保留、不再活跃）。
///
/// 没有其它可接管的运营者（含离开者本人就是管理员）时，离开必须显式拒绝。
enum AiDisposition { transfer, retain, delete }

/// 备份保留状态（FR-64 / AC-15）。
///
/// * [pendingRotation]：离开已完成，离开前的备份仍保留，等待轮转到期后清除。
/// * [rotated]：轮转作业已到期执行，离开前的快照已清除。
/// * [noSnapshot]：离开时没有任何可保留的快照（无快照可轮转）。
enum BackupRetentionState { pendingRotation, rotated, noSnapshot }

/// 离开无法安全完成：缺少必要存储、或仍有其它模块的不可变/受限数据引用该账号。
///
/// 这是 fail-closed 信号：调用方不得生成删除回执，也不得保留部分删除结果。
class DepartureRefused implements Exception {
  const DepartureRefused(this.reason);

  /// 安全、无正文的原因说明（只描述类别，不含用户数据）。
  final String reason;

  @override
  String toString() => 'DepartureRefused($reason)';
}

/// 离开前/后的对象清点。键为对象类别，值为数量。
class DepartureSurvey {
  const DepartureSurvey({
    required this.objectCounts,
    required this.momentsToAnonymize,
  });

  final Map<String, int> objectCounts;

  /// 以删除实现的动态匿名化数量（FR-65：其动态匿名化）。
  final int momentsToAnonymize;
}

/// 离开存储契约：清点、真实删除（幂等）、备份保留天数。
abstract class DepartureStore {
  /// 只清点，不改变数据。存储不完整时抛 [DepartureRefused]。
  Future<DepartureSurvey> survey(String accountId);

  /// 在一个事务内真实删除/移交该账号的逐资源数据并返回实际删除（匿名化）的
  /// 数量；对未知账号返回空计数（幂等）。任何阻塞都会整体回滚并抛
  /// [DepartureRefused]。
  Future<DepartureSurvey> purge(
    String accountId, {
    required AiDisposition aiDisposition,
  });

  /// 备份本地/远端保留天数（FR-64 默认 30 天）。
  Future<int> backupRetentionDays();
}

/// 内存实现：框架与测试使用。
class InMemoryDepartureStore implements DepartureStore {
  InMemoryDepartureStore({this.retentionDays = 30});

  final Map<String, Map<String, int>> _objects = {};
  final Map<String, int> _moments = {};
  int retentionDays;

  /// 测试/示例播种。
  void seed(String accountId, Map<String, int> counts, {int moments = 0}) {
    _objects[accountId] = Map<String, int>.of(counts);
    _moments[accountId] = moments;
  }

  @override
  Future<DepartureSurvey> survey(String accountId) async => DepartureSurvey(
    objectCounts: Map<String, int>.of(_objects[accountId] ?? const {}),
    momentsToAnonymize: _moments[accountId] ?? 0,
  );

  @override
  Future<DepartureSurvey> purge(
    String accountId, {
    required AiDisposition aiDisposition,
  }) async => DepartureSurvey(
    objectCounts: Map<String, int>.of(_objects.remove(accountId) ?? const {}),
    momentsToAnonymize: _moments.remove(accountId) ?? 0,
  );

  @override
  Future<int> backupRetentionDays() async => retentionDays;
}

/// 确定性删除回执 id：同一账号的重复离开返回同一张回执（幂等、不重复审计）。
String departureReceiptId(String accountId) => 'departure-$accountId';

/// 删除回执。
///
/// 除原有字段（对象计数、匿名化数量、AI 处置、轮转到期日、诚实口径说明）外，
/// R3/E2 追加：
/// * [cleaned]：实际处理计数（逐域计数、动态匿名化、冻结/撤销计数、blob 结果）；
/// * [pending]：未决清理项及原因（按有效引用保留的共享附件、待轮转备份、待重试 blob）；
/// * [failed]：失败项及原因（blob 删除失败等），失败项同时保留在 pending 中待重试；
/// * [retentionState] / [retention]：备份保留状态与轮转到期日。
///
/// 所有内容只含标识/计数/原因，不含任何正文、密钥或令牌。
class DepartureReceipt {
  DepartureReceipt({
    required this.accountId,
    required this.generatedAt,
    required this.objectCounts,
    required this.momentsAnonymized,
    required this.aiDisposition,
    required this.backupRotationDueAt,
    required this.notice,
    String? receiptId,
    DateTime? departedAt,
    this.cleaned = const <String, Object?>{},
    this.pending = const <Map<String, Object?>>[],
    this.failed = const <Map<String, Object?>>[],
    this.retentionState = BackupRetentionState.pendingRotation,
    this.retention = const <String, Object?>{},
  }) : receiptId = receiptId ?? departureReceiptId(accountId),
       departedAt = departedAt ?? generatedAt;

  /// 从持久化的 `receipt_json` 还原回执（重复离开/重启后返回同一结果）。
  factory DepartureReceipt.fromJson(Map<String, Object?> json) {
    final accountId = json['accountId']! as String;
    final generatedAt = DateTime.parse(json['generatedAt']! as String).toUtc();
    final departedRaw = json['departedAt'] as String?;
    final countsRaw = (json['objectCounts'] as Map?) ?? const <Object?, Object?>{};
    final pendingRaw = (json['pending'] as List?) ?? const <Object?>[];
    final failedRaw = (json['failed'] as List?) ?? const <Object?>[];
    return DepartureReceipt(
      accountId: accountId,
      receiptId: json['receiptId'] as String?,
      generatedAt: generatedAt,
      departedAt: departedRaw == null
          ? generatedAt
          : DateTime.parse(departedRaw).toUtc(),
      objectCounts: <String, int>{
        for (final entry in countsRaw.entries)
          entry.key! as String: (entry.value! as num).toInt(),
      },
      momentsAnonymized: (json['momentsAnonymized'] as num?)?.toInt() ?? 0,
      aiDisposition: AiDisposition.values.firstWhere(
        (value) => value.name == json['aiDisposition'],
        orElse: () => AiDisposition.delete,
      ),
      backupRotationDueAt: DateTime.parse(
        json['backupRotationDueAt']! as String,
      ).toUtc(),
      notice: json['notice'] as String? ?? DepartureService.honestNotice,
      cleaned: Map<String, Object?>.unmodifiable(
        ((json['cleaned'] as Map?) ?? const <Object?, Object?>{})
            .cast<String, Object?>(),
      ),
      pending: List<Map<String, Object?>>.unmodifiable([
        for (final item in pendingRaw)
          ((item as Map?) ?? const <Object?, Object?>{}).cast<String, Object?>(),
      ]),
      failed: List<Map<String, Object?>>.unmodifiable([
        for (final item in failedRaw)
          ((item as Map?) ?? const <Object?, Object?>{}).cast<String, Object?>(),
      ]),
      retentionState: _parseRetentionState(json['retentionState']),
      retention: Map<String, Object?>.unmodifiable(
        ((json['retention'] as Map?) ?? const <Object?, Object?>{})
            .cast<String, Object?>(),
      ),
    );
  }

  static BackupRetentionState _parseRetentionState(Object? raw) {
    for (final value in BackupRetentionState.values) {
      if (value.name == raw) return value;
    }
    return BackupRetentionState.pendingRotation;
  }

  final String accountId;

  /// 确定性回执 id（`departure-<accountId>`）；重复离开返回同一张回执。
  final String receiptId;
  final DateTime generatedAt;

  /// 离开完成（回执生成）时间；备份轮转到期日以此为准。
  final DateTime departedAt;
  final Map<String, int> objectCounts;

  /// 已匿名化（以删除实现）的动态数量。
  final int momentsAnonymized;
  final AiDisposition aiDisposition;
  final DateTime backupRotationDueAt;

  /// 实际处理计数：`counts`、`momentsAnonymized`、`frozen`、`revoked`、`blobs`。
  final Map<String, Object?> cleaned;

  /// 未决清理项（带原因）：共享附件保留、备份待轮转、blob 待重试。
  final List<Map<String, Object?>> pending;

  /// 失败项（带原因）：blob 删除失败等；失败项同时列入 pending 待重试。
  final List<Map<String, Object?>> failed;

  /// 备份保留状态（离开时默认 `pendingRotation`，由轮转作业推进为 `rotated`）。
  final BackupRetentionState retentionState;

  /// 备份保留摘要：`state`、`rotationDueAt`、`retentionDays`。
  final Map<String, Object?> retention;

  /// 诚实口径说明，不含正文。
  final String notice;

  int get totalObjects =>
      objectCounts.values.fold<int>(0, (sum, count) => sum + count);

  Map<String, Object?> toJson() => {
    'accountId': accountId,
    'receiptId': receiptId,
    'generatedAt': generatedAt.toUtc().toIso8601String(),
    'departedAt': departedAt.toUtc().toIso8601String(),
    'objectCounts': objectCounts,
    'totalObjects': totalObjects,
    'momentsAnonymized': momentsAnonymized,
    'aiDisposition': aiDisposition.name,
    'backupRotationDueAt': backupRotationDueAt.toUtc().toIso8601String(),
    'retentionState': retentionState.name,
    'retention': retention,
    'cleaned': cleaned,
    'pending': pending,
    'failed': failed,
    'notice': notice,
  };
}

/// 离开服务。
///
/// 当存储是 [SqliteDepartureStore] 时，离开委托给持久化作业 [DepartureJob]
/// （冻结认领 → 撤销授权 → 清理 → 回执，可中断恢复、重复离开返回已存回执）；
/// 内存存储保持原有即时语义（测试/框架用）。
class DepartureService {
  DepartureService({
    required DepartureStore store,
    this.clock = const SystemClock(),
    AuditLog? audit,
    DepartureJob? job,
  }) : _store = store,
       _audit = audit,
       _job = job ?? _defaultJob(store, clock, audit);

  static DepartureJob? _defaultJob(
    DepartureStore store,
    Clock clock,
    AuditLog? audit,
  ) => store is SqliteDepartureStore
      ? DepartureJob(store: store, clock: clock, audit: audit)
      : null;

  /// 诚实口径：动态以删除实现匿名化；备份窗口内技术上仍可恢复。
  static const String honestNotice = '其动态已删除（匿名化以删除实现）；备份轮转后清除；备份窗口内技术上仍可恢复';

  final DepartureStore _store;
  final AuditLog? _audit;
  final DepartureJob? _job;
  final Clock clock;

  /// 离开（幂等）：首次执行冻结/撤销/清理/回执；重复调用返回已存回执，
  /// 不重复清理、不重复审计。
  Future<Result<DepartureReceipt>> depart({
    required String accountId,
    required AiDisposition aiDisposition,
  }) async {
    if (accountId.trim().isEmpty) {
      return err(FailureCode.invalidArgument, '账号标识不能为空');
    }
    final job = _job;
    if (job != null) {
      return job.depart(accountId: accountId, aiDisposition: aiDisposition);
    }
    return _departInMemory(accountId: accountId, aiDisposition: aiDisposition);
  }

  /// 恢复中断/失败的离开作业（幂等）；已完成作业仅在存在失败 blob 时重试
  /// blob 删除并刷新回执，不重复清理、不重复审计。
  Future<Result<DepartureReceipt>> resumeDeparture(String accountId) async {
    if (accountId.trim().isEmpty) {
      return err(FailureCode.invalidArgument, '账号标识不能为空');
    }
    final job = _job;
    if (job == null) {
      return err(FailureCode.notFound, '没有可恢复的离开作业');
    }
    return job.resume(accountId);
  }

  /// 离开作业状态（管理端只读查询）；无持久化作业时返回 null。
  Future<DepartureJobStatus?> jobStatus(String accountId) async {
    final job = _job;
    if (job == null || accountId.trim().isEmpty) return null;
    return job.status(accountId);
  }

  /// 内存存储的原有语义（重复离开返回零计数，见 departure_test）。
  Future<Result<DepartureReceipt>> _departInMemory({
    required String accountId,
    required AiDisposition aiDisposition,
  }) async {
    final DepartureSurvey purged;
    try {
      purged = await _store.purge(accountId, aiDisposition: aiDisposition);
    } on DepartureRefused catch (refused) {
      // 显式拒绝：不生成回执、不写审计、不保留部分删除。
      return err(FailureCode.conflict, refused.reason);
    } catch (_) {
      // 存储/事务错误：同样 fail closed，绝不返回"已删除"回执。
      return err(FailureCode.internal, '离开未完成');
    }
    final now = clock.now().toUtc();
    final retentionDays = await _store.backupRetentionDays();
    final rotationDueAt = now.add(Duration(days: retentionDays));
    final counts = Map<String, int>.unmodifiable(purged.objectCounts);

    final receipt = DepartureReceipt(
      accountId: accountId,
      generatedAt: now,
      objectCounts: counts,
      momentsAnonymized: purged.momentsToAnonymize,
      aiDisposition: aiDisposition,
      backupRotationDueAt: rotationDueAt,
      notice: honestNotice,
      cleaned: <String, Object?>{
        'counts': counts,
        'momentsAnonymized': purged.momentsToAnonymize,
      },
      retention: <String, Object?>{
        'state': BackupRetentionState.pendingRotation.name,
        'rotationDueAt': rotationDueAt.toIso8601String(),
        'retentionDays': retentionDays,
      },
    );

    await _audit?.record(
      AuditEntry(
        at: now,
        actorId: accountId,
        action: 'account.departure',
        targetKind: 'account',
        targetId: accountId,
        meta: {
          'totalObjects': receipt.totalObjects,
          'momentsAnonymized': receipt.momentsAnonymized,
          'aiDisposition': aiDisposition.name,
          'backupRotationDueAt': rotationDueAt.toIso8601String(),
          'retentionState': receipt.retentionState.name,
          'pendingCount': receipt.pending.length,
          'failedCount': receipt.failed.length,
        },
      ),
    );
    return Ok(receipt);
  }

  /// 离开前对象清点（不改变数据），供 survey 路由使用。
  Future<Result<DepartureSurvey>> survey(String accountId) async {
    if (accountId.trim().isEmpty) {
      return err(FailureCode.invalidArgument, '账号标识不能为空');
    }
    try {
      return Ok(await _store.survey(accountId));
    } on DepartureRefused catch (refused) {
      return err(FailureCode.conflict, refused.reason);
    } catch (_) {
      return err(FailureCode.internal, '离开清点不可用');
    }
  }
}
