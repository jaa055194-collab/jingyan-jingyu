import 'dart:convert';
import 'dart:math';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import '../../audit/audit_log.dart';
import '../../messages/sqlite_message_store.dart';
import '../../social/owner_ai_direct_consent.dart';
import '../../storage/cipher.dart';
import '../../storage/database.dart';

/// 时间胶囊：本人写给自有 AI 的加密留言，到期后由 AI 在既有的已同意私聊投递。
///
/// 安全边界：
/// * `content` 只以 AES-GCM 密文入库，AAD 绑定 `时间胶囊 id + owner`，因此复制
///   到另一行/另一 owner 都无法解密；到期前任何服务路径都不调用解密。
/// * 列表/取消/详情视图永不返回正文；只有 [readContent] 在服务端时钟达到
///   `open_at` 后才解密返回。
/// * 投递不是新建会话：仅当 owner↔AI 已存在 `ownerTextOnly` 已同意且可用的
///   私聊（canonical 对、双方 active、AI 归属该 owner、无 block）时，以 AI
///   身份向该会话 append 一条文本消息；条件不满足时保持 sealed，下一 tick
///   重试，绝不提前、越权、另建会话或补造离线经历。
/// * 投递幂等：`clientMsgId = capsule:<id>`，重复 tick 不会产生第二条消息。
/// * 审计只记 id/action，不含正文/标题。
class TimeCapsuleService {
  TimeCapsuleService({
    required Database database,
    required ColumnCipher cipher,
    required SqliteMessageStore store,
    this.clock = const SystemClock(),
    Future<void> Function(Tx tx, AuditEntry entry)? writeAudit,
    String Function()? newId,
  }) : _database = database,
       _cipher = cipher,
       _store = store,
       _writeAudit = writeAudit,
       _newId = newId ?? _randomId;

  final Database _database;
  final ColumnCipher _cipher;
  final SqliteMessageStore _store;
  final Clock clock;
  final Future<void> Function(Tx tx, AuditEntry entry)? _writeAudit;
  final String Function() _newId;

  /// 正文长度（UTF-16 code units）上限。
  static const int maxContentLength = 4000;

  /// 开启时间最远 10 年（按 3650 天近似，闰年差异不影响拒绝语义）。
  static const Duration maxOpenAhead = Duration(days: 3650);

  /// 列表最多返回的胶囊条数（有界）。
  static const int listLimit = 100;

  /// 本片无标题字段；正文本身即全部内容（文档记录）。
  static const String contentAadPrefix = 'time_capsules:content';

  static final Random _random = Random.secure();

  static String _randomId() => base64Url
      .encode(List.generate(24, (_) => _random.nextInt(256)))
      .replaceAll('=', '');

  static bool _valid(String value) {
    try {
      validateId(value);
      return true;
    } on FormatException {
      return false;
    }
  }

  Result<T> _invalid<T>(String message) =>
      err(FailureCode.invalidArgument, message);
  Result<T> _notFound<T>() => err(FailureCode.notFound, 'Not found');
  Result<T> _conflict<T>(String message) => err(FailureCode.conflict, message);

  String _contentAad(String ownerAccountId, String capsuleId) =>
      '$contentAadPrefix:$ownerAccountId:$capsuleId';

  /// 新建胶囊。owner 只来自认证 principal，不接受请求体里的 actor/owner。
  Future<Result<Map<String, Object?>>> create({
    required String ownerAccountId,
    required String aiAccountId,
    required String content,
    required DateTime openAt,
  }) async {
    if (!_valid(ownerAccountId) ||
        !_valid(aiAccountId) ||
        content.length > maxContentLength ||
        content.trim().isEmpty) {
      return _invalid('Invalid capsule input');
    }
    final now = clock.now().toUtc();
    final at = openAt.toUtc();
    if (!at.isAfter(now)) {
      return _invalid('openAt must be in the future');
    }
    if (at.difference(now) > maxOpenAhead) {
      return _invalid('openAt is too far in the future');
    }
    return _database.transaction((tx) async {
      final owner = await tx.query(
        "SELECT id FROM account WHERE id=? AND kind='human' AND disabled=0",
        [ownerAccountId],
      );
      if (owner.isEmpty) return _notFound();
      // Ownership is re-read from canonical ai_operator; never inferred.
      final owned = await tx.query(
        '''
SELECT a.id FROM account a
JOIN ai_operator o ON o.ai_id=a.id AND o.operator_id=?
JOIN account h ON h.id=o.operator_id AND h.kind='human' AND h.disabled=0
WHERE a.id=? AND a.kind='ai' AND a.disabled=0
''',
        [ownerAccountId, aiAccountId],
      );
      if (owned.isEmpty) return _notFound();
      final id = _newId();
      if (!_valid(id)) return _invalid('Invalid capsule id');
      final createdAt = clock.now().toUtc().toIso8601String();
      await tx.execute(
        '''
INSERT INTO time_capsules(id,owner_account_id,ai_account_id,content,open_at,created_at,status)
VALUES(?,?,?,?,?,?,'sealed')
''',
        [
          id,
          ownerAccountId,
          aiAccountId,
          _cipher.encrypt(content, aad: _contentAad(ownerAccountId, id)),
          at.toIso8601String(),
          createdAt,
        ],
      );
      await _audit(
        tx,
        actorId: ownerAccountId,
        action: 'time_capsule.create',
        targetId: id,
        meta: {'aiAccountId': aiAccountId},
      );
      return Ok(
        _view(
          id: id,
          aiAccountId: aiAccountId,
          openAt: at,
          status: 'sealed',
          createdAt: createdAt,
        ),
      );
    });
  }

  /// 本人胶囊列表；只含元数据，不含正文，也不解密。
  Future<Result<List<Map<String, Object?>>>> list({
    required String ownerAccountId,
  }) async {
    if (!_valid(ownerAccountId)) return _invalid('Invalid owner');
    final rows = await _database.query(
      '''
SELECT id,ai_account_id,open_at,status,created_at FROM time_capsules
WHERE owner_account_id=? ORDER BY open_at, rowid LIMIT ?
''',
      [ownerAccountId, listLimit],
    );
    return Ok([
      for (final row in rows)
        _view(
          id: row['id'] as String,
          aiAccountId: row['ai_account_id'] as String,
          openAt: _asUtc(row['open_at']),
          status: row['status'] as String,
          createdAt: row['created_at'] as String,
        ),
    ]);
  }

  /// 仅本人、且服务端时钟已到开启时间后才解密；未到期/已取消一律不解密。
  Future<Result<Map<String, Object?>>> readContent({
    required String ownerAccountId,
    required String capsuleId,
  }) async {
    if (!_valid(ownerAccountId) || !_valid(capsuleId)) {
      return _invalid('Invalid capsule id');
    }
    return _database.transaction((tx) async {
      final rows = await tx.query(
        'SELECT * FROM time_capsules WHERE id=? AND owner_account_id=?',
        [capsuleId, ownerAccountId],
      );
      if (rows.isEmpty) return _notFound();
      final row = rows.single;
      final status = row['status'] as String;
      if (status == 'cancelled') return _conflict('Capsule cancelled');
      final due = _asUtc(row['open_at']);
      // Time check precedes decryption: sealed rows are never decrypted early.
      if (clock.now().toUtc().isBefore(due)) {
        return _conflict('Capsule is not open yet');
      }
      final decoded = _cipher.decrypt(
        row['content'] as String,
        aad: _contentAad(ownerAccountId, capsuleId),
      );
      if (decoded.isErr) {
        return err(FailureCode.internal, 'Stored capsule cannot be decoded');
      }
      return Ok({
        'id': capsuleId,
        'content': decoded.value,
        'status': status,
        'deliveredAt': row['delivered_at'],
        'openAt': due.toIso8601String(),
      });
    });
  }

  /// 仅本人、sealed 且未到期可取消；到期后不可取消（避免吞掉待投递内容）。
  Future<Result<void>> cancel({
    required String ownerAccountId,
    required String capsuleId,
  }) async {
    if (!_valid(ownerAccountId) || !_valid(capsuleId)) {
      return _invalid<void>('Invalid capsule id');
    }
    return _database.transaction((tx) async {
      final rows = await tx.query(
        'SELECT status,open_at FROM time_capsules WHERE id=? AND owner_account_id=?',
        [capsuleId, ownerAccountId],
      );
      if (rows.isEmpty) return _notFound();
      final row = rows.single;
      if (row['status'] != 'sealed') {
        return _conflict<void>('Only a sealed capsule can be cancelled');
      }
      if (!clock.now().toUtc().isBefore(_asUtc(row['open_at']))) {
        return _conflict<void>('Capsule is already due');
      }
      final changed = await tx.execute(
        "UPDATE time_capsules SET status='cancelled' WHERE id=? AND owner_account_id=? AND status='sealed'",
        [capsuleId, ownerAccountId],
      );
      if (changed != 1) {
        return _conflict<void>('Capsule state changed');
      }
      await _audit(
        tx,
        actorId: ownerAccountId,
        action: 'time_capsule.cancel',
        targetId: capsuleId,
      );
      return const Ok<void>(null);
    });
  }

  /// 到期投递 tick。[now] 仅供测试注入；正式运行使用服务端 [clock]。
  ///
  /// 返回本次真正新投递的条数（幂等命中不计）。单条失败只回滚该条并保持
  /// sealed，下一 tick 重试；不会把失败当成已投递。
  Future<int> deliverDue({DateTime? now}) async {
    final current = now?.toUtc() ?? clock.now().toUtc();
    final candidates = await _database.query('''
SELECT id,owner_account_id,ai_account_id,open_at FROM time_capsules
WHERE status='sealed' ORDER BY rowid
''');
    var delivered = 0;
    for (final candidate in candidates) {
      final id = candidate['id'] as String;
      final due = _tryUtc(candidate['open_at']);
      if (due == null || due.isAfter(current)) continue;
      try {
        final fresh = await _database.transaction((tx) async {
          final rows = await tx.query(
            'SELECT * FROM time_capsules WHERE id=?',
            [id],
          );
          if (rows.isEmpty) return false;
          final row = rows.single;
          if (row['status'] != 'sealed') return false;
          final rowDue = _tryUtc(row['open_at']);
          if (rowDue == null || rowDue.isAfter(current)) return false;
          final owner = row['owner_account_id'] as String;
          final aiAccount = row['ai_account_id'] as String;
          final conversation = await _activeConsentConversation(
            tx,
            ownerAccountId: owner,
            aiAccountId: aiAccount,
          );
          // No consented private chat (or it is revoked/blocked/disabled):
          // stay sealed, never create a conversation or leak content.
          if (conversation == null) return false;
          final decoded = _cipher.decrypt(
            row['content'] as String,
            aad: _contentAad(owner, id),
          );
          if (decoded.isErr) throw const _CapsuleDeliveryFailure();
          final appended = await _store.appendInTransaction(
            tx,
            conversationId: conversation,
            senderId: aiAccount,
            clientMsgId: 'capsule:$id',
            kind: MessageKind.text,
            body: {
              'text': decoded.value,
              'source': 'time_capsule',
              'capsuleId': id,
            },
          );
          if (appended.isErr) throw const _CapsuleDeliveryFailure();
          final messageId = appended.value.message.messageId;
          final changed = await tx.execute(
            """
UPDATE time_capsules SET status='delivered', delivered_message_id=?, delivered_at=?
WHERE id=? AND status='sealed'
""",
            [messageId, current.toIso8601String(), id],
          );
          if (changed != 1) throw const _CapsuleDeliveryFailure();
          await _audit(
            tx,
            actorId: owner,
            action: 'time_capsule.deliver',
            targetId: id,
            meta: {'aiAccountId': aiAccount},
          );
          return !appended.value.duplicate;
        });
        if (fresh) delivered++;
      } catch (_) {
        // Transient failure: the transaction rolled back, the capsule stays
        // sealed, and a later tick may retry.
      }
    }
    return delivered;
  }

  /// 已同意且当前可用的 owner↔AI 私聊会话 id；否则 null。
  ///
  /// 复用 `OwnerAiDirectConsent.resolveInTx` 作为唯一授权判定（canonical 对、
  /// enabled、双方 active、AI 归属 owner、无 block），胶囊侧只补
  /// `ai_profile.account_id = 接收 AI` 的绑定。
  Future<String?> _activeConsentConversation(
    Tx tx, {
    required String ownerAccountId,
    required String aiAccountId,
  }) async {
    final candidates = await tx.query(
      '''
SELECT g.conversation_id AS conversation_id FROM owner_ai_direct_grants g
JOIN ai_profile p ON p.id=g.ai_profile_id AND p.account_id=g.ai_account_id
WHERE g.owner_account_id=? AND g.ai_account_id=? AND g.enabled=1
''',
      [ownerAccountId, aiAccountId],
    );
    for (final candidate in candidates) {
      final conversationId = candidate['conversation_id'] as String;
      final grant = await OwnerAiDirectConsent.resolveInTx(
        tx,
        ownerAccountId: ownerAccountId,
        conversationId: conversationId,
      );
      if (grant != null && grant.aiAccountId == aiAccountId) {
        return conversationId;
      }
    }
    return null;
  }

  Future<void> _audit(
    Tx tx, {
    required String actorId,
    required String action,
    required String targetId,
    Map<String, Object?> meta = const {},
  }) async {
    final writer = _writeAudit;
    if (writer == null) return;
    await writer(
      tx,
      AuditEntry(
        at: clock.now(),
        actorId: actorId,
        action: action,
        targetKind: 'time_capsule',
        targetId: targetId,
        meta: meta,
      ),
    );
  }

  Map<String, Object?> _view({
    required String id,
    required String aiAccountId,
    required DateTime openAt,
    required String status,
    required String createdAt,
  }) => {
    'id': id,
    'aiAccountId': aiAccountId,
    'openAt': openAt.toUtc().toIso8601String(),
    'status': status,
    'createdAt': createdAt,
  };

  static DateTime _asUtc(Object? value) =>
      DateTime.parse(value! as String).toUtc();

  static DateTime? _tryUtc(Object? value) {
    if (value is! String) return null;
    return DateTime.tryParse(value)?.toUtc();
  }
}

final class _CapsuleDeliveryFailure implements Exception {
  const _CapsuleDeliveryFailure();
}

/// 便于外部（模块/测试）读取的 JSON 视图键集合。
const Set<String> timeCapsuleViewFields = {
  'id',
  'aiAccountId',
  'openAt',
  'status',
  'createdAt',
};
