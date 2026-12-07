/// AC-12「生图审批收件箱」：AI 主动生成配图后，先交给 owner 审批；
/// 未批准不会写日记配图、也不会发布朋友圈。
///
/// 语义：
/// * 生产者只通过 [ImageApprovalPort] 登记待审项；同一 generation 最多一条
///   pending（数据库 partial unique 兜底）。
/// * title/detail/payload 都是私密文本，由 [ImageApprovalService] 用既有
///   AES-GCM 列加密落库，AAD 绑定 owner/AI/审批 id；密文/路径不进入审计。
/// * approve 时在同一收件箱事务内调用 [ImageApprovalApplier]；applier 失败
///   返回 Err 且不改变审批状态，保持 pending 可重试。moment 的附件复制在
///   外层 `decide` 完成后覆盖 payload，复制失败同样保持 pending。
/// * owner 只能裁决自己名下 AI 的待审项；跨 owner/不存在一律 notFound。
library;

import 'package:jingyu_core/jingyu_core.dart';

import '../../storage/cipher.dart';
import '../../storage/database.dart';
import 'companion_support.dart';
import 'proposal_inbox.dart';

/// M05 生产者使用的创建端口：返回审批 id；不返回任何生图提示词或路径。
typedef ImageApprovalPort =
    Future<Result<String>> Function({
      required String ownerAccountId,
      required String aiAccountId,
      required String generationId,
      required String scene,
      required String targetKind,
      String? targetId,
      required String title,
      String? detail,
      required Map<String, Object?> payload,
    });

/// M06 审批执行器：approve 且校验通过后在调用方已开启的 [Tx] 内应用。
typedef ImageApprovalApplier =
    Future<Result<void>> Function(
      Tx tx, {
      required String ownerAccountId,
      required String aiAccountId,
      required String generationId,
      required String scene,
      required String targetKind,
      String? targetId,
      required Map<String, Object?> payload,
    });

/// moment 审批的复制准备（组合层实现）。复制发生在收件箱事务外；返回的
/// attachmentId 是 AI 名下拷贝。applier 失败时 [ImageApprovalPreparedAttachment.discard]
/// 会尽力删除该拷贝，避免留下不可见的孤立附件。
typedef ImageApprovalMomentPreparer =
    Future<Result<ImageApprovalPreparedAttachment>> Function({
      required String ownerAccountId,
      required String aiAccountId,
      required String approvalId,
      required String generationId,
      required Map<String, Object?> payload,
    });

/// 组合层准备好的 AI 名下附件拷贝。
final class ImageApprovalPreparedAttachment {
  const ImageApprovalPreparedAttachment({
    required this.attachmentId,
    required this.discard,
  });

  final String attachmentId;
  final Future<void> Function() discard;
}

/// applier 收到的归一化目标，仅测试/组合诊断使用。
typedef ImageApprovalTarget = ({
  String ownerAccountId,
  String aiAccountId,
  String generationId,
  String scene,
  String targetKind,
  String? targetId,
  Map<String, Object?> payload,
});

/// FR-56 生图审批服务。
final class ImageApprovalService implements ImageApprovalInboxPort {
  ImageApprovalService({
    required Database database,
    required ColumnCipher cipher,
    this.clock = const SystemClock(),
    CompanionAuditWriter? writeAudit,
    ImageApprovalApplier? applier,
    ImageApprovalMomentPreparer? prepareMomentAttachment,
    String Function()? newId,
  }) : _database = database,
       _cipher = cipher,
       _writeAudit = writeAudit,
       _applier = applier,
       _prepareMomentAttachment = prepareMomentAttachment,
       _newId = newId ?? (() => newCompanionId('approval'));

  final Database _database;
  final ColumnCipher _cipher;
  final Clock clock;
  final CompanionAuditWriter? _writeAudit;
  final ImageApprovalApplier? _applier;
  final ImageApprovalMomentPreparer? _prepareMomentAttachment;
  final String Function() _newId;

  static const Duration defaultTtl = Duration(days: 7);
  static const int maxTitleLength = 200;
  static const int maxDetailLength = 500;

  static const Set<String> _scenes = <String>{
    'user_request',
    'chat_unprompted',
    'proactive_to_owner',
    'selfie_share',
    'sticker_generation',
    'diary_illustration',
    'moment_illustration',
  };

  String _aad(
    String field,
    String ownerAccountId,
    String aiAccountId,
    String approvalId,
  ) =>
      'companion_image_approvals:$field:$ownerAccountId:$aiAccountId:$approvalId';

  /// 生产者可直接把本方法作为 [ImageApprovalPort] 注入；事务边界在服务内。
  Future<Result<String>> create({
    required String ownerAccountId,
    required String aiAccountId,
    required String generationId,
    required String scene,
    required String targetKind,
    String? targetId,
    required String title,
    String? detail,
    required Map<String, Object?> payload,
  }) => _database.transaction(
    (tx) => createInTransaction(
      tx,
      ownerAccountId: ownerAccountId,
      aiAccountId: aiAccountId,
      generationId: generationId,
      scene: scene,
      targetKind: targetKind,
      targetId: targetId,
      title: title,
      detail: detail,
      payload: payload,
    ),
  );

  /// 在生产者/审批链路已开启的事务内创建待审项。
  Future<Result<String>> createInTransaction(
    Tx tx, {
    required String ownerAccountId,
    required String aiAccountId,
    required String generationId,
    required String scene,
    required String targetKind,
    String? targetId,
    required String title,
    String? detail,
    required Map<String, Object?> payload,
    DateTime? expiresAt,
  }) async {
    if (!isValidId(ownerAccountId) ||
        !isValidId(aiAccountId, kind: 'ai') ||
        !isValidId(generationId) ||
        !_scenes.contains(scene) ||
        !const {'diary', 'moment'}.contains(targetKind) ||
        (targetKind == 'diary' && targetId == null) ||
        (targetId != null && !isValidId(targetId)) ||
        title.trim().isEmpty ||
        title.length > maxTitleLength ||
        (detail != null && detail.length > maxDetailLength)) {
      return err(FailureCode.invalidArgument, 'Invalid image approval');
    }
    final normalizedPayload = Map<String, Object?>.unmodifiable(
      Map<String, Object?>.from(payload),
    );
    final attachmentId = normalizedPayload['attachmentId'];
    if (attachmentId is! String || !isValidId(attachmentId)) {
      return err(FailureCode.invalidArgument, 'Invalid image approval');
    }
    if (!await isOwnedAiInTx(
      tx,
      ownerAccountId: ownerAccountId,
      aiAccountId: aiAccountId,
    )) {
      return err(FailureCode.notFound, 'AI not found');
    }
    final duplicate = await tx.query(
      "SELECT 1 FROM companion_image_approvals WHERE generation_id = ? "
      "AND status = 'pending' LIMIT 1",
      [generationId],
    );
    if (duplicate.isNotEmpty) {
      return err(FailureCode.conflict, 'Image approval already pending');
    }
    final now = clock.now().toUtc();
    final expiry = expiresAt?.toUtc() ?? now.add(defaultTtl);
    if (!expiry.isAfter(now)) {
      return err(FailureCode.invalidArgument, 'Invalid image approval expiry');
    }
    final String id;
    try {
      id = _newId();
    } on FormatException {
      return err(FailureCode.internal, 'Invalid generated approval id');
    }
    await tx.execute(
      '''
INSERT INTO companion_image_approvals(
  id, owner_account_id, ai_account_id, generation_id, scene, target_kind,
  target_id, title, detail, payload, status, created_at, decided_at, expires_at
) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'pending', ?, NULL, ?)
''',
      [
        id,
        ownerAccountId,
        aiAccountId,
        generationId,
        scene,
        targetKind,
        targetId,
        _cipher.encrypt(
          title.trim(),
          aad: _aad('title', ownerAccountId, aiAccountId, id),
        ),
        detail == null
            ? null
            : _cipher.encrypt(
                detail,
                aad: _aad('detail', ownerAccountId, aiAccountId, id),
              ),
        _cipher.encrypt(
          encodeJson(normalizedPayload),
          aad: _aad('payload', ownerAccountId, aiAccountId, id),
        ),
        now.toIso8601String(),
        expiry.toIso8601String(),
      ],
    );
    return Ok(id);
  }

  /// 统一收件箱端口沿用候选审批命名；实际过期逻辑只有一份。
  @override
  Future<void> expireCandidatesInTransaction(
    Tx tx, {
    required String ownerAccountId,
    required String aiAccountId,
    required DateTime now,
  }) => expireInTransaction(
    tx,
    ownerAccountId: ownerAccountId,
    aiAccountId: aiAccountId,
    now: now,
  );

  /// 过期 pending 一律转 expired 并留一次审计；返回不暴露审批内容。
  Future<void> expireInTransaction(
    Tx tx, {
    required String ownerAccountId,
    required String aiAccountId,
    required DateTime now,
  }) async {
    final rows = await tx.query(
      "SELECT id FROM companion_image_approvals WHERE ai_account_id = ? "
      "AND owner_account_id = ? AND status = 'pending' AND expires_at <= ?",
      [aiAccountId, ownerAccountId, now.toIso8601String()],
    );
    for (final row in rows) {
      final id = row['id'] as String;
      await tx.execute(
        "UPDATE companion_image_approvals SET status = 'expired', "
        'decided_at = ? WHERE id = ?',
        [now.toIso8601String(), id],
      );
      await writeCompanionAudit(
        _writeAudit,
        tx,
        at: now,
        actorId: ownerAccountId,
        action: 'inbox.imageApprovalExpire',
        targetKind: 'inbox',
        targetId: id,
        meta: {'owner': ownerAccountId, 'ai': aiAccountId},
      );
    }
  }

  /// pending 审批投影：解密 title/detail/payload，只暴露收件箱需要的元数据。
  @override
  Future<Result<List<Map<String, Object?>>>> pendingForInboxInTransaction(
    Tx tx, {
    required String ownerAccountId,
    required String aiAccountId,
  }) async {
    if (!isValidId(ownerAccountId) || !isValidId(aiAccountId, kind: 'ai')) {
      return err(FailureCode.invalidArgument, 'Invalid inbox ids');
    }
    final rows = await tx.query(
      '''
SELECT id, title, detail, payload, generation_id, target_id, scene, target_kind,
       created_at, expires_at
FROM companion_image_approvals
WHERE ai_account_id = ? AND owner_account_id = ? AND status = 'pending'
  AND expires_at > ?
ORDER BY created_at, id
''',
      [aiAccountId, ownerAccountId, clock.now().toUtc().toIso8601String()],
    );
    final items = <Map<String, Object?>>[];
    for (final row in rows) {
      final id = row['id'] as String;
      final title = _cipher.decrypt(
        row['title'] as String,
        aad: _aad('title', ownerAccountId, aiAccountId, id),
      );
      if (title.isErr) {
        return err(FailureCode.internal, 'Stored approval cannot be decoded');
      }
      final detailValue = row['detail'];
      String? detail;
      if (detailValue is String) {
        final decoded = _cipher.decrypt(
          detailValue,
          aad: _aad('detail', ownerAccountId, aiAccountId, id),
        );
        if (decoded.isErr) {
          return err(FailureCode.internal, 'Stored approval cannot be decoded');
        }
        detail = decoded.value;
      }
      final payload = _cipher.decrypt(
        row['payload'] as String,
        aad: _aad('payload', ownerAccountId, aiAccountId, id),
      );
      if (payload.isErr) {
        return err(FailureCode.internal, 'Stored approval cannot be decoded');
      }
      final decodedPayload = decodeJsonObject(payload.value);
      if (decodedPayload == null) {
        return err(FailureCode.internal, 'Stored approval cannot be decoded');
      }
      final attachmentId = decodedPayload['attachmentId'];
      items.add(<String, Object?>{
        'id': id,
        'title': title.value,
        'detail': detail,
        'createdAt': row['created_at'] as String,
        'expiresAt': row['expires_at'] as String,
        'metadata': <String, Object?>{
          'generationId': row['generation_id'] as String,
          'scene': row['scene'] as String,
          'targetKind': row['target_kind'] as String,
          'targetId': row['target_id'] as String?,
          'attachmentId': attachmentId is String ? attachmentId : null,
        },
      });
    }
    return Ok(List<Map<String, Object?>>.unmodifiable(items));
  }

  /// owner 的裁决入口。moment approve 先在事务外复制附件，失败保持 pending。
  @override
  Future<Result<Map<String, Object?>>> decide({
    required String ownerAccountId,
    required String aiAccountId,
    required String approvalId,
    required String decision,
  }) async {
    if (!isValidId(ownerAccountId) || !isValidId(aiAccountId, kind: 'ai')) {
      return err(FailureCode.invalidArgument, 'Invalid inbox ids');
    }
    if (decision != 'approve' && decision != 'reject') {
      return err(FailureCode.invalidArgument, 'Invalid decision');
    }
    if (!isValidId(approvalId)) {
      return err(FailureCode.invalidArgument, 'Invalid inbox item id');
    }
    if (decision == 'reject') {
      return _database.transaction(
        (tx) => decideInTransaction(
          tx,
          ownerAccountId: ownerAccountId,
          aiAccountId: aiAccountId,
          approvalId: approvalId,
          decision: decision,
          now: clock.now().toUtc(),
        ),
      );
    }
    final rows = await _database.query(
      '''
SELECT target_kind, payload, status, expires_at
FROM companion_image_approvals
WHERE id = ? AND owner_account_id = ? AND ai_account_id = ?
''',
      [approvalId, ownerAccountId, aiAccountId],
    );
    if (rows.isEmpty) return err(FailureCode.notFound, 'AI not found');
    final row = rows.single;
    if (row['status'] != 'pending') {
      return err(FailureCode.conflict, 'Approval already decided');
    }
    if (!clock.now().toUtc().isBefore(
      DateTime.parse(row['expires_at'] as String),
    )) {
      return _database.transaction(
        (tx) => decideInTransaction(
          tx,
          ownerAccountId: ownerAccountId,
          aiAccountId: aiAccountId,
          approvalId: approvalId,
          decision: decision,
          now: clock.now().toUtc(),
        ),
      );
    }
    final targetKind = row['target_kind'] as String;
    Map<String, Object?>? payloadOverride;
    ImageApprovalPreparedAttachment? prepared;
    if (targetKind == 'moment') {
      final prepare = _prepareMomentAttachment;
      if (prepare == null) {
        return err(FailureCode.modelUnavailable, 'Moment approval unavailable');
      }
      final sealed = row['payload'] as String;
      final decoded = _cipher.decrypt(
        sealed,
        aad: _aad('payload', ownerAccountId, aiAccountId, approvalId),
      );
      if (decoded.isErr) {
        return err(FailureCode.internal, 'Stored approval cannot be decoded');
      }
      final payload = decodeJsonObject(decoded.value);
      if (payload == null) {
        return err(FailureCode.internal, 'Stored approval cannot be decoded');
      }
      final generation = await _generationId(approvalId);
      if (generation.isErr) return Err(generation.failureOrNull!);
      final copied = await prepare(
        ownerAccountId: ownerAccountId,
        aiAccountId: aiAccountId,
        approvalId: approvalId,
        generationId: generation.value,
        payload: payload,
      );
      if (copied.isErr) return Err(copied.failureOrNull!);
      prepared = copied.value;
      payloadOverride = {...payload, 'attachmentId': prepared.attachmentId};
    }
    final result = await _database.transaction(
      (tx) => _decideInTransaction(
        tx,
        ownerAccountId: ownerAccountId,
        aiAccountId: aiAccountId,
        approvalId: approvalId,
        decision: decision,
        now: clock.now().toUtc(),
        payloadOverride: payloadOverride,
      ),
    );
    if (result.isErr) {
      try {
        await prepared?.discard();
      } catch (_) {
        // 复制清理失败不改变裁决结果；孤立附件由后续清理负责。
      }
    }
    return result;
  }

  /// 收件箱事务内的状态迁移；approve 先执行 applier，失败不写裁决结果。
  @override
  Future<Result<Map<String, Object?>>> decideInTransaction(
    Tx tx, {
    required String ownerAccountId,
    required String aiAccountId,
    required String approvalId,
    required String decision,
    required DateTime now,
  }) => _decideInTransaction(
    tx,
    ownerAccountId: ownerAccountId,
    aiAccountId: aiAccountId,
    approvalId: approvalId,
    decision: decision,
    now: now,
  );

  Future<Result<Map<String, Object?>>> _decideInTransaction(
    Tx tx, {
    required String ownerAccountId,
    required String aiAccountId,
    required String approvalId,
    required String decision,
    required DateTime now,
    Map<String, Object?>? payloadOverride,
  }) async {
    if (decision != 'approve' && decision != 'reject') {
      return err(FailureCode.invalidArgument, 'Invalid decision');
    }
    if (!isValidId(approvalId)) {
      return err(FailureCode.invalidArgument, 'Invalid inbox item id');
    }
    final rows = await tx.query(
      '''
SELECT generation_id, scene, target_kind, target_id, payload, status, expires_at
FROM companion_image_approvals
WHERE id = ? AND owner_account_id = ? AND ai_account_id = ?
''',
      [approvalId, ownerAccountId, aiAccountId],
    );
    if (rows.isEmpty) return err(FailureCode.notFound, 'AI not found');
    final row = rows.single;
    if (row['status'] != 'pending') {
      return err(FailureCode.conflict, 'Approval already decided');
    }
    if (!now.isBefore(DateTime.parse(row['expires_at'] as String))) {
      await tx.execute(
        "UPDATE companion_image_approvals SET status = 'expired', "
        'decided_at = ? WHERE id = ?',
        [now.toIso8601String(), approvalId],
      );
      await writeCompanionAudit(
        _writeAudit,
        tx,
        at: now,
        actorId: ownerAccountId,
        action: 'inbox.imageApprovalExpire',
        targetKind: 'inbox',
        targetId: approvalId,
        meta: {'owner': ownerAccountId, 'ai': aiAccountId},
      );
      return err(FailureCode.conflict, 'Approval expired');
    }
    if (decision == 'reject') {
      await tx.execute(
        "UPDATE companion_image_approvals SET status = 'rejected', "
        'decided_at = ? WHERE id = ?',
        [now.toIso8601String(), approvalId],
      );
      await writeCompanionAudit(
        _writeAudit,
        tx,
        at: now,
        actorId: ownerAccountId,
        action: 'inbox.imageApprovalReject',
        targetKind: 'inbox',
        targetId: approvalId,
        meta: {'owner': ownerAccountId, 'ai': aiAccountId},
      );
      return Ok(<String, Object?>{
        'id': approvalId,
        'status': 'rejected',
        'applied': false,
      });
    }
    final applier = _applier;
    if (applier == null) {
      return err(FailureCode.modelUnavailable, 'Approval applier unavailable');
    }
    final generationId = row['generation_id'] as String;
    final scene = row['scene'] as String;
    final targetKind = row['target_kind'] as String;
    final targetId = row['target_id'] as String?;
    final sealed = row['payload'] as String;
    final decoded = _cipher.decrypt(
      sealed,
      aad: _aad('payload', ownerAccountId, aiAccountId, approvalId),
    );
    if (decoded.isErr) {
      return err(FailureCode.internal, 'Stored approval cannot be decoded');
    }
    final payload = decodeJsonObject(decoded.value);
    if (payload == null) {
      return err(FailureCode.internal, 'Stored approval cannot be decoded');
    }
    final appliedPayload = payloadOverride == null
        ? payload
        : Map<String, Object?>.unmodifiable(payloadOverride);
    final applied = await applier(
      tx,
      ownerAccountId: ownerAccountId,
      aiAccountId: aiAccountId,
      generationId: generationId,
      scene: scene,
      targetKind: targetKind,
      targetId: targetId,
      payload: appliedPayload,
    );
    if (applied.isErr) return Err(applied.failureOrNull!);
    await tx.execute(
      "UPDATE companion_image_approvals SET status = 'approved', "
      'decided_at = ? WHERE id = ? AND status = ?',
      [now.toIso8601String(), approvalId, 'pending'],
    );
    await writeCompanionAudit(
      _writeAudit,
      tx,
      at: now,
      actorId: ownerAccountId,
      action: 'inbox.imageApprovalApprove',
      targetKind: 'inbox',
      targetId: approvalId,
      meta: {
        'owner': ownerAccountId,
        'ai': aiAccountId,
        'generationId': generationId,
      },
    );
    return Ok(<String, Object?>{
      'id': approvalId,
      'status': 'approved',
      'applied': true,
    });
  }

  Future<Result<String>> _generationId(String approvalId) async {
    final rows = await _database.query(
      'SELECT generation_id FROM companion_image_approvals WHERE id = ?',
      [approvalId],
    );
    if (rows.isEmpty) return err(FailureCode.notFound, 'AI not found');
    final id = rows.single['generation_id'];
    if (id is! String) {
      return err(FailureCode.internal, 'Stored approval cannot be decoded');
    }
    return Ok(id);
  }
}
