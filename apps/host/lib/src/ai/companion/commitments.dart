/// FR-53「约定、日程与提醒」。
///
/// 规则（docs/modules/M06-ai-core.md、v4.2 §12、docs/architecture/02-decisions.md）：
/// * 服务端数据库为准；客户端只按宿主回执展示，不自己造日程。
/// * 模型/规则从对话里提取的只能是 `candidate`（pending）且证据等级为
///   `model_claim`/`user_stated`；owner 显式确认后才变 `confirmed`（FR-53、FR-56）。
/// * 提醒默认「当天 09:00 + 提前 3 天」，落在静默窗（23:00–08:00）内顺延到
///   当天 08:00（FR-44/FR-51）。本片只提供宿主侧提醒位点与客户端展示，不做
///   系统级通知（FR-11 仍是缺口，如实说明）。
/// * 未完成约定最多追问一次由 AI 主动消息链路负责，本片不伪造主动发送。
/// * 改期（[CommitmentService.reschedule]）保留稳定的约定根 id，每次改期产生
///   新排期实例与代次（`companion_commitment_schedules`），旧排期标记
///   `superseded`；提醒按代次隔离（`companion_commitment_reminders` 主键含
///   `schedule_generation`），迟到回执不能误确认新代次提醒。改期不改 status，
///   不计作主人取消或失约；CAS 用 `expectedRevision`，幂等用稳定 `commandId`。
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';

import '../../storage/cipher.dart';
import '../../storage/database.dart';
import 'companion_support.dart';

/// 约定在 wire 上的投影（标题/备注/原文引用已解密）。
final class CommitmentView {
  const CommitmentView({
    required this.id,
    required this.status,
    required this.title,
    required this.startsAt,
    required this.utcOffsetMinutes,
    required this.evidenceLevel,
    required this.source,
    required this.confidence,
    required this.createdAt,
    required this.revision,
    required this.scheduleGeneration,
    required this.scheduleId,
    this.detail,
    this.endsAt,
    this.quote,
    this.decidedAt,
    this.completedAt,
    this.candidateExpiresAt,
    this.reminders = const <CommitmentReminderView>[],
  });

  final String id;
  final String status;
  final String title;
  final String? detail;
  final String? quote;
  final String startsAt;
  final String? endsAt;
  final int utcOffsetMinutes;
  final String evidenceLevel;
  final String source;
  final int confidence;
  final String? decidedAt;
  final String? completedAt;
  final String? candidateExpiresAt;
  final String createdAt;

  /// 约定修订号：每次状态或排期变更 +1，供改期/取消做 CAS（`expectedRevision`）。
  final int revision;

  /// 当前有效排期代次：改期 +1；旧代次排期与提醒只作历史保留。
  final int scheduleGeneration;

  /// 当前有效排期实例 id（`<约定根 id>-g<代次>`，确定性派生）。
  final String scheduleId;

  /// 只含当前有效排期的提醒位点；旧代次提醒不再暴露。
  final List<CommitmentReminderView> reminders;

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'status': status,
    'title': title,
    'detail': detail,
    'quote': quote,
    'startsAt': startsAt,
    'endsAt': endsAt,
    'utcOffsetMinutes': utcOffsetMinutes,
    'evidenceLevel': evidenceLevel,
    'source': source,
    'confidence': confidence,
    'decidedAt': decidedAt,
    'completedAt': completedAt,
    'candidateExpiresAt': candidateExpiresAt,
    'createdAt': createdAt,
    'revision': revision,
    'scheduleGeneration': scheduleGeneration,
    'scheduleId': scheduleId,
    'reminders': [for (final reminder in reminders) reminder.toJson()],
  };
}

/// 一条提醒位点。
final class CommitmentReminderView {
  const CommitmentReminderView({
    required this.kind,
    required this.dueAt,
    required this.scheduleGeneration,
    this.deliveredAt,
  });

  final String kind;
  final String dueAt;
  final String? deliveredAt;

  /// 这条提醒所属的排期代次（客户端回执时原样带回，用于拒绝迟到旧回执）。
  final int scheduleGeneration;

  Map<String, Object?> toJson() => <String, Object?>{
    'kind': kind,
    'dueAt': dueAt,
    'deliveredAt': deliveredAt,
    'scheduleGeneration': scheduleGeneration,
  };
}

/// 一条到期待展示的提醒。
final class DueReminderView {
  const DueReminderView({
    required this.commitmentId,
    required this.kind,
    required this.title,
    required this.startsAt,
    required this.dueAt,
    required this.overdueSeconds,
    required this.scheduleGeneration,
  });

  final String commitmentId;
  final String kind;
  final String title;
  final String startsAt;
  final String dueAt;
  final int overdueSeconds;

  /// 当前有效排期代次；客户端回执时带回它，旧代次回执会被视为无效。
  final int scheduleGeneration;

  Map<String, Object?> toJson() => <String, Object?>{
    'commitmentId': commitmentId,
    'kind': kind,
    'title': title,
    'startsAt': startsAt,
    'dueAt': dueAt,
    'overdueSeconds': overdueSeconds,
    'scheduleGeneration': scheduleGeneration,
  };
}

/// 约定状态/排期变更的宿主事件出口（PR-1 organism 事件日志挂点）。
///
/// 由组合根注入（`OrganismCommitmentFollowups.recordCommitmentEventInTx`）；
/// 必须在写入它的业务事务内、只用传入的 [tx] 记录，抛出即回滚整个业务事务。
/// 未注入（多数单测）时只写既有审计。[transition] ∈ candidate / confirmed /
/// rescheduled / cancelled / completed；[revision] 是变更后的修订号。
typedef CommitmentEventSink =
    Future<void> Function(
      Tx tx, {
      required String ownerAccountId,
      required String aiAccountId,
      required String commitmentId,
      required String transition,
      required int revision,
      required String status,
      required int scheduleGeneration,
      required String scheduleId,
      required String startsAt,
      String? endsAt,
      required int utcOffsetMinutes,
      String? causeId,
      DateTime? occurredAt,
    });

/// FR-53 约定服务。
final class CommitmentService {
  CommitmentService({
    required Database database,
    required ColumnCipher cipher,
    this.clock = const SystemClock(),
    CompanionAuditWriter? writeAudit,
    CommitmentEventSink? onCommitmentEvent,
    String Function()? newId,
  }) : _database = database,
       _cipher = cipher,
       _writeAudit = writeAudit,
       _onCommitmentEvent = onCommitmentEvent,
       _newId = newId ?? (() => newCompanionId('commitment'));

  final Database _database;
  final ColumnCipher _cipher;
  final Clock clock;
  final CompanionAuditWriter? _writeAudit;
  final CommitmentEventSink? _onCommitmentEvent;
  final String Function() _newId;

  static const int maxTitleLength = 100;
  static const int maxDetailLength = 500;
  static const int maxQuoteLength = 500;
  static const int maxConfidence = 100;

  /// 候选在收件箱里的有效期；过期自动失效并留审计。
  static const Duration candidateTtl = Duration(days: 7);

  /// 默认提醒：提前 3 天 + 当天 09:00（本地时间）。
  static const List<String> reminderKinds = <String>[
    'three_days_before',
    'same_day',
  ];

  static const int sameDayHour = 9;

  /// owner 手动创建一条已确认约定。
  Future<Result<Map<String, Object?>>> createConfirmed({
    required String ownerAccountId,
    required String aiAccountId,
    required String title,
    required String startsAt,
    required int utcOffsetMinutes,
    String? detail,
    String? endsAt,
  }) async {
    final validated = _validateBasic(
      title: title,
      startsAt: startsAt,
      utcOffsetMinutes: utcOffsetMinutes,
      detail: detail,
      endsAt: endsAt,
    );
    if (validated.isErr) return Err(validated.failureOrNull!);
    final value = validated.value;
    return _insert(
      ownerAccountId: ownerAccountId,
      aiAccountId: aiAccountId,
      title: value.title,
      detail: value.detail,
      startsAt: value.startsAt,
      endsAt: value.endsAt,
      utcOffsetMinutes: utcOffsetMinutes,
      status: 'confirmed',
      evidenceLevel: 'user_stated',
      source: 'owner_manual',
      confidence: 100,
      quote: null,
      sourceMessageIds: const <String>[],
      dedupeKey: 'manual:${_newId()}',
      candidateExpiresAt: null,
    );
  }

  /// 规则/模型从对话提取的候选；owner 在收件箱确认前不生效。
  ///
  /// [dedupeKey] 仅供可信的宿主内部集成（CR-12 便利贴升级）显式指定稳定
  /// 去重键；缺省仍按既有 AI/startsAt/title 哈希，既有行为不变。
  Future<Result<Map<String, Object?>>> createCandidate({
    required String ownerAccountId,
    required String aiAccountId,
    required String title,
    required String startsAt,
    required int utcOffsetMinutes,
    required String evidenceLevel,
    String source = 'chat_rule',
    int confidence = 60,
    String? quote,
    List<String> sourceMessageIds = const <String>[],
    String? detail,
    String? endsAt,
    String? dedupeKey,
  }) async {
    if (!const {'user_stated', 'model_claim'}.contains(evidenceLevel) ||
        !const {'chat_rule', 'model_extract'}.contains(source) ||
        confidence < 0 ||
        confidence > maxConfidence) {
      return err(FailureCode.invalidArgument, 'Invalid candidate metadata');
    }
    if (dedupeKey != null &&
        (dedupeKey.trim().isEmpty || dedupeKey.length > 128)) {
      return err(FailureCode.invalidArgument, 'Invalid candidate dedupe key');
    }
    final validated = _validateBasic(
      title: title,
      startsAt: startsAt,
      utcOffsetMinutes: utcOffsetMinutes,
      detail: detail,
      endsAt: endsAt,
      quote: quote,
      sourceMessageIds: sourceMessageIds,
    );
    if (validated.isErr) return Err(validated.failureOrNull!);
    final value = validated.value;
    final dedupe =
        dedupeKey ??
        sha256
            .convert(
              utf8.encode('$aiAccountId|${value.startsAt}|${value.title}'),
            )
            .toString();
    return _insert(
      ownerAccountId: ownerAccountId,
      aiAccountId: aiAccountId,
      title: value.title,
      detail: value.detail,
      startsAt: value.startsAt,
      endsAt: value.endsAt,
      utcOffsetMinutes: utcOffsetMinutes,
      status: 'candidate',
      evidenceLevel: evidenceLevel,
      source: source,
      confidence: confidence,
      quote: value.quote,
      sourceMessageIds: sourceMessageIds,
      dedupeKey: dedupeKey == null ? 'candidate:$dedupe' : dedupe,
      candidateExpiresAt: clock.now().toUtc().add(candidateTtl),
    );
  }

  /// 列出当前 AI 的约定（候选项 + 近 7 天与未来 30 天）。
  Future<Result<Map<String, Object?>>> list({
    required String ownerAccountId,
    required String aiAccountId,
  }) async {
    if (!isValidId(ownerAccountId) || !isValidId(aiAccountId, kind: 'ai')) {
      return err(FailureCode.invalidArgument, 'Invalid commitment ids');
    }
    return _database.transaction((tx) async {
      if (!await _ensureOwned(tx, ownerAccountId, aiAccountId)) {
        return err(FailureCode.notFound, 'AI not found');
      }
      final now = clock.now().toUtc();
      await _expireCandidatesInTx(
        tx,
        ownerAccountId: ownerAccountId,
        aiAccountId: aiAccountId,
        now: now,
      );
      final windowStart = now.subtract(const Duration(days: 7));
      final windowEnd = now.add(const Duration(days: 30));
      final rows = await tx.query(
        'SELECT * FROM companion_commitments '
        'WHERE ai_account_id = ? AND owner_account_id = ? '
        'AND starts_at >= ? AND starts_at <= ? '
        'ORDER BY starts_at, rowid LIMIT 200',
        [
          aiAccountId,
          ownerAccountId,
          windowStart.toIso8601String(),
          windowEnd.toIso8601String(),
        ],
      );
      final items = <Map<String, Object?>>[];
      for (final row in rows) {
        final view = await _renderInTx(tx, row);
        if (view.isErr) return Err(view.failureOrNull!);
        items.add(view.value.toJson());
      }
      return Ok(<String, Object?>{'items': items});
    });
  }

  /// 状态机迁移：candidate/confirmed → confirm/cancel/complete。
  ///
  /// [expectedRevision] 可选（旧客户端不传、行为不变）：传入时做 CAS，与当前
  /// 修订号不一致返回 conflict，避免"改期已提交后旧取消/旧完成覆盖新状态"。
  /// 每次成功迁移都会把 `revision` +1；改期与取消因此互斥：先提交者生效，
  /// 后到者要么 CAS 冲突，要么看到已关闭的终态被拒绝。
  Future<Result<Map<String, Object?>>> transition({
    required String ownerAccountId,
    required String aiAccountId,
    required String commitmentId,
    required String status,
    int? expectedRevision,
  }) async {
    if (!isValidId(commitmentId)) {
      return err(FailureCode.invalidArgument, 'Invalid commitment id');
    }
    if (!const {'confirmed', 'cancelled', 'completed'}.contains(status)) {
      return err(FailureCode.invalidArgument, 'Invalid commitment status');
    }
    if (expectedRevision != null && expectedRevision < 1) {
      return err(FailureCode.invalidArgument, 'Invalid expected revision');
    }
    return _database.transaction((tx) async {
      if (!await _ensureOwned(tx, ownerAccountId, aiAccountId)) {
        return err(FailureCode.notFound, 'AI not found');
      }
      final row = (await tx.query(
        'SELECT * FROM companion_commitments '
        'WHERE id = ? AND ai_account_id = ? AND owner_account_id = ?',
        [commitmentId, aiAccountId, ownerAccountId],
      )).firstOrNull;
      if (row == null) return err(FailureCode.notFound, 'Commitment not found');
      final current = row['status'] as String;
      final now = clock.now().toUtc();
      if (current == 'cancelled' || current == 'completed') {
        return err(FailureCode.conflict, 'Commitment already closed');
      }
      if (current == 'candidate' && status == 'completed') {
        return err(FailureCode.conflict, 'Candidate cannot complete');
      }
      if (current == 'confirmed' && status == 'confirmed') {
        return err(FailureCode.conflict, 'Commitment already confirmed');
      }
      final currentRevision = row['revision'] as int;
      if (expectedRevision != null && expectedRevision != currentRevision) {
        return err(FailureCode.conflict, 'Commitment revision conflict');
      }
      final sets = <String>['status = ?', 'revision = ?', 'updated_at = ?'];
      final args = <Object?>[
        status,
        currentRevision + 1,
        now.toIso8601String(),
      ];
      if (status != 'confirmed') {
        sets.add('decided_at = ?');
        args.add(now.toIso8601String());
      }
      if (status == 'completed') {
        sets.add('completed_at = ?');
        args.add(now.toIso8601String());
      }
      args.addAll([commitmentId, aiAccountId, ownerAccountId]);
      await tx.execute(
        'UPDATE companion_commitments SET ${sets.join(', ')} '
        'WHERE id = ? AND ai_account_id = ? AND owner_account_id = ?',
        args,
      );
      if (status == 'confirmed') {
        await _createRemindersInTx(
          tx,
          commitmentId: commitmentId,
          generation: row['schedule_generation'] as int,
          startsAt: DateTime.parse(row['starts_at'] as String),
          utcOffsetMinutes: row['utc_offset_minutes'] as int,
        );
      }
      await writeCompanionAudit(
        _writeAudit,
        tx,
        at: now,
        actorId: ownerAccountId,
        action: 'commitment.$status',
        targetKind: 'commitment',
        targetId: commitmentId,
        meta: {'owner': ownerAccountId, 'ai': aiAccountId},
      );
      final updated = (await tx.query(
        'SELECT * FROM companion_commitments WHERE id = ?',
        [commitmentId],
      )).single;
      await _emitCommitmentEvent(
        tx,
        ownerAccountId: ownerAccountId,
        aiAccountId: aiAccountId,
        row: updated,
        transition: status,
        occurredAt: now,
      );
      final view = await _renderInTx(tx, updated);
      if (view.isErr) return Err(view.failureOrNull!);
      return Ok(<String, Object?>{'commitment': view.value.toJson()});
    });
  }

  /// 改期：保留稳定的约定根 id（`rootCommitmentId` == 约定 `id`），每次改期
  /// 产生一条新排期实例（新 `scheduleId` + 新 `scheduleGeneration`），旧排期
  /// 标记 `superseded`，并按新代次重建提醒。
  ///
  /// 单事务内完成：幂等账本查重 → 归属/状态/CAS 校验 → CAS 同步
  /// `starts_at`/`ends_at`/`utc_offset_minutes` 与代次/修订号（本事务第一处
  /// 写入，失败时不会留下半截改期）→ 旧排期 superseded → 新排期实例 →
  /// 新代次提醒 → 命令账本 → 审计。改期**不改** `status`（仍为 `confirmed`），
  /// 不写取消/失约，不计作主人取消。
  ///
  /// 幂等与并发：
  /// * [commandId] 是稳定命令 ID：同一命令重放返回首次结果（`applied=false`），
  ///   不产生第二条排期；同一命令 ID 指向别的约定返回 conflict。失败的命令不
  ///   落账本，可用同一 ID 重试。
  /// * [expectedRevision] 是 CAS 前置条件：与当前 `revision` 不一致返回
  ///   conflict；改期与取消/完成并发时，先提交者生效，后到者按 CAS 冲突或
  ///   "已关闭"终态被拒绝，不会出现两个有效排期。
  ///
  /// 旧代次提醒行保留为历史（不再展示、不可确认），旧追问候选/旧正文的失效由
  /// 投影层按 `rootCommitmentId + scheduleGeneration` 判定；本方法只保证状态机
  /// 与提醒代次正确。
  Future<Result<Map<String, Object?>>> reschedule({
    required String ownerAccountId,
    required String aiAccountId,
    required String commitmentId,
    required String startsAt,
    required int utcOffsetMinutes,
    String? endsAt,
    required int expectedRevision,
    required String commandId,
  }) async {
    final normalizedCommandId = commandId.trim();
    if (!isValidId(commitmentId) ||
        normalizedCommandId.isEmpty ||
        normalizedCommandId.length > 128 ||
        hasControlCharacters(normalizedCommandId)) {
      return err(FailureCode.invalidArgument, 'Invalid reschedule ids');
    }
    if (expectedRevision < 1) {
      return err(FailureCode.invalidArgument, 'Invalid expected revision');
    }
    final validated = _validateScheduleWindow(
      startsAt: startsAt,
      endsAt: endsAt,
      utcOffsetMinutes: utcOffsetMinutes,
    );
    if (validated.isErr) return Err(validated.failureOrNull!);
    final window = validated.value;
    return _database.transaction((tx) async {
      if (!await _ensureOwned(tx, ownerAccountId, aiAccountId)) {
        return err(FailureCode.notFound, 'AI not found');
      }
      // 1) 幂等：同一命令重放返回首次结果，不再产生排期/提醒/审计。
      final prior = (await tx.query(
        'SELECT commitment_id, owner_account_id, ai_account_id, result '
        'FROM companion_commitment_commands WHERE command_id = ?',
        [normalizedCommandId],
      )).firstOrNull;
      if (prior != null) {
        if (prior['commitment_id'] != commitmentId ||
            prior['owner_account_id'] != ownerAccountId ||
            prior['ai_account_id'] != aiAccountId) {
          return err(
            FailureCode.conflict,
            'Command id was used for another commitment',
          );
        }
        final stored = decodeJsonObject(prior['result'] as String);
        if (stored == null) {
          return err(FailureCode.internal, 'Stored command result is invalid');
        }
        final current = (await tx.query(
          'SELECT * FROM companion_commitments WHERE id = ?',
          [commitmentId],
        )).single;
        final view = await _renderInTx(tx, current);
        if (view.isErr) return Err(view.failureOrNull!);
        return Ok(<String, Object?>{
          ...stored,
          'applied': false,
          'replayed': true,
          'commitment': view.value.toJson(),
        });
      }
      // 2) 读取约定 + 终态 + CAS 校验。
      final row = (await tx.query(
        'SELECT * FROM companion_commitments '
        'WHERE id = ? AND ai_account_id = ? AND owner_account_id = ?',
        [commitmentId, aiAccountId, ownerAccountId],
      )).firstOrNull;
      if (row == null) return err(FailureCode.notFound, 'Commitment not found');
      final status = row['status'] as String;
      if (status == 'cancelled' || status == 'completed') {
        return err(FailureCode.conflict, 'Commitment already closed');
      }
      if (status != 'confirmed') {
        return err(
          FailureCode.conflict,
          'Only confirmed commitments can be rescheduled',
        );
      }
      final currentRevision = row['revision'] as int;
      if (currentRevision != expectedRevision) {
        return err(FailureCode.conflict, 'Commitment revision conflict');
      }
      final now = clock.now().toUtc();
      final nowIso = now.toIso8601String();
      final previousGeneration = row['schedule_generation'] as int;
      final previousScheduleId = _scheduleId(commitmentId, previousGeneration);
      final generation = previousGeneration + 1;
      final scheduleId = _scheduleId(commitmentId, generation);
      final revision = currentRevision + 1;
      // 3) 约定行同步新排期字段，并带修订号 CAS 更新（防并发覆盖）。
      //    注意：本仓库 `Database.transaction` 在 body 返回 Err 时会 COMMIT，
      //    只有抛异常才回滚。因此 CAS 更新必须放在本事务的第一处写入之前——
      //    CAS 失败时尚未写入任何排期/提醒/账本，不会留下半截改期。
      final changed = await tx.execute(
        'UPDATE companion_commitments SET starts_at = ?, ends_at = ?, '
        'utc_offset_minutes = ?, schedule_generation = ?, revision = ?, '
        'updated_at = ? WHERE id = ? AND revision = ?',
        [
          window.startsAt,
          window.endsAt,
          utcOffsetMinutes,
          generation,
          revision,
          nowIso,
          commitmentId,
          expectedRevision,
        ],
      );
      if (changed != 1) {
        return err(FailureCode.conflict, 'Commitment revision conflict');
      }
      // 4) 旧排期整体标记 superseded（旧 starts_at/ends_at 不再留在有效代次上）。
      await tx.execute(
        "UPDATE companion_commitment_schedules SET status = 'superseded', "
        "superseded_at = ? WHERE commitment_id = ? AND status = 'active'",
        [nowIso, commitmentId],
      );
      // 5) 新排期实例（代次 +1）。
      await tx.execute(
        'INSERT INTO companion_commitment_schedules '
        '(id, commitment_id, generation, starts_at, ends_at, '
        'utc_offset_minutes, status, created_at, superseded_at) '
        "VALUES (?, ?, ?, ?, ?, ?, 'active', ?, NULL)",
        [
          scheduleId,
          commitmentId,
          generation,
          window.startsAt,
          window.endsAt,
          utcOffsetMinutes,
          nowIso,
        ],
      );
      // 6) 提醒按新代次重建；旧代次提醒行原样保留为历史。
      await _insertRemindersForGenerationInTx(
        tx,
        commitmentId: commitmentId,
        generation: generation,
        startsAt: DateTime.parse(window.startsAt),
        utcOffsetMinutes: utcOffsetMinutes,
      );
      // 7) 幂等账本 + 审计：事件关联原确认时间与上一版排期。
      final confirmedAt = row['decided_at'] as String?;
      final result = <String, Object?>{
        'commandId': normalizedCommandId,
        'commandKind': 'reschedule',
        'rootCommitmentId': commitmentId,
        'previousScheduleId': previousScheduleId,
        'previousScheduleGeneration': previousGeneration,
        'scheduleId': scheduleId,
        'scheduleGeneration': generation,
        'revision': revision,
        'confirmedAt': confirmedAt,
        'startsAt': window.startsAt,
        'endsAt': window.endsAt,
        'utcOffsetMinutes': utcOffsetMinutes,
        'appliedAt': nowIso,
      };
      await tx.execute(
        'INSERT INTO companion_commitment_commands '
        '(command_id, commitment_id, owner_account_id, ai_account_id, '
        'command_kind, result, created_at) '
        "VALUES (?, ?, ?, ?, 'reschedule', ?, ?)",
        [
          normalizedCommandId,
          commitmentId,
          ownerAccountId,
          aiAccountId,
          jsonEncode(result),
          nowIso,
        ],
      );
      await writeCompanionAudit(
        _writeAudit,
        tx,
        at: now,
        actorId: ownerAccountId,
        action: 'commitment.reschedule',
        targetKind: 'commitment',
        targetId: commitmentId,
        meta: {
          'owner': ownerAccountId,
          'ai': aiAccountId,
          'rootCommitmentId': commitmentId,
          'commandId': normalizedCommandId,
          'previousScheduleId': previousScheduleId,
          'previousScheduleGeneration': previousGeneration,
          'scheduleId': scheduleId,
          'scheduleGeneration': generation,
          'revision': revision,
          'confirmedAt': confirmedAt,
        },
      );
      final updated = (await tx.query(
        'SELECT * FROM companion_commitments WHERE id = ?',
        [commitmentId],
      )).single;
      await _emitCommitmentEvent(
        tx,
        ownerAccountId: ownerAccountId,
        aiAccountId: aiAccountId,
        row: updated,
        transition: 'rescheduled',
        causeId: normalizedCommandId,
        occurredAt: now,
      );
      final view = await _renderInTx(tx, updated);
      if (view.isErr) return Err(view.failureOrNull!);
      return Ok(<String, Object?>{
        ...result,
        'applied': true,
        'replayed': false,
        'commitment': view.value.toJson(),
      });
    });
  }

  /// 收件箱确认候选时使用的事务内入口。
  Future<Result<Map<String, Object?>>> confirmCandidateInTransaction(
    Tx tx, {
    required String ownerAccountId,
    required String aiAccountId,
    required String commitmentId,
    required DateTime now,
  }) async {
    if (!await _ensureOwned(tx, ownerAccountId, aiAccountId)) {
      return err(FailureCode.notFound, 'AI not found');
    }
    final row = (await tx.query(
      'SELECT * FROM companion_commitments '
      'WHERE id = ? AND ai_account_id = ? AND owner_account_id = ?',
      [commitmentId, aiAccountId, ownerAccountId],
    )).firstOrNull;
    if (row == null) return err(FailureCode.notFound, 'Commitment not found');
    if (row['status'] != 'candidate') {
      return err(FailureCode.conflict, 'Commitment is not a candidate');
    }
    final expiresAt = row['candidate_expires_at'];
    if (expiresAt is String && !now.isBefore(DateTime.parse(expiresAt))) {
      await tx.execute(
        "UPDATE companion_commitments SET status = 'cancelled', decided_at = ?, "
        'revision = revision + 1, updated_at = ? WHERE id = ?',
        [now.toIso8601String(), now.toIso8601String(), commitmentId],
      );
      await writeCompanionAudit(
        _writeAudit,
        tx,
        at: now,
        actorId: ownerAccountId,
        action: 'commitment.candidateExpire',
        targetKind: 'commitment',
        targetId: commitmentId,
      );
      final expired = (await tx.query(
        'SELECT * FROM companion_commitments WHERE id = ?',
        [commitmentId],
      )).single;
      await _emitCommitmentEvent(
        tx,
        ownerAccountId: ownerAccountId,
        aiAccountId: aiAccountId,
        row: expired,
        transition: 'cancelled',
        causeId: 'expired',
        occurredAt: now,
      );
      return err(FailureCode.conflict, 'Candidate expired');
    }
    await tx.execute(
      "UPDATE companion_commitments SET status = 'confirmed', decided_at = ?, "
      'revision = revision + 1, updated_at = ? WHERE id = ?',
      [now.toIso8601String(), now.toIso8601String(), commitmentId],
    );
    await _createRemindersInTx(
      tx,
      commitmentId: commitmentId,
      generation: row['schedule_generation'] as int,
      startsAt: DateTime.parse(row['starts_at'] as String),
      utcOffsetMinutes: row['utc_offset_minutes'] as int,
    );
    await writeCompanionAudit(
      _writeAudit,
      tx,
      at: now,
      actorId: ownerAccountId,
      action: 'commitment.confirm',
      targetKind: 'commitment',
      targetId: commitmentId,
      meta: {'owner': ownerAccountId, 'ai': aiAccountId, 'source': 'inbox'},
    );
    final updated = (await tx.query(
      'SELECT * FROM companion_commitments WHERE id = ?',
      [commitmentId],
    )).single;
    await _emitCommitmentEvent(
      tx,
      ownerAccountId: ownerAccountId,
      aiAccountId: aiAccountId,
      row: updated,
      transition: 'confirmed',
      occurredAt: now,
    );
    final view = await _renderInTx(tx, updated);
    if (view.isErr) return Err(view.failureOrNull!);
    return Ok(<String, Object?>{'commitment': view.value.toJson()});
  }

  /// 收件箱拒绝候选：直接取消，留审计（不物理删除）。
  Future<Result<Map<String, Object?>>> rejectCandidateInTransaction(
    Tx tx, {
    required String ownerAccountId,
    required String aiAccountId,
    required String commitmentId,
    required DateTime now,
  }) async {
    if (!await _ensureOwned(tx, ownerAccountId, aiAccountId)) {
      return err(FailureCode.notFound, 'AI not found');
    }
    final row = (await tx.query(
      'SELECT * FROM companion_commitments '
      'WHERE id = ? AND ai_account_id = ? AND owner_account_id = ?',
      [commitmentId, aiAccountId, ownerAccountId],
    )).firstOrNull;
    if (row == null) return err(FailureCode.notFound, 'Commitment not found');
    if (row['status'] != 'candidate') {
      return err(FailureCode.conflict, 'Commitment is not a candidate');
    }
    await tx.execute(
      "UPDATE companion_commitments SET status = 'cancelled', decided_at = ?, "
      'revision = revision + 1, updated_at = ? WHERE id = ?',
      [now.toIso8601String(), now.toIso8601String(), commitmentId],
    );
    await writeCompanionAudit(
      _writeAudit,
      tx,
      at: now,
      actorId: ownerAccountId,
      action: 'commitment.reject',
      targetKind: 'commitment',
      targetId: commitmentId,
      meta: {'owner': ownerAccountId, 'ai': aiAccountId},
    );
    final rejected = (await tx.query(
      'SELECT * FROM companion_commitments WHERE id = ?',
      [commitmentId],
    )).single;
    await _emitCommitmentEvent(
      tx,
      ownerAccountId: ownerAccountId,
      aiAccountId: aiAccountId,
      row: rejected,
      transition: 'cancelled',
      causeId: 'rejected',
      occurredAt: now,
    );
    return Ok(<String, Object?>{
      'id': commitmentId,
      'status': 'cancelled',
      'applied': true,
    });
  }

  /// 当前到期的提醒（服务端时钟判定；不自动推送，只给客户端展示位点）。
  ///
  /// 只返回**当前有效排期代次**的未回执提醒：改期后旧代次提醒即使到期也不再
  /// 展示（旧到期失效），旧代次回执由 [acknowledgeReminder] 按代次拒绝。
  Future<Result<Map<String, Object?>>> dueReminders({
    required String ownerAccountId,
    required String aiAccountId,
  }) async {
    if (!isValidId(ownerAccountId) || !isValidId(aiAccountId, kind: 'ai')) {
      return err(FailureCode.invalidArgument, 'Invalid reminder ids');
    }
    return _database.transaction((tx) async {
      if (!await _ensureOwned(tx, ownerAccountId, aiAccountId)) {
        return err(FailureCode.notFound, 'AI not found');
      }
      final now = clock.now().toUtc();
      final rows = await tx.query(
        '''
SELECT r.commitment_id, r.schedule_generation, r.reminder_kind, r.due_at,
       c.starts_at, c.title
FROM companion_commitment_reminders r
JOIN companion_commitments c ON c.id = r.commitment_id
WHERE c.ai_account_id = ? AND c.owner_account_id = ?
AND c.status = 'confirmed' AND r.delivered_at IS NULL
AND r.schedule_generation = c.schedule_generation
AND r.due_at <= ?
ORDER BY r.due_at LIMIT 50
''',
        [aiAccountId, ownerAccountId, now.toIso8601String()],
      );
      final items = <Map<String, Object?>>[];
      for (final row in rows) {
        final startsAt = DateTime.parse(row['starts_at'] as String);
        if (startsAt.isBefore(now)) continue; // 事件已过，不再提醒
        final title = _decryptText(
          row['title'] as String,
          aad: companionAad('companion_commitments', 'title', [
            ownerAccountId,
            aiAccountId,
            row['commitment_id'] as String,
          ]),
        );
        if (title.isErr) return Err(title.failureOrNull!);
        final dueAt = DateTime.parse(row['due_at'] as String);
        items.add(
          DueReminderView(
            commitmentId: row['commitment_id'] as String,
            kind: row['reminder_kind'] as String,
            title: title.value,
            startsAt: row['starts_at'] as String,
            dueAt: row['due_at'] as String,
            overdueSeconds: now.difference(dueAt).inSeconds,
            scheduleGeneration: row['schedule_generation'] as int,
          ).toJson(),
        );
      }
      return Ok(<String, Object?>{'items': items});
    });
  }

  /// 客户端展示提醒后回执（只标记已展示，不删除提醒记录）。
  ///
  /// 代次规则（GPT 2026-12-24 收口点 2 裁决：宿主侧关闭误确认窗口）：
  /// * 携带**当前有效代次**且提醒已到期 → 正常幂等确认（`delivered_at IS NULL`）。
  /// * 携带**旧代次**（或未知代次）→ `acknowledged=false` + `staleSchedule=true`，
  ///   不确认新提醒、不报错成失约。
  /// * **缺少代次且约定从未改期**（`schedule_generation == 1`）→ 兼容旧客户端，
  ///   按原规则只确认已到期的当前提醒。
  /// * **缺少代次且约定已经改期**（`schedule_generation > 1`）→
  ///   `acknowledged=false` + `scheduleGenerationRequired=true`，零写入：旧客户端
  ///   无法确认改期后的提醒（可能重复展示），但绝不会误确认导致新提醒永久消失。
  /// 代次、有效状态、到期时间与回执写入在同一事务内裁决。
  Future<Result<Map<String, Object?>>> acknowledgeReminder({
    required String ownerAccountId,
    required String aiAccountId,
    required String commitmentId,
    required String kind,
    int? scheduleGeneration,
  }) async {
    if (!isValidId(commitmentId) ||
        !reminderKinds.contains(kind) ||
        (scheduleGeneration != null && scheduleGeneration < 1)) {
      return err(FailureCode.invalidArgument, 'Invalid reminder');
    }
    return _database.transaction((tx) async {
      if (!await _ensureOwned(tx, ownerAccountId, aiAccountId)) {
        return err(FailureCode.notFound, 'AI not found');
      }
      final owned = (await tx.query(
        'SELECT schedule_generation FROM companion_commitments '
        'WHERE id = ? AND ai_account_id = ? AND owner_account_id = ?',
        [commitmentId, aiAccountId, ownerAccountId],
      )).firstOrNull;
      if (owned == null) {
        return err(FailureCode.notFound, 'Commitment not found');
      }
      final currentGeneration = owned['schedule_generation'] as int;
      final nowIso = clock.now().toUtc().toIso8601String();
      if (scheduleGeneration != null &&
          scheduleGeneration != currentGeneration) {
        return Ok(<String, Object?>{
          'acknowledged': false,
          'commitmentId': commitmentId,
          'kind': kind,
          'scheduleGeneration': scheduleGeneration,
          'currentScheduleGeneration': currentGeneration,
          'staleSchedule': true,
        });
      }
      if (scheduleGeneration == null && currentGeneration > 1) {
        // 约定已改期：旧客户端不带代次的回执不再作用于新排期。
        return Ok(<String, Object?>{
          'acknowledged': false,
          'commitmentId': commitmentId,
          'kind': kind,
          'scheduleGeneration': null,
          'currentScheduleGeneration': currentGeneration,
          'staleSchedule': false,
          'scheduleGenerationRequired': true,
        });
      }
      // 携带当前代次，或旧客户端对"从未改期"约定的兼容回执：仅确认已到期提醒。
      final changed = await tx.execute(
        'UPDATE companion_commitment_reminders SET delivered_at = ? '
        'WHERE commitment_id = ? AND reminder_kind = ? '
        'AND schedule_generation = ? AND delivered_at IS NULL '
        'AND due_at <= ?',
        [nowIso, commitmentId, kind, currentGeneration, nowIso],
      );
      return Ok(<String, Object?>{
        'acknowledged': changed > 0,
        'commitmentId': commitmentId,
        'kind': kind,
        'scheduleGeneration': currentGeneration,
        'currentScheduleGeneration': currentGeneration,
        'staleSchedule': false,
      });
    });
  }

  Future<Result<Map<String, Object?>>> _insert({
    required String ownerAccountId,
    required String aiAccountId,
    required String title,
    required String startsAt,
    required int utcOffsetMinutes,
    required String status,
    required String evidenceLevel,
    required String source,
    required int confidence,
    required String dedupeKey,
    String? detail,
    String? endsAt,
    String? quote,
    required List<String> sourceMessageIds,
    required DateTime? candidateExpiresAt,
  }) async {
    return _database.transaction((tx) async {
      if (!await _ensureOwned(tx, ownerAccountId, aiAccountId)) {
        return err(FailureCode.notFound, 'AI not found');
      }
      final existing = await tx.query(
        'SELECT id FROM companion_commitments '
        'WHERE ai_account_id = ? AND owner_account_id = ? AND dedupe_key = ?',
        [aiAccountId, ownerAccountId, dedupeKey],
      );
      if (existing.isNotEmpty) {
        final row = (await tx.query(
          'SELECT * FROM companion_commitments WHERE id = ?',
          [existing.first['id']],
        )).single;
        final view = await _renderInTx(tx, row);
        if (view.isErr) return Err(view.failureOrNull!);
        return Ok(<String, Object?>{
          'commitment': view.value.toJson(),
          'duplicate': true,
        });
      }
      final now = clock.now().toUtc();
      final id = _newId();
      await tx.execute(
        'INSERT INTO companion_commitments '
        '(id, ai_account_id, owner_account_id, title, detail, starts_at, '
        'ends_at, utc_offset_minutes, status, evidence_level, source, '
        'confidence, quote, source_message_ids, dedupe_key, '
        'reminder_offsets_minutes, created_at, updated_at, decided_at, '
        'completed_at, candidate_expires_at, revision, schedule_generation) '
        'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, '
        'NULL, ?, 1, 1)',
        [
          id,
          aiAccountId,
          ownerAccountId,
          _cipher.encrypt(
            title,
            aad: companionAad('companion_commitments', 'title', [
              ownerAccountId,
              aiAccountId,
              id,
            ]),
          ),
          detail == null
              ? null
              : _cipher.encrypt(
                  detail,
                  aad: companionAad('companion_commitments', 'detail', [
                    ownerAccountId,
                    aiAccountId,
                    id,
                  ]),
                ),
          startsAt,
          endsAt,
          utcOffsetMinutes,
          status,
          evidenceLevel,
          source,
          confidence,
          quote == null
              ? null
              : _cipher.encrypt(
                  quote,
                  aad: companionAad('companion_commitments', 'quote', [
                    ownerAccountId,
                    aiAccountId,
                    id,
                  ]),
                ),
          jsonEncode(sourceMessageIds),
          dedupeKey,
          jsonEncode(const <int>[4320, 0]),
          now.toIso8601String(),
          now.toIso8601String(),
          status == 'confirmed' ? now.toIso8601String() : null,
          candidateExpiresAt?.toIso8601String(),
        ],
      );
      // 每条约定（含候选）创建时都有一条代次 1 的排期实例，与 1330 回填口径一致。
      await tx.execute(
        'INSERT INTO companion_commitment_schedules '
        '(id, commitment_id, generation, starts_at, ends_at, '
        'utc_offset_minutes, status, created_at, superseded_at) '
        "VALUES (?, ?, 1, ?, ?, ?, 'active', ?, NULL)",
        [
          _scheduleId(id, 1),
          id,
          startsAt,
          endsAt,
          utcOffsetMinutes,
          now.toIso8601String(),
        ],
      );
      if (status == 'confirmed') {
        await _createRemindersInTx(
          tx,
          commitmentId: id,
          generation: 1,
          startsAt: DateTime.parse(startsAt),
          utcOffsetMinutes: utcOffsetMinutes,
        );
      }
      await writeCompanionAudit(
        _writeAudit,
        tx,
        at: now,
        actorId: ownerAccountId,
        action: status == 'candidate'
            ? 'commitment.candidate'
            : 'commitment.create',
        targetKind: 'commitment',
        targetId: id,
        meta: {'owner': ownerAccountId, 'ai': aiAccountId, 'source': source},
      );
      final row = (await tx.query(
        'SELECT * FROM companion_commitments WHERE id = ?',
        [id],
      )).single;
      await _emitCommitmentEvent(
        tx,
        ownerAccountId: ownerAccountId,
        aiAccountId: aiAccountId,
        row: row,
        transition: status == 'candidate' ? 'candidate' : 'confirmed',
        occurredAt: now,
      );
      final view = await _renderInTx(tx, row);
      if (view.isErr) return Err(view.failureOrNull!);
      return Ok(<String, Object?>{'commitment': view.value.toJson()});
    });
  }

  /// 收件箱读取候选标题时解密（标题只属于该 owner+AI）。
  Result<String> decryptCandidateTitle({
    required String sealed,
    required String ownerAccountId,
    required String aiAccountId,
    required String commitmentId,
  }) => _cipher.decrypt(
    sealed,
    aad: companionAad('companion_commitments', 'title', [
      ownerAccountId,
      aiAccountId,
      commitmentId,
    ]),
  );

  /// CR-12 upgrade 在调用方已开启的事务里重读真实 candidate 状态。
  ///
  /// 不做 lazy-expire：调用方需要看到原始 status/candidateExpiresAt 并自行
  /// 拒绝过期候选，避免两阶段 dedupe 把便利贴链到过期或已被裁决的约定。
  /// 仅返回既有 CommitmentView wire，不暴露额外私有字段。
  Future<Result<Map<String, Object?>>> readForStickyInTransaction(
    Tx tx, {
    required String ownerAccountId,
    required String aiAccountId,
    required String commitmentId,
  }) async {
    if (!isValidId(ownerAccountId) ||
        !isValidId(aiAccountId, kind: 'ai') ||
        !isValidId(commitmentId)) {
      return err(FailureCode.invalidArgument, 'Invalid sticky candidate ids');
    }
    if (!await _ensureOwned(tx, ownerAccountId, aiAccountId)) {
      return err(FailureCode.notFound, 'AI not found');
    }
    final row = (await tx.query(
      'SELECT * FROM companion_commitments WHERE id=? AND owner_account_id=? '
      'AND ai_account_id=?',
      [commitmentId, ownerAccountId, aiAccountId],
    )).firstOrNull;
    if (row == null) {
      return err(FailureCode.notFound, 'Commitment candidate not found');
    }
    final view = await _renderInTx(tx, row);
    if (view.isErr) return Err(view.failureOrNull!);
    return Ok(view.value.toJson());
  }

  /// 收件箱读取时惰性让过期候选失效（与 [list] 内部同一逻辑）。
  Future<void> expireCandidatesInTransaction(
    Tx tx, {
    required String ownerAccountId,
    required String aiAccountId,
    required DateTime now,
  }) => _expireCandidatesInTx(
    tx,
    ownerAccountId: ownerAccountId,
    aiAccountId: aiAccountId,
    now: now,
  );

  /// 默认提醒：当天 09:00 与提前 3 天 09:00（本地时区，静默窗顺延到 08:00）。
  ///
  /// 只给 [generation] 这一代补提醒：该代已有提醒则跳过（确认/创建路径的幂等
  /// 保护）；改期走 [_insertRemindersForGenerationInTx] 直接建新代次。
  Future<void> _createRemindersInTx(
    Tx tx, {
    required String commitmentId,
    required int generation,
    required DateTime startsAt,
    required int utcOffsetMinutes,
  }) async {
    final existing = await tx.query(
      'SELECT reminder_kind FROM companion_commitment_reminders '
      'WHERE commitment_id = ? AND schedule_generation = ?',
      [commitmentId, generation],
    );
    if (existing.isNotEmpty) return;
    await _insertRemindersForGenerationInTx(
      tx,
      commitmentId: commitmentId,
      generation: generation,
      startsAt: startsAt,
      utcOffsetMinutes: utcOffsetMinutes,
    );
  }

  /// 为指定排期代次插入默认提醒（`three_days_before` + `same_day`）。
  Future<void> _insertRemindersForGenerationInTx(
    Tx tx, {
    required String commitmentId,
    required int generation,
    required DateTime startsAt,
    required int utcOffsetMinutes,
  }) async {
    final localStart = localWallOf(startsAt, utcOffsetMinutes);
    final sameDayWall = DateTime.utc(
      localStart.year,
      localStart.month,
      localStart.day,
      sameDayHour,
    );
    final threeDayWall = DateTime.utc(
      localStart.year,
      localStart.month,
      localStart.day - 3,
      sameDayHour,
    );
    final due = <String, DateTime>{
      'three_days_before': shiftOutOfQuietWindow(
        utcFromLocalWall(threeDayWall, offsetMinutes: utcOffsetMinutes),
        utcOffsetMinutes,
      ),
      'same_day': shiftOutOfQuietWindow(
        utcFromLocalWall(sameDayWall, offsetMinutes: utcOffsetMinutes),
        utcOffsetMinutes,
      ),
    };
    for (final kind in reminderKinds) {
      await tx.execute(
        'INSERT INTO companion_commitment_reminders '
        '(commitment_id, schedule_generation, reminder_kind, due_at, '
        'delivered_at) VALUES (?, ?, ?, ?, NULL)',
        [commitmentId, generation, kind, due[kind]!.toIso8601String()],
      );
    }
  }

  /// 排期实例 id：由约定根 id 与代次确定性派生（`<rootCommitmentId>-g<代次>`）。
  ///
  /// 确定性派生让 1330 回填、改期与命令重放都能算出同一个排期 id；约定根 id
  /// 是 32 位 base64url，追加 `-gN` 后不会与任何约定根 id 相撞。
  static String _scheduleId(String commitmentId, int generation) =>
      '$commitmentId-g$generation';

  /// 把一次状态/排期变更交给宿主事件出口（未注入时是 no-op）。
  ///
  /// 必须在写入它的业务事务内、变更行已落库之后调用；[row] 是变更后的完整行。
  Future<void> _emitCommitmentEvent(
    Tx tx, {
    required String ownerAccountId,
    required String aiAccountId,
    required Map<String, Object?> row,
    required String transition,
    String? causeId,
    DateTime? occurredAt,
  }) async {
    final sink = _onCommitmentEvent;
    if (sink == null) return;
    final id = row['id'] as String;
    final generation = row['schedule_generation'] as int;
    await sink(
      tx,
      ownerAccountId: ownerAccountId,
      aiAccountId: aiAccountId,
      commitmentId: id,
      transition: transition,
      revision: row['revision'] as int,
      status: row['status'] as String,
      scheduleGeneration: generation,
      scheduleId: _scheduleId(id, generation),
      startsAt: row['starts_at'] as String,
      endsAt: row['ends_at'] as String?,
      utcOffsetMinutes: row['utc_offset_minutes'] as int,
      causeId: causeId,
      occurredAt: occurredAt,
    );
  }

  Future<void> _expireCandidatesInTx(
    Tx tx, {
    required String ownerAccountId,
    required String aiAccountId,
    required DateTime now,
  }) async {
    final rows = await tx.query(
      "SELECT id FROM companion_commitments "
      "WHERE ai_account_id = ? AND owner_account_id = ? AND status = 'candidate' "
      'AND candidate_expires_at IS NOT NULL AND candidate_expires_at <= ?',
      [aiAccountId, ownerAccountId, now.toIso8601String()],
    );
    for (final row in rows) {
      final id = row['id'] as String;
      await tx.execute(
        "UPDATE companion_commitments SET status = 'cancelled', decided_at = ?, "
        'revision = revision + 1, updated_at = ? WHERE id = ?',
        [now.toIso8601String(), now.toIso8601String(), id],
      );
      await writeCompanionAudit(
        _writeAudit,
        tx,
        at: now,
        actorId: ownerAccountId,
        action: 'commitment.candidateExpire',
        targetKind: 'commitment',
        targetId: id,
      );
      final expired = (await tx.query(
        'SELECT * FROM companion_commitments WHERE id = ?',
        [id],
      )).single;
      await _emitCommitmentEvent(
        tx,
        ownerAccountId: ownerAccountId,
        aiAccountId: aiAccountId,
        row: expired,
        transition: 'cancelled',
        causeId: 'expired',
        occurredAt: now,
      );
    }
  }

  Future<bool> _ensureOwned(
    Tx tx,
    String ownerAccountId,
    String aiAccountId,
  ) async {
    if (!isValidId(ownerAccountId) || !isValidId(aiAccountId, kind: 'ai')) {
      return false;
    }
    return isOwnedAiInTx(
      tx,
      ownerAccountId: ownerAccountId,
      aiAccountId: aiAccountId,
    );
  }

  Future<Result<CommitmentView>> _renderInTx(
    Tx tx,
    Map<String, Object?> row,
  ) async {
    final id = row['id'] as String;
    final owner = row['owner_account_id'] as String;
    final ai = row['ai_account_id'] as String;
    final title = _decryptText(
      row['title'] as String,
      aad: companionAad('companion_commitments', 'title', [owner, ai, id]),
    );
    if (title.isErr) return Err(title.failureOrNull!);
    String? detail;
    if (row['detail'] != null) {
      final decoded = _decryptText(
        row['detail'] as String,
        aad: companionAad('companion_commitments', 'detail', [owner, ai, id]),
      );
      if (decoded.isErr) return Err(decoded.failureOrNull!);
      detail = decoded.value;
    }
    String? quote;
    if (row['quote'] != null) {
      final decoded = _decryptText(
        row['quote'] as String,
        aad: companionAad('companion_commitments', 'quote', [owner, ai, id]),
      );
      if (decoded.isErr) return Err(decoded.failureOrNull!);
      quote = decoded.value;
    }
    final scheduleGeneration = row['schedule_generation'] as int;
    final reminders = await tx.query(
      'SELECT reminder_kind, due_at, delivered_at, schedule_generation '
      'FROM companion_commitment_reminders '
      'WHERE commitment_id = ? AND schedule_generation = ? '
      'ORDER BY due_at',
      [id, scheduleGeneration],
    );
    return Ok(
      CommitmentView(
        id: id,
        status: row['status'] as String,
        title: title.value,
        detail: detail,
        quote: quote,
        startsAt: row['starts_at'] as String,
        endsAt: row['ends_at'] as String?,
        utcOffsetMinutes: row['utc_offset_minutes'] as int,
        evidenceLevel: row['evidence_level'] as String,
        source: row['source'] as String,
        confidence: row['confidence'] as int,
        decidedAt: row['decided_at'] as String?,
        completedAt: row['completed_at'] as String?,
        candidateExpiresAt: row['candidate_expires_at'] as String?,
        createdAt: row['created_at'] as String,
        revision: row['revision'] as int,
        scheduleGeneration: scheduleGeneration,
        scheduleId: _scheduleId(id, scheduleGeneration),
        reminders: List<CommitmentReminderView>.unmodifiable([
          for (final reminder in reminders)
            CommitmentReminderView(
              kind: reminder['reminder_kind'] as String,
              dueAt: reminder['due_at'] as String,
              deliveredAt: reminder['delivered_at'] as String?,
              scheduleGeneration: reminder['schedule_generation'] as int,
            ),
        ]),
      ),
    );
  }

  Result<String> _decryptText(String sealed, {required String aad}) =>
      _cipher.decrypt(sealed, aad: aad);

  Result<
    ({
      String title,
      String? detail,
      String startsAt,
      String? endsAt,
      String? quote,
    })
  >
  _validateBasic({
    required String title,
    required String startsAt,
    required int utcOffsetMinutes,
    String? detail,
    String? endsAt,
    String? quote,
    List<String> sourceMessageIds = const <String>[],
  }) {
    final cleanedTitle = cleanText(title);
    if (cleanedTitle == null ||
        cleanedTitle.length > maxTitleLength ||
        hasControlCharacters(cleanedTitle)) {
      return err(FailureCode.invalidArgument, 'Invalid commitment title');
    }
    final cleanedDetail = cleanText(detail);
    if (cleanedDetail != null &&
        (cleanedDetail.length > maxDetailLength ||
            hasControlCharacters(cleanedDetail))) {
      return err(FailureCode.invalidArgument, 'Invalid commitment detail');
    }
    final cleanedQuote = cleanText(quote);
    if (cleanedQuote != null &&
        (cleanedQuote.length > maxQuoteLength ||
            hasControlCharacters(cleanedQuote))) {
      return err(FailureCode.invalidArgument, 'Invalid commitment quote');
    }
    if (sourceMessageIds.any((id) => !isValidId(id))) {
      return err(FailureCode.invalidArgument, 'Invalid source message id');
    }
    final window = _validateScheduleWindow(
      startsAt: startsAt,
      endsAt: endsAt,
      utcOffsetMinutes: utcOffsetMinutes,
    );
    if (window.isErr) return Err(window.failureOrNull!);
    return Ok((
      title: cleanedTitle,
      detail: cleanedDetail,
      startsAt: window.value.startsAt,
      endsAt: window.value.endsAt,
      quote: cleanedQuote,
    ));
  }

  /// 时间窗校验（创建与改期共用）：startsAt 归一化为 UTC，允许 [now-1d, now+730d]；
  /// endsAt 可选，必须晚于 startsAt 且不超过 startsAt 后 30 天；时区偏移在
  /// [-720, 840] 分钟内。
  Result<({String startsAt, String? endsAt})> _validateScheduleWindow({
    required String startsAt,
    String? endsAt,
    required int utcOffsetMinutes,
  }) {
    if (utcOffsetMinutes < minUtcOffsetMinutes ||
        utcOffsetMinutes > maxUtcOffsetMinutes) {
      return err(FailureCode.invalidArgument, 'Invalid utc offset');
    }
    final start = DateTime.tryParse(startsAt);
    if (start == null) {
      return err(FailureCode.invalidArgument, 'Invalid startsAt');
    }
    final normalizedStart = DateTime.utc(
      start.year,
      start.month,
      start.day,
      start.hour,
      start.minute,
      start.second,
      start.millisecond,
      start.microsecond,
    ).toIso8601String();
    final now = clock.now().toUtc();
    if (start.isBefore(now.subtract(const Duration(days: 1))) ||
        start.isAfter(now.add(const Duration(days: 730)))) {
      return err(FailureCode.invalidArgument, 'Commitment start out of range');
    }
    String? normalizedEnd;
    if (endsAt != null) {
      final end = DateTime.tryParse(endsAt);
      if (end == null ||
          !end.isAfter(start) ||
          end.isAfter(start.add(const Duration(days: 30)))) {
        return err(FailureCode.invalidArgument, 'Invalid endsAt');
      }
      normalizedEnd = end.toUtc().toIso8601String();
    }
    return Ok((startsAt: normalizedStart, endsAt: normalizedEnd));
  }
}
