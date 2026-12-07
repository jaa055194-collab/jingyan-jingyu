/// CR-09 生成式礼物宿主权威服务。
///
/// 本片只登记 owner 持有的既有图片附件 [payloadRef]，不生成图片、不复制媒体字节；
/// FR-59 的真实生成、配额、生成前内容审核由生成侧负责。这里仅拒绝调用方已经
/// 声明的真人肖像、公众人物、未成年人与冒充标记，不能把它当作真实内容审核。
///
/// `generated`/`generatedLabel` 是内容标注。`generationVerified` 只在 merged
/// AC-12 ledger 中存在同一 owner/AI/附件的 completed 行时为 true；
/// `deliveryVerified=false`：批准、转赠与接受都不是真实投递证明。
///
/// 审批固定开启且本片无关闭入口。只有 operator 能把 pendingApproval 礼物批准为
/// approved；转赠在接收方接受前对接收方也不可见。所有礼物视图都带生成标注。
library;

import 'dart:convert';
import 'dart:math';

import 'package:jingyu_core/jingyu_core.dart';

import '../../audit/audit_log.dart';
import '../../storage/cipher.dart';
import '../../storage/database.dart';

/// 生成式礼物的 SQL 持久化与状态机。
final class GiftsService {
  GiftsService({
    required Database database,
    required ColumnCipher cipher,
    this.clock = const SystemClock(),
    String Function()? newId,
    Future<void> Function(Tx tx, AuditEntry entry)? writeAudit,
  }) : _database = database,
       _cipher = cipher,
       _newId = newId ?? _randomId,
       _writeAudit = writeAudit;

  final Database _database;
  final ColumnCipher _cipher;
  final Clock clock;
  final String Function() _newId;
  final Future<void> Function(Tx tx, AuditEntry entry)? _writeAudit;

  static const Set<String> giftKinds = {
    'sticker',
    'wallpaper',
    'card',
    'portrait',
  };
  static const int maxTitleLength = 100;
  static const int listLimit = 100;
  static const String generatedLabel = 'AI 生成内容（非真实照片）';

  static String _randomId() {
    final random = Random.secure();
    return base64UrlEncode(List.generate(24, (_) => random.nextInt(256)));
  }

  static bool _validId(String raw) {
    try {
      validateId(raw);
      return true;
    } on FormatException {
      return false;
    }
  }

  Result<T> _invalid<T>(String message) =>
      err(FailureCode.invalidArgument, message);
  Result<T> _notFound<T>() => err(FailureCode.notFound, 'Not found');
  Result<T> _conflict<T>(String message) => err(FailureCode.conflict, message);

  /// 登记一个由 owner 持有的既有图片附件引用；一律先进入待审批。
  Future<Result<Map<String, Object?>>> register({
    required String ownerAccountId,
    required String aiAccountId,
    required String kind,
    required String payloadRef,
    required String title,
    bool realPersonPortrait = false,
    bool publicFigure = false,
    bool minor = false,
    bool impersonation = false,
  }) async {
    final trimmedTitle = title.trim();
    if (!_validId(ownerAccountId) ||
        !_validId(aiAccountId) ||
        !_validId(payloadRef) ||
        !giftKinds.contains(kind) ||
        trimmedTitle.isEmpty ||
        trimmedTitle.length > maxTitleLength ||
        realPersonPortrait ||
        publicFigure ||
        minor ||
        impersonation) {
      return _invalid('Invalid or disallowed gift');
    }
    final id = _newId();
    if (!_validId(id)) return _invalid('Invalid generated gift id');
    return _database.transaction((tx) async {
      if (!await _ensureOwned(tx, ownerAccountId, aiAccountId)) {
        return _notFound();
      }
      final payloads = await tx.query(
        'SELECT owner_account_id,kind,mime FROM attachments WHERE id=?',
        [payloadRef],
      );
      if (payloads.isEmpty) return _invalid('Invalid gift payload');
      final payload = payloads.single;
      final mime = payload['mime']! as String;
      if (payload['owner_account_id'] != ownerAccountId ||
          payload['kind'] != 'image' ||
          !mime.startsWith('image/')) {
        return _invalid('Invalid gift payload');
      }
      final now = clock.now().toUtc().toIso8601String();
      await tx.execute(
        '''INSERT INTO gifts
        (id,owner_account_id,ai_account_id,kind,payload_ref,title,status,
         created_at,approved_at,rejected_at,
         transfer_to_account_id,transfer_requested_at,transfer_accepted_at)
        VALUES(?,?,?,?,?,?,'pendingApproval',?,NULL,NULL,NULL,NULL,NULL)''',
        [
          id,
          ownerAccountId,
          aiAccountId,
          kind,
          payloadRef,
          _cipher.encrypt(trimmedTitle, aad: _titleAad(ownerAccountId, id)),
          now,
        ],
      );
      await _audit(
        tx,
        actorId: ownerAccountId,
        action: 'gift.register',
        targetId: id,
        meta: {'aiAccountId': aiAccountId, 'kind': kind},
      );
      final row = (await tx.query('SELECT * FROM gifts WHERE id=?', [
        id,
      ])).single;
      return _render(tx, row);
    });
  }

  /// 当前当事人相关礼物。待接收者只有在 accept 后才进入结果。
  Future<Result<List<Map<String, Object?>>>> list({
    required String accountId,
  }) async {
    if (!_validId(accountId)) return _invalid('Invalid account');
    return _database.transaction((tx) async {
      final rows = await tx.query(
        '''SELECT g.* FROM gifts g
        JOIN account ai ON ai.id=g.ai_account_id AND ai.kind='ai' AND ai.disabled=0
        JOIN ai_operator o ON o.ai_id=g.ai_account_id
          AND o.operator_id=g.owner_account_id
        JOIN account h ON h.id=g.owner_account_id
          AND h.kind='human' AND h.disabled=0
        WHERE g.owner_account_id=? OR g.ai_account_id=?
          OR (g.transfer_to_account_id=? AND g.status='transferAccepted')
        ORDER BY g.created_at DESC,g.rowid DESC LIMIT ?''',
        [accountId, accountId, accountId, listLimit],
      );
      final items = <Map<String, Object?>>[];
      for (final row in rows) {
        final view = await _render(tx, row);
        if (view.isErr) return Err(view.failureOrNull!);
        items.add(view.value);
      }
      return Ok(List<Map<String, Object?>>.unmodifiable(items));
    });
  }

  /// 仅 owner、生成 AI 与已经接受转赠的接收方可读；待接收者得到 404。
  Future<Result<Map<String, Object?>>> get({
    required String accountId,
    required String giftId,
  }) async {
    if (!_validId(accountId) || !_validId(giftId)) {
      return _invalid('Invalid gift id');
    }
    return _database.transaction((tx) async {
      final row = await _activeGift(tx, giftId);
      if (row == null || !_isParty(row, accountId)) return _notFound();
      return _render(tx, row);
    });
  }

  /// operator 批准并原子地记录 approvedAt；这不代表生成来源或投递已验证。
  Future<Result<Map<String, Object?>>> approve({
    required String ownerAccountId,
    required String giftId,
  }) async {
    if (!_validId(ownerAccountId) || !_validId(giftId)) {
      return _invalid('Invalid gift approval');
    }
    return _database.transaction((tx) async {
      final row = await _ownedGift(tx, ownerAccountId, giftId);
      if (row == null) return _notFound();
      if (row['status'] != 'pendingApproval') {
        return _conflict('Gift is not pending approval');
      }
      final now = clock.now().toUtc().toIso8601String();
      final changed = await tx.execute(
        "UPDATE gifts SET status='approved',approved_at=? "
        "WHERE id=? AND status='pendingApproval'",
        [now, giftId],
      );
      if (changed != 1) return _conflict('Gift state changed');
      await _audit(
        tx,
        actorId: ownerAccountId,
        action: 'gift.approve',
        targetId: giftId,
      );
      return _render(
        tx,
        (await tx.query('SELECT * FROM gifts WHERE id=?', [giftId])).single,
      );
    });
  }

  /// operator 驳回待审批礼物；驳回不会写入批准时间。
  Future<Result<Map<String, Object?>>> reject({
    required String ownerAccountId,
    required String giftId,
  }) async {
    if (!_validId(ownerAccountId) || !_validId(giftId)) {
      return _invalid('Invalid gift rejection');
    }
    return _database.transaction((tx) async {
      final row = await _ownedGift(tx, ownerAccountId, giftId);
      if (row == null) return _notFound();
      if (row['status'] != 'pendingApproval') {
        return _conflict('Gift is not pending approval');
      }
      final now = clock.now().toUtc().toIso8601String();
      await tx.execute(
        "UPDATE gifts SET status='rejected',rejected_at=? WHERE id=?",
        [now, giftId],
      );
      await _audit(
        tx,
        actorId: ownerAccountId,
        action: 'gift.reject',
        targetId: giftId,
      );
      return _render(
        tx,
        (await tx.query('SELECT * FROM gifts WHERE id=?', [giftId])).single,
      );
    });
  }

  /// 只有原 operator 可转赠已批准礼物；接收方接受前不改变其可见性。
  Future<Result<Map<String, Object?>>> transfer({
    required String ownerAccountId,
    required String giftId,
    required String toAccountId,
  }) async {
    if (!_validId(ownerAccountId) ||
        !_validId(giftId) ||
        !_validId(toAccountId) ||
        toAccountId == ownerAccountId) {
      return _invalid('Invalid gift transfer');
    }
    return _database.transaction((tx) async {
      final row = await _ownedGift(tx, ownerAccountId, giftId);
      if (row == null) return _notFound();
      if (row['status'] != 'approved') {
        return _conflict('Only an approved gift can be transferred');
      }
      final recipient = await tx.query(
        "SELECT id FROM account WHERE id=? AND kind='human' AND disabled=0",
        [toAccountId],
      );
      if (recipient.isEmpty) return _notFound();
      final now = clock.now().toUtc().toIso8601String();
      await tx.execute(
        "UPDATE gifts SET status='transferPending',transfer_to_account_id=?,"
        'transfer_requested_at=?,transfer_accepted_at=NULL WHERE id=?',
        [toAccountId, now, giftId],
      );
      await _audit(
        tx,
        actorId: ownerAccountId,
        action: 'gift.transfer',
        targetId: giftId,
        meta: {'toAccountId': toAccountId},
      );
      return _render(
        tx,
        (await tx.query('SELECT * FROM gifts WHERE id=?', [giftId])).single,
      );
    });
  }

  /// 只有 transfer 指定的接收方可以接受。重复接受幂等返回同一状态。
  Future<Result<Map<String, Object?>>> accept({
    required String accountId,
    required String giftId,
  }) async {
    if (!_validId(accountId) || !_validId(giftId)) {
      return _invalid('Invalid gift acceptance');
    }
    return _database.transaction((tx) async {
      final row = await _activeGift(tx, giftId);
      if (row == null || row['transfer_to_account_id'] != accountId) {
        return _notFound();
      }
      if (row['status'] == 'transferAccepted') return _render(tx, row);
      if (row['status'] != 'transferPending') return _notFound();
      final recipient = await tx.query(
        "SELECT id FROM account WHERE id=? AND kind='human' AND disabled=0",
        [accountId],
      );
      if (recipient.isEmpty) return _notFound();
      final now = clock.now().toUtc().toIso8601String();
      await tx.execute(
        "UPDATE gifts SET status='transferAccepted',transfer_accepted_at=? "
        "WHERE id=? AND status='transferPending'",
        [now, giftId],
      );
      await _audit(
        tx,
        actorId: accountId,
        action: 'gift.accept',
        targetId: giftId,
      );
      return _render(
        tx,
        (await tx.query('SELECT * FROM gifts WHERE id=?', [giftId])).single,
      );
    });
  }

  Future<bool> _ensureOwned(Tx tx, String owner, String ai) async {
    final rows = await tx.query(
      '''SELECT ai.id FROM account ai
      JOIN ai_operator o ON o.ai_id=ai.id AND o.operator_id=?
      JOIN account h ON h.id=o.operator_id AND h.kind='human' AND h.disabled=0
      WHERE ai.id=? AND ai.kind='ai' AND ai.disabled=0''',
      [owner, ai],
    );
    return rows.length == 1;
  }

  Future<Map<String, Object?>?> _ownedGift(
    Tx tx,
    String owner,
    String giftId,
  ) async {
    final rows = await tx.query(
      '''SELECT g.* FROM gifts g
      JOIN account ai ON ai.id=g.ai_account_id AND ai.kind='ai' AND ai.disabled=0
      JOIN ai_operator o ON o.ai_id=g.ai_account_id AND o.operator_id=?
      JOIN account h ON h.id=o.operator_id AND h.kind='human' AND h.disabled=0
      WHERE g.id=? AND g.owner_account_id=?''',
      [owner, giftId, owner],
    );
    return rows.isEmpty ? null : rows.single;
  }

  Future<Map<String, Object?>?> _activeGift(Tx tx, String giftId) async {
    final rows = await tx.query(
      '''SELECT g.* FROM gifts g
      JOIN account ai ON ai.id=g.ai_account_id AND ai.kind='ai' AND ai.disabled=0
      JOIN ai_operator o ON o.ai_id=g.ai_account_id
        AND o.operator_id=g.owner_account_id
      JOIN account h ON h.id=g.owner_account_id
        AND h.kind='human' AND h.disabled=0
      WHERE g.id=?''',
      [giftId],
    );
    return rows.isEmpty ? null : rows.single;
  }

  bool _isParty(Map<String, Object?> row, String accountId) =>
      row['owner_account_id'] == accountId ||
      row['ai_account_id'] == accountId ||
      (row['status'] == 'transferAccepted' &&
          row['transfer_to_account_id'] == accountId);

  /// Completeness is proven only when the merged AC-12 generation ledger has a
  /// completed row for this exact owner, AI account and attachment reference.
  /// Ordinary owner-owned images and generations from another AI stay false.
  Future<bool> _generationVerified(Tx tx, Map<String, Object?> row) async {
    final rows = await tx.query(
      '''SELECT 1 FROM image_generations
      WHERE attachment_id=? AND owner_id=? AND ai_account_id=?
        AND status='completed' LIMIT 1''',
      [row['payload_ref'], row['owner_account_id'], row['ai_account_id']],
    );
    return rows.isNotEmpty;
  }

  Future<Result<Map<String, Object?>>> _render(
    Tx tx,
    Map<String, Object?> row,
  ) async {
    final id = row['id']! as String;
    final owner = row['owner_account_id']! as String;
    final title = _cipher.decrypt(
      row['title']! as String,
      aad: _titleAad(owner, id),
    );
    if (title.isErr) {
      return err(FailureCode.internal, 'Stored gift cannot be decoded');
    }
    final generationVerified = await _generationVerified(tx, row);
    return Ok(<String, Object?>{
      'id': id,
      'ownerAccountId': owner,
      'aiAccountId': row['ai_account_id'],
      'kind': row['kind'],
      'payloadRef': row['payload_ref'],
      'title': title.value,
      'status': row['status'],
      'approvalRequired': true,
      'generated': true,
      'generatedLabel': generatedLabel,
      'generationVerified': generationVerified,
      'deliveryVerified': false,
      'createdAt': row['created_at'],
      'approvedAt': row['approved_at'],
      'rejectedAt': row['rejected_at'],
      'transferToAccountId': row['transfer_to_account_id'],
      'transferRequestedAt': row['transfer_requested_at'],
      'transferAcceptedAt': row['transfer_accepted_at'],
    });
  }

  String _titleAad(String owner, String giftId) => 'gifts:title:$owner:$giftId';

  Future<void> _audit(
    Tx tx, {
    required String actorId,
    required String action,
    required String targetId,
    Map<String, Object?> meta = const <String, Object?>{},
  }) async {
    final writer = _writeAudit;
    if (writer == null) return;
    await writer(
      tx,
      AuditEntry(
        at: clock.now().toUtc(),
        actorId: actorId,
        action: action,
        targetKind: 'gift',
        targetId: targetId,
        meta: meta,
      ),
    );
  }
}
