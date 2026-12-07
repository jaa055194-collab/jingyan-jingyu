/// FR-56「AI 提议收件箱」：所有需要 owner 决定的事项集中在一张待办页。
///
/// 本片聚合四类由数据链路产生的待决事项：
/// * `about_me`：AI 的关于我档案修改提议（FR-51）；
/// * `diary_share`：她写完好日记后问「要不要给你看」（FR-52 / 口径 C-3）；
/// * `commitment_candidate`：从对话提取、需 owner 确认的约定候选（FR-53）；
/// * `sticky_candidate`：规则从 owner↔自己 AI 私聊提取、待确认的便利贴
///   候选（CR-12）。
///
/// M06 只依赖本文件定义的最小 [StickyInboxPort]，不 import M09 具体实现；
/// M09 的 StickyNoteService 实现该端口并由宿主装配注入。这样保持
/// `docs/architecture/01-layering.md` 的 M09 → M06 依赖方向。
///
/// 人格 P0 提议、pending 记忆、朋友圈/生图审批、时间胶囊 AI 时机、
/// 主动消息预检属于其它子域（FR-41/49/26/56），它们的待决项由各自模块通过
/// 同一收件箱接口登记——本片尚未接入，UI 上如实标注缺口。
///
/// 统一语义：未批准不生效；过期自动失效并留审计；owner 只能看到自己 AI 的
/// 提议；批量处理由客户端逐条调用（每条独立审计）。
library;

import 'package:jingyu_core/jingyu_core.dart';

import '../../storage/database.dart';
import 'about_me.dart';
import 'commitments.dart';
import 'companion_support.dart';
import 'diary.dart';

/// CR-12 便利贴接入 FR-56 的最小事务内端口。
///
/// 只暴露收件箱需要的 expire / pending / decide 三项能力；参数与返回均为
/// 普通值类型，M06 因此不依赖 M09 的具体服务或存储。实现方必须在调用方
/// 已开启的 [Tx] 内完成状态迁移与审计，避免跨事务裁决。
abstract interface class StickyInboxPort {
  /// 把过期候选转为 expired 并留一次审计。
  Future<void> expireCandidatesInTransaction(
    Tx tx, {
    required String ownerAccountId,
    required String aiAccountId,
    required DateTime now,
  });

  /// 读取 pending 候选的完整便利贴视图（调用前已过期）。
  Future<Result<List<Map<String, Object?>>>> pendingForInboxInTransaction(
    Tx tx, {
    required String ownerAccountId,
    required String aiAccountId,
  });

  /// 在收件箱已开启的事务内确认/拒绝一条候选。
  Future<Result<Map<String, Object?>>> decideInTransaction(
    Tx tx, {
    required String ownerAccountId,
    required String aiAccountId,
    required String noteId,
    required String decision,
    required DateTime now,
  });
}

/// AC-12 生图审批接入统一收件箱的最小端口。
///
/// 列表/过期在调用方事务内完成；`decide` 由实现方控制事务边界，因为 moment
/// 的图片复制必须在事务外完成，再在同一事务内执行 applier 与状态迁移。
abstract interface class ImageApprovalInboxPort {
  Future<void> expireCandidatesInTransaction(
    Tx tx, {
    required String ownerAccountId,
    required String aiAccountId,
    required DateTime now,
  });

  Future<Result<List<Map<String, Object?>>>> pendingForInboxInTransaction(
    Tx tx, {
    required String ownerAccountId,
    required String aiAccountId,
  });

  Future<Result<Map<String, Object?>>> decide({
    required String ownerAccountId,
    required String aiAccountId,
    required String approvalId,
    required String decision,
  });

  Future<Result<Map<String, Object?>>> decideInTransaction(
    Tx tx, {
    required String ownerAccountId,
    required String aiAccountId,
    required String approvalId,
    required String decision,
    required DateTime now,
  });
}

/// 收件箱内的一条待决事项。
final class InboxItemView {
  const InboxItemView({
    required this.itemId,
    required this.type,
    required this.title,
    required this.createdAt,
    this.aiAccountId,
    this.detail,
    this.expiresAt,
    this.metadata = const <String, Object?>{},
  });

  /// 形如 `about_me:<id>` / `diary_share:<id>` / `commitment_candidate:<id>`。
  final String itemId;
  final String type;
  final String title;
  final String createdAt;
  final String? aiAccountId;
  final String? detail;
  final String? expiresAt;
  final Map<String, Object?> metadata;

  Map<String, Object?> toJson() => <String, Object?>{
    'itemId': itemId,
    'type': type,
    'title': title,
    'createdAt': createdAt,
    'aiAccountId': aiAccountId,
    'detail': detail,
    'expiresAt': expiresAt,
    'metadata': metadata,
  };
}

/// FR-56 收件箱服务。
final class ProposalInboxService {
  ProposalInboxService({
    required Database database,
    required AboutMeService aboutMe,
    required DiaryService diary,
    required CommitmentService commitments,
    this.sticky,
    this.imageApprovals,
    this.clock = const SystemClock(),
    CompanionAuditWriter? writeAudit,
  }) : _database = database,
       _aboutMe = aboutMe,
       _diary = diary,
       _commitments = commitments,
       _writeAudit = writeAudit;

  final Database _database;
  final AboutMeService _aboutMe;
  final DiaryService _diary;
  final CommitmentService _commitments;

  /// CR-12 便利贴候选聚合；缺省 null 时旧三类收件箱行为完全不变。
  final StickyInboxPort? sticky;

  /// AC-12 生图审批聚合；缺省 null 时不新增计数键，旧行为不变。
  final ImageApprovalInboxPort? imageApprovals;
  final Clock clock;
  final CompanionAuditWriter? _writeAudit;

  static const String typeAboutMe = 'about_me';
  static const String typeDiaryShare = 'diary_share';
  static const String typeCommitmentCandidate = 'commitment_candidate';
  static const String typeStickyCandidate = 'sticky_candidate';
  static const String typeImageApproval = 'image_approval';

  static const Set<String> knownTypes = <String>{
    typeAboutMe,
    typeDiaryShare,
    typeCommitmentCandidate,
    typeStickyCandidate,
    typeImageApproval,
  };

  /// 列出当前 AI 的待决事项；读取时顺手让过期项失效（留审计）。
  Future<Result<Map<String, Object?>>> list({
    required String ownerAccountId,
    required String aiAccountId,
  }) async {
    if (!isValidId(ownerAccountId) || !isValidId(aiAccountId, kind: 'ai')) {
      return err(FailureCode.invalidArgument, 'Invalid inbox ids');
    }
    return _database.transaction((tx) async {
      if (!await _ownsAi(tx, ownerAccountId, aiAccountId)) {
        return err(FailureCode.notFound, 'AI not found');
      }
      final now = clock.now().toUtc();
      await _expireAboutMeInTx(tx, ownerAccountId, aiAccountId, now);
      await _expireDiarySharesInTx(tx, ownerAccountId, aiAccountId, now);
      await _commitments.expireCandidatesInTransaction(
        tx,
        ownerAccountId: ownerAccountId,
        aiAccountId: aiAccountId,
        now: now,
      );
      await sticky?.expireCandidatesInTransaction(
        tx,
        ownerAccountId: ownerAccountId,
        aiAccountId: aiAccountId,
        now: now,
      );
      await imageApprovals?.expireCandidatesInTransaction(
        tx,
        ownerAccountId: ownerAccountId,
        aiAccountId: aiAccountId,
        now: now,
      );
      final items = <InboxItemView>[];

      final proposalRows = await tx.query(
        'SELECT id, base_revision, changes, reason, created_at, expires_at '
        "FROM companion_profile_proposals WHERE ai_account_id = ? "
        "AND owner_account_id = ? AND status = 'pending' "
        'AND expires_at > ? ORDER BY created_at',
        [aiAccountId, ownerAccountId, now.toIso8601String()],
      );
      for (final row in proposalRows) {
        final id = row['id'] as String;
        final reason = row['reason'] as String;
        final decodedReason = _aboutMe.decryptProposalReason(
          sealed: reason,
          ownerAccountId: ownerAccountId,
          aiAccountId: aiAccountId,
          proposalId: id,
        );
        final rawChanges = _aboutMe.decryptProposalChanges(
          sealed: row['changes'] as String,
          ownerAccountId: ownerAccountId,
          aiAccountId: aiAccountId,
          proposalId: id,
        );
        if (decodedReason.isErr) return Err(decodedReason.failureOrNull!);
        if (rawChanges.isErr) return Err(rawChanges.failureOrNull!);
        final changes = rawChanges.value;
        final fields = changes is Map
            ? [
                for (final key in changes.keys)
                  if (key is String &&
                      AboutMeProfile.allowedFields.contains(key))
                    key,
              ]
            : const <String>[];
        items.add(
          InboxItemView(
            itemId: '$typeAboutMe:$id',
            type: typeAboutMe,
            title: '她想更新「关于我」档案',
            createdAt: row['created_at'] as String,
            aiAccountId: aiAccountId,
            detail: decodedReason.value,
            expiresAt: row['expires_at'] as String,
            metadata: <String, Object?>{
              'proposalId': id,
              'baseRevision': row['base_revision'],
              'fields': List<String>.unmodifiable(fields),
            },
          ),
        );
      }

      final offerRows = await tx.query(
        'SELECT o.id, o.created_at, o.expires_at, e.diary_day '
        'FROM companion_diary_share_offers o '
        'JOIN companion_diary_entries e ON e.id = o.entry_id '
        "WHERE o.ai_account_id = ? AND o.owner_account_id = ? "
        "AND o.status = 'pending' AND o.expires_at > ? ORDER BY o.created_at",
        [aiAccountId, ownerAccountId, now.toIso8601String()],
      );
      for (final row in offerRows) {
        final id = row['id'] as String;
        items.add(
          InboxItemView(
            itemId: '$typeDiaryShare:$id',
            type: typeDiaryShare,
            title: '她想让你看她写的日记',
            createdAt: row['created_at'] as String,
            aiAccountId: aiAccountId,
            detail: row['diary_day'] as String,
            expiresAt: row['expires_at'] as String,
            metadata: <String, Object?>{'offerId': id, 'day': row['diary_day']},
          ),
        );
      }

      final candidateRows = await tx.query(
        'SELECT id, title, starts_at, evidence_level, confidence, created_at, '
        "candidate_expires_at FROM companion_commitments "
        "WHERE ai_account_id = ? AND owner_account_id = ? "
        "AND status = 'candidate' ORDER BY starts_at",
        [aiAccountId, ownerAccountId],
      );
      for (final row in candidateRows) {
        final id = row['id'] as String;
        final title = _commitments.decryptCandidateTitle(
          sealed: row['title'] as String,
          ownerAccountId: ownerAccountId,
          aiAccountId: aiAccountId,
          commitmentId: id,
        );
        if (title.isErr) return Err(title.failureOrNull!);
        items.add(
          InboxItemView(
            itemId: '$typeCommitmentCandidate:$id',
            type: typeCommitmentCandidate,
            title: '她提议一个约定：${title.value}',
            createdAt: row['created_at'] as String,
            aiAccountId: aiAccountId,
            detail: row['starts_at'] as String,
            expiresAt: row['candidate_expires_at'] as String?,
            metadata: <String, Object?>{
              'commitmentId': id,
              'startsAt': row['starts_at'],
              'evidenceLevel': row['evidence_level'],
              'confidence': row['confidence'],
            },
          ),
        );
      }

      final stickyCandidates = await sticky?.pendingForInboxInTransaction(
        tx,
        ownerAccountId: ownerAccountId,
        aiAccountId: aiAccountId,
      );
      if (stickyCandidates != null) {
        if (stickyCandidates.isErr) {
          return Err(stickyCandidates.failureOrNull!);
        }
        for (final note in stickyCandidates.value) {
          final id = note['id']! as String;
          final kind = note['kind']! as String;
          final text = note['text']! as String;
          items.add(
            InboxItemView(
              itemId: '$typeStickyCandidate:$id',
              type: typeStickyCandidate,
              title: '她提议生成便利贴：$text',
              createdAt: note['createdAt']! as String,
              aiAccountId: aiAccountId,
              detail: kind,
              expiresAt: note['proposalExpiresAt'] as String?,
              metadata: <String, Object?>{
                'noteId': id,
                'kind': kind,
                'revision': note['revision'],
                'dueAt': note['dueAt'],
              },
            ),
          );
        }
      }

      final imageApprovalsPort = imageApprovals;
      if (imageApprovalsPort != null) {
        final approvals = await imageApprovalsPort.pendingForInboxInTransaction(
          tx,
          ownerAccountId: ownerAccountId,
          aiAccountId: aiAccountId,
        );
        if (approvals.isErr) return Err(approvals.failureOrNull!);
        for (final approval in approvals.value) {
          final id = approval['id']! as String;
          final metadata = (approval['metadata']! as Map)
              .cast<String, Object?>();
          items.add(
            InboxItemView(
              itemId: '$typeImageApproval:$id',
              type: typeImageApproval,
              title: approval['title']! as String,
              createdAt: approval['createdAt']! as String,
              aiAccountId: aiAccountId,
              detail: approval['detail'] as String?,
              expiresAt: approval['expiresAt'] as String?,
              metadata: metadata,
            ),
          );
        }
      }

      items.sort((a, b) => a.createdAt.compareTo(b.createdAt));
      final countedTypes = imageApprovals == null
          ? knownTypes.where((type) => type != typeImageApproval)
          : knownTypes;
      final counts = <String, Object?>{
        for (final type in countedTypes)
          type: items.where((item) => item.type == type).length,
      };
      return Ok(<String, Object?>{
        'items': [for (final item in items) item.toJson()],
        'counts': counts,
      });
    });
  }

  /// 对一条待决事项做出决定：`approve` / `reject`。
  Future<Result<Map<String, Object?>>> decide({
    required String ownerAccountId,
    required String aiAccountId,
    required String itemId,
    required String decision,
  }) async {
    if (!isValidId(ownerAccountId) || !isValidId(aiAccountId, kind: 'ai')) {
      return err(FailureCode.invalidArgument, 'Invalid inbox ids');
    }
    if (decision != 'approve' && decision != 'reject') {
      return err(FailureCode.invalidArgument, 'Invalid decision');
    }
    final parsed = _parseItemId(itemId);
    if (parsed == null) {
      return err(FailureCode.invalidArgument, 'Invalid inbox item id');
    }
    if (parsed.type == typeImageApproval) {
      final approvalService = imageApprovals;
      if (approvalService == null) {
        return err(FailureCode.invalidArgument, 'Approval service unavailable');
      }
      return approvalService.decide(
        ownerAccountId: ownerAccountId,
        aiAccountId: aiAccountId,
        approvalId: parsed.id,
        decision: decision,
      );
    }
    return _database.transaction((tx) async {
      if (!await _ownsAi(tx, ownerAccountId, aiAccountId)) {
        return err(FailureCode.notFound, 'AI not found');
      }
      final now = clock.now().toUtc();
      switch (parsed.type) {
        case typeAboutMe:
          return _aboutMe.decideProposalInTransaction(
            tx,
            ownerAccountId: ownerAccountId,
            aiAccountId: aiAccountId,
            proposalId: parsed.id,
            decision: decision,
            now: now,
          );
        case typeDiaryShare:
          return _diary.decideShareInTransaction(
            tx,
            ownerAccountId: ownerAccountId,
            aiAccountId: aiAccountId,
            offerId: parsed.id,
            decision: decision,
            now: now,
          );
        case typeCommitmentCandidate:
          if (decision == 'approve') {
            return _commitments.confirmCandidateInTransaction(
              tx,
              ownerAccountId: ownerAccountId,
              aiAccountId: aiAccountId,
              commitmentId: parsed.id,
              now: now,
            );
          }
          return _commitments.rejectCandidateInTransaction(
            tx,
            ownerAccountId: ownerAccountId,
            aiAccountId: aiAccountId,
            commitmentId: parsed.id,
            now: now,
          );
        case typeStickyCandidate:
          final stickyService = sticky;
          if (stickyService == null) {
            return err(
              FailureCode.invalidArgument,
              'Sticky service unavailable',
            );
          }
          return stickyService.decideInTransaction(
            tx,
            ownerAccountId: ownerAccountId,
            aiAccountId: aiAccountId,
            noteId: parsed.id,
            decision: decision,
            now: now,
          );
        default:
          return err(FailureCode.invalidArgument, 'Unknown inbox item type');
      }
    });
  }

  Future<void> _expireAboutMeInTx(
    Tx tx,
    String ownerAccountId,
    String aiAccountId,
    DateTime now,
  ) async {
    final rows = await tx.query(
      "SELECT id FROM companion_profile_proposals "
      "WHERE ai_account_id = ? AND owner_account_id = ? AND status = 'pending' "
      'AND expires_at <= ?',
      [aiAccountId, ownerAccountId, now.toIso8601String()],
    );
    for (final row in rows) {
      final id = row['id'] as String;
      await tx.execute(
        "UPDATE companion_profile_proposals SET status = 'expired', "
        'decided_at = ? WHERE id = ?',
        [now.toIso8601String(), id],
      );
      await _audit(
        tx,
        at: now,
        actorId: ownerAccountId,
        action: 'inbox.aboutMeExpire',
        targetId: id,
        meta: {'owner': ownerAccountId, 'ai': aiAccountId},
      );
    }
  }

  Future<void> _expireDiarySharesInTx(
    Tx tx,
    String ownerAccountId,
    String aiAccountId,
    DateTime now,
  ) async {
    final rows = await tx.query(
      "SELECT id FROM companion_diary_share_offers "
      "WHERE ai_account_id = ? AND owner_account_id = ? AND status = 'pending' "
      'AND expires_at <= ?',
      [aiAccountId, ownerAccountId, now.toIso8601String()],
    );
    for (final row in rows) {
      final id = row['id'] as String;
      await tx.execute(
        "UPDATE companion_diary_share_offers SET status = 'expired', "
        'decided_at = ? WHERE id = ?',
        [now.toIso8601String(), id],
      );
      await _audit(
        tx,
        at: now,
        actorId: ownerAccountId,
        action: 'inbox.diaryShareExpire',
        targetId: id,
        meta: {'owner': ownerAccountId, 'ai': aiAccountId},
      );
    }
  }

  Future<void> _audit(
    Tx tx, {
    required DateTime at,
    required String actorId,
    required String action,
    required String targetId,
    Map<String, Object?> meta = const <String, Object?>{},
  }) => writeCompanionAudit(
    _writeAudit,
    tx,
    at: at,
    actorId: actorId,
    action: action,
    targetKind: 'inbox',
    targetId: targetId,
    meta: meta,
  );

  Future<bool> _ownsAi(Tx tx, String ownerAccountId, String aiAccountId) =>
      isOwnedAiInTx(
        tx,
        ownerAccountId: ownerAccountId,
        aiAccountId: aiAccountId,
      );

  static ({String type, String id})? _parseItemId(String itemId) {
    final separator = itemId.indexOf(':');
    if (separator <= 0 || separator >= itemId.length - 1) return null;
    final type = itemId.substring(0, separator);
    final id = itemId.substring(separator + 1);
    if (!knownTypes.contains(type) || !isValidId(id)) return null;
    return (type: type, id: id);
  }
}
