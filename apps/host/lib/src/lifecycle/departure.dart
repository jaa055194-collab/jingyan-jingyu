/// M12 用户离开与删除回执（口径 C-4 / FR-65 / AC-15 / NFR-11）。
///
/// 离开流程：清点对象 → 删除（会话/消息/记忆/附件索引/…）→ 独占附件删除、
/// 其动态匿名化 → 备份轮转后清除 → 生成删除回执。
///
/// 回执只含对象计数与备份轮转到期日，不含任何正文；措辞沿用诚实口径
/// "轮转后清除"，不宣称"瞬间不可恢复"。
///
/// 审计 A-01：`purge` 必须是真实的逐资源删除/移交，不得用台账行冒充删除。
/// 缺少必要存储或跨模块不可变数据（如 persona 历史触发器）阻塞时，存储实现
/// 必须抛出 [DepartureRefused]，由 [DepartureService] 显式拒绝且**不生成回执**。
library;

import 'package:jingyu_core/jingyu_core.dart';

import '../audit/audit_log.dart';

/// 其 AI 的处置方式（由 operator 决定）。
///
/// * [delete]：删除该用户拥有的 AI 账号及其数据。
/// * [transfer]：把 AI 账号转交给唯一管理员继续运营。
/// * [retain]：把 AI 账号转交管理员但停用（保留、不再活跃）。
///
/// 没有其它可接管的运营者（含离开者本人就是管理员）时，离开必须显式拒绝。
enum AiDisposition { transfer, retain, delete }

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

/// 删除回执。
class DepartureReceipt {
  const DepartureReceipt({
    required this.accountId,
    required this.generatedAt,
    required this.objectCounts,
    required this.momentsAnonymized,
    required this.aiDisposition,
    required this.backupRotationDueAt,
    required this.notice,
  });

  final String accountId;
  final DateTime generatedAt;
  final Map<String, int> objectCounts;

  /// 已匿名化（以删除实现）的动态数量。
  final int momentsAnonymized;
  final AiDisposition aiDisposition;
  final DateTime backupRotationDueAt;

  /// 诚实口径说明，不含正文。
  final String notice;

  int get totalObjects =>
      objectCounts.values.fold<int>(0, (sum, count) => sum + count);

  Map<String, Object?> toJson() => {
    'accountId': accountId,
    'generatedAt': generatedAt.toUtc().toIso8601String(),
    'objectCounts': objectCounts,
    'totalObjects': totalObjects,
    'momentsAnonymized': momentsAnonymized,
    'aiDisposition': aiDisposition.name,
    'backupRotationDueAt': backupRotationDueAt.toUtc().toIso8601String(),
    'notice': notice,
  };
}

/// 离开服务。
class DepartureService {
  DepartureService({
    required DepartureStore store,
    this.clock = const SystemClock(),
    AuditLog? audit,
  }) : _store = store,
       _audit = audit;

  /// 诚实口径：动态以删除实现匿名化；备份窗口内技术上仍可恢复。
  static const String honestNotice = '其动态已删除（匿名化以删除实现）；备份轮转后清除；备份窗口内技术上仍可恢复';

  final DepartureStore _store;
  final AuditLog? _audit;
  final Clock clock;

  Future<Result<DepartureReceipt>> depart({
    required String accountId,
    required AiDisposition aiDisposition,
  }) async {
    if (accountId.trim().isEmpty) {
      return err(FailureCode.invalidArgument, '账号标识不能为空');
    }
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

    final receipt = DepartureReceipt(
      accountId: accountId,
      generatedAt: now,
      objectCounts: Map<String, int>.unmodifiable(purged.objectCounts),
      momentsAnonymized: purged.momentsToAnonymize,
      aiDisposition: aiDisposition,
      backupRotationDueAt: rotationDueAt,
      notice: honestNotice,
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
