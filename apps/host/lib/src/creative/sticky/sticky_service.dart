/// CR-12 便利贴（她的备忘）宿主权威服务。
///
/// 规则边界：
/// * 只接受 [proposeFromAcceptedMessage] 传入的、已由
///   `owner_ai_direct_sources` 证明为 owner↔自己 AI canonical 私聊的文本；
///   群聊、第三人、AI 自己消息、flash/audio 与普通闲聊都不生成候选。
/// * 候选必须经 FR-56 收件箱由 owner 确认后才上会话顶部/目标板；未确认
///   不产生页面提醒。规则只覆盖显式「待办/记得/别忘了/链接/想法」前缀。
/// * 一键清空以 owner+AI 全局 `boardRevision` CAS，并按 clientOperationId
///   保存首次响应；重放不覆盖其他设备后来新增的内容。
/// * 到期提醒只是页面位点 + ack，不是系统通知；升级只创建 FR-53 候选约定，
///   仍走既有收件箱审批，绝不直接确认。
/// * 正文/quote 以 AES-GCM 加密落库，AAD 绑定 owner+AI+noteId+字段；审计
///   只记 action/id/revision/kind/count，不记正文、quote 或链接。
library;

import 'dart:convert';
import 'dart:math';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import '../../ai/companion/proposal_inbox.dart' show StickyInboxPort;
import '../../audit/audit_log.dart';
import '../../messages/message_store.dart';
import '../../storage/cipher.dart';
import '../../storage/database.dart';

/// 审计写入器（默认接 SqliteAuditLog.recordInTransaction）。
typedef StickyAuditWriter = Future<void> Function(Tx tx, AuditEntry entry);

/// 升级为 FR-53 候选约定的请求。由宿主装配层桥接到既有
/// [CommitmentService.createCandidate]，不绕过其状态机。
final class StickyCommitmentRequest {
  const StickyCommitmentRequest({
    required this.ownerAccountId,
    required this.aiAccountId,
    required this.title,
    required this.startsAt,
    required this.utcOffsetMinutes,
    required this.quote,
    required this.sourceMessageIds,
    required this.dedupeKey,
  });

  final String ownerAccountId;
  final String aiAccountId;
  final String title;
  final String startsAt;
  final int utcOffsetMinutes;
  final String? quote;
  final List<String> sourceMessageIds;
  final String dedupeKey;
}

/// 跨模块候选创建入口。既有约定服务与本服务不能共享一个 SQLite 事务时，
/// 采用可重试幂等两阶段：先按 `sticky:<noteId>` dedupe 创建候选，再标记
/// 便利贴 upgraded；崩溃窗口内重试会命中同一候选。
typedef StickyCommitmentFactory =
    Future<Result<Map<String, Object?>>> Function(
      StickyCommitmentRequest request,
    );

/// phase2 在调用方已开启的 SQLite 事务里重读真实 candidate 状态的端口。
/// 由宿主桥接到 M06，StickyNoteService 不查询/解密 companion 私有实现。
typedef StickyCommitmentReader =
    Future<Result<Map<String, Object?>>> Function(
      Tx tx, {
      required String ownerAccountId,
      required String aiAccountId,
      required String commitmentId,
    });

/// 规则分类结果。
typedef StickyRule = ({String kind, String text});

/// CR-12 便利贴服务。实现 M06 收件箱的最小端口，依赖方向 M09 → M06。
final class StickyNoteService implements StickyInboxPort {
  StickyNoteService({
    required Database database,
    required ColumnCipher cipher,
    this.clock = const SystemClock(),
    StickyAuditWriter? writeAudit,
    String Function()? newId,
    this.createCommitmentCandidate,
    this.readCommitmentCandidate,
  }) : _database = database,
       _cipher = cipher,
       _writeAudit = writeAudit,
       _newId = newId ?? _newStickyId;

  final Database _database;
  final ColumnCipher _cipher;
  final Clock clock;
  final StickyAuditWriter? _writeAudit;
  final String Function() _newId;
  final StickyCommitmentFactory? createCommitmentCandidate;
  final StickyCommitmentReader? readCommitmentCandidate;

  static const Set<String> kinds = <String>{'todo', 'promise', 'link', 'idea'};
  static const Set<String> terminalStatuses = <String>{
    'rejected',
    'expired',
    'cleared',
  };
  static const int maxTextLength = 500;
  static const int maxSourceMessages = 8;
  static const int maxListLimit = 100;
  static const int maxConfirmedNotes = 100;
  static const int maxReminders = 50;
  static const Duration candidateTtl = Duration(days: 7);
  static const int minUtcOffsetMinutes = -720;
  static const int maxUtcOffsetMinutes = 840;
  static final RegExp _operationIdPattern = RegExp(r'^[A-Za-z0-9_-]{1,64}$');

  static String _newStickyId() {
    final random = Random.secure();
    return base64UrlEncode(List<int>.generate(24, (_) => random.nextInt(256)));
  }

  /// 规则分类器：保守、可测试，不做任何模型推断。
  ///
  /// `待办/记得/别忘了` 允许直接跟内容或冒号；`链接/想法` 必须是明确前缀
  /// 且后接冒号或空白，避免把「链接在哪里」这类普通句子当候选。
  /// 任务前缀后的 remainder 若是问句（吗/么/呢/问号/是/什么/啥/怎么/如何
  /// 开头），说明用户在询问而不是陈述待办，必须拒绝。
  static StickyRule? classify(String raw) {
    final text = raw.trim();
    if (text.isEmpty ||
        text.length > maxTextLength ||
        _hasControlCharacters(text)) {
      return null;
    }
    for (final label in const <String>['待办', '记得', '别忘了']) {
      if (!text.startsWith(label)) continue;
      final remainder = text.substring(label.length).trim();
      if (remainder.isEmpty || _startsWithQuestion(remainder)) return null;
      return (kind: label == '待办' ? 'todo' : 'promise', text: text);
    }
    for (final label in const <String>['链接', '想法']) {
      if (!text.startsWith(label)) continue;
      final remainder = text.substring(label.length);
      if (remainder.isEmpty) return null;
      final first = remainder.codeUnitAt(0);
      final explicit = first == 0x3a || first == 0xff1a || first <= 0x20;
      if (!explicit) return null;
      if (remainder.trim().isEmpty) return null;
      return (kind: label == '链接' ? 'link' : 'idea', text: text);
    }
    return null;
  }

  /// 观察者入口：只读取已证明来源，不信任调用方传入的 owner/AI。
  ///
  /// 在校验/写入的同一事务里重新确认当前 AI 归属与启用中的 canonical
  /// owner-DM grant；缺来源、撤权、群聊或非 owner 文本一律 notFound。
  Future<Result<Map<String, Object?>>> proposeFromAcceptedMessage({
    required StoredMessage message,
  }) async {
    if (message.kind != MessageKind.text ||
        message.body.length != 1 ||
        message.body['text'] is! String) {
      return err(FailureCode.notFound, 'Not an owner-direct text source');
    }
    final rawText = message.body['text']! as String;
    final rule = classify(rawText);
    if (rule == null) {
      if (_hasExplicitMarkerPrefix(rawText) &&
          (rawText.trim().length > maxTextLength ||
              _hasControlCharacters(rawText))) {
        return err(FailureCode.invalidArgument, 'Invalid sticky text');
      }
      return err(FailureCode.notFound, 'No explicit sticky rule matched');
    }
    if (!_validId(message.messageId) ||
        !_validId(message.conversationId) ||
        !_validId(message.senderId)) {
      return err(FailureCode.invalidArgument, 'Invalid sticky source');
    }
    return _database.transaction((tx) async {
      final sourceRows = await tx.query(
        '''
SELECT s.source_message_id,s.owner_account_id,s.ai_profile_id,
       s.ai_account_id,s.conversation_id,s.grant_revision
FROM owner_ai_direct_sources s
JOIN direct_conversations d ON d.id=s.conversation_id
 AND ((d.account_low=s.owner_account_id AND d.account_high=s.ai_account_id)
   OR (d.account_high=s.owner_account_id AND d.account_low=s.ai_account_id))
JOIN owner_ai_direct_grants g ON g.owner_account_id=s.owner_account_id
 AND g.ai_profile_id=s.ai_profile_id AND g.ai_account_id=s.ai_account_id
 AND g.conversation_id=s.conversation_id AND g.enabled=1
 AND s.grant_revision=g.revision
JOIN ai_profile p ON p.id=s.ai_profile_id AND p.account_id=s.ai_account_id
JOIN account ai ON ai.id=s.ai_account_id AND ai.kind='ai' AND ai.disabled=0
JOIN ai_operator o ON o.ai_id=s.ai_account_id
 AND o.operator_id=s.owner_account_id
JOIN account h ON h.id=s.owner_account_id AND h.kind='human' AND h.disabled=0
WHERE s.source_message_id=?
''',
        [message.messageId],
      );
      if (sourceRows.length != 1) {
        return err(FailureCode.notFound, 'Owner-direct source not found');
      }
      final source = sourceRows.single;
      if (source['owner_account_id'] != message.senderId ||
          source['conversation_id'] != message.conversationId) {
        return err(FailureCode.notFound, 'Owner-direct source mismatch');
      }
      final owner = source['owner_account_id']! as String;
      final ai = source['ai_account_id']! as String;
      final conversation = source['conversation_id']! as String;
      final sourceKey = jsonEncode(<String>[message.messageId]);
      final existing = await tx.query(
        'SELECT * FROM sticky_notes WHERE ai_account_id=? '
        'AND source_message_ids=?',
        [ai, sourceKey],
      );
      if (existing.isNotEmpty) {
        final board = await _boardRevisionInTx(tx, owner, ai);
        final note = _render(existing.single, board);
        if (note.isErr) return Err(note.failureOrNull!);
        return Ok(<String, Object?>{'note': note.value, 'duplicate': true});
      }
      final now = clock.now().toUtc();
      final id = _newId();
      if (!_validId(id)) {
        return err(FailureCode.internal, 'Invalid generated sticky id');
      }
      final board = await _boardRevisionInTx(tx, owner, ai);
      await tx.execute(
        '''INSERT INTO sticky_notes
(id,owner_account_id,ai_account_id,conversation_id,kind,text,quote,
 source_message_ids,status,revision,board_revision,due_at,
 utc_offset_minutes,created_at,updated_at,decided_at,proposal_expires_at,
 upgraded_commitment_id,reminder_delivered_at)
VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)''',
        [
          id,
          owner,
          ai,
          conversation,
          rule.kind,
          _cipher.encrypt(rule.text, aad: _aad(owner, ai, id, field: 'text')),
          _cipher.encrypt(rule.text, aad: _aad(owner, ai, id, field: 'quote')),
          sourceKey,
          'pending',
          1,
          board,
          null,
          null,
          now.toIso8601String(),
          now.toIso8601String(),
          null,
          now.add(candidateTtl).toIso8601String(),
          null,
          null,
        ],
      );
      await _audit(
        tx,
        at: now,
        actorId: ai,
        action: 'sticky.propose',
        targetId: id,
        meta: <String, Object?>{
          'owner': owner,
          'ai': ai,
          'kind': rule.kind,
          'revision': 1,
        },
      );
      final row = (await tx.query('SELECT * FROM sticky_notes WHERE id=?', [
        id,
      ])).single;
      final note = _render(row, board);
      if (note.isErr) return Err(note.failureOrNull!);
      return Ok(<String, Object?>{'note': note.value, 'duplicate': false});
    });
  }

  /// 目标板/候选列表。读取时先让过期候选失效并留审计。
  Future<Result<Map<String, Object?>>> list({
    required String ownerAccountId,
    required String aiAccountId,
    String status = 'confirmed',
    int limit = 50,
  }) async {
    if (!_validId(ownerAccountId) ||
        !_validId(aiAccountId, kind: 'ai') ||
        !const <String>{'confirmed', 'pending', 'all'}.contains(status) ||
        limit < 1 ||
        limit > maxListLimit) {
      return err(FailureCode.invalidArgument, 'Invalid sticky list input');
    }
    return _database.transaction((tx) async {
      if (!await _ensureOwned(tx, ownerAccountId, aiAccountId)) {
        return err(FailureCode.notFound, 'AI not found');
      }
      final now = clock.now().toUtc();
      await expireCandidatesInTransaction(
        tx,
        ownerAccountId: ownerAccountId,
        aiAccountId: aiAccountId,
        now: now,
      );
      final board = await _boardRevisionInTx(tx, ownerAccountId, aiAccountId);
      final where = switch (status) {
        'pending' => "status='pending'",
        'confirmed' => "status='confirmed'",
        _ => "status IN ('pending','confirmed','upgraded')",
      };
      final rows = await tx.query(
        'SELECT * FROM sticky_notes WHERE owner_account_id=? '
        'AND ai_account_id=? AND $where '
        'ORDER BY CASE WHEN due_at IS NULL THEN 1 ELSE 0 END, '
        'due_at ASC, created_at DESC, rowid DESC LIMIT ?',
        [ownerAccountId, aiAccountId, limit],
      );
      final items = <Map<String, Object?>>[];
      for (final row in rows) {
        final rendered = _render(row, board);
        if (rendered.isErr) return Err(rendered.failureOrNull!);
        items.add(rendered.value);
      }
      return Ok(<String, Object?>{
        'items': List<Map<String, Object?>>.unmodifiable(items),
        'boardRevision': board,
      });
    });
  }

  /// 收件箱确认/拒绝入口（独立事务版本）。
  Future<Result<Map<String, Object?>>> decide({
    required String ownerAccountId,
    required String aiAccountId,
    required String noteId,
    required String decision,
  }) => _database.transaction(
    (tx) => decideInTransaction(
      tx,
      ownerAccountId: ownerAccountId,
      aiAccountId: aiAccountId,
      noteId: noteId,
      decision: decision,
      now: clock.now().toUtc(),
    ),
  );

  /// 收件箱裁决的事务内入口：状态迁移、board CAS 与审计同事务。
  @override
  Future<Result<Map<String, Object?>>> decideInTransaction(
    Tx tx, {
    required String ownerAccountId,
    required String aiAccountId,
    required String noteId,
    required String decision,
    required DateTime now,
  }) async {
    if (!_validId(ownerAccountId) ||
        !_validId(aiAccountId, kind: 'ai') ||
        !_validId(noteId) ||
        !const <String>{'approve', 'reject'}.contains(decision)) {
      return err(FailureCode.invalidArgument, 'Invalid sticky decision');
    }
    if (!await _ensureOwned(tx, ownerAccountId, aiAccountId)) {
      return err(FailureCode.notFound, 'AI not found');
    }
    final row = (await tx.query(
      'SELECT * FROM sticky_notes WHERE id=? AND owner_account_id=? '
      'AND ai_account_id=?',
      [noteId, ownerAccountId, aiAccountId],
    )).firstOrNull;
    if (row == null) return err(FailureCode.notFound, 'Sticky note not found');
    if (row['status'] != 'pending') {
      return err(FailureCode.conflict, 'Sticky note is not pending');
    }
    final expires = row['proposal_expires_at'];
    if (expires is String && !now.isBefore(DateTime.parse(expires))) {
      await tx.execute(
        "UPDATE sticky_notes SET status='expired', revision=revision+1, "
        'decided_at=?, updated_at=? WHERE id=?',
        [now.toIso8601String(), now.toIso8601String(), noteId],
      );
      await _audit(
        tx,
        at: now,
        actorId: ownerAccountId,
        action: 'sticky.expire',
        targetId: noteId,
        meta: <String, Object?>{
          'owner': ownerAccountId,
          'ai': aiAccountId,
          'kind': row['kind'],
        },
      );
      return err(FailureCode.conflict, 'Sticky candidate expired');
    }
    if (decision == 'approve') {
      // Board reads are bounded at 100. Enforce the same bound in this write
      // transaction, so a 101st confirmed item can never silently become
      // invisible after the client fetches its bounded board.
      final confirmedRows = await tx.query(
        "SELECT COUNT(*) AS count FROM sticky_notes WHERE owner_account_id=? "
        "AND ai_account_id=? AND status='confirmed'",
        [ownerAccountId, aiAccountId],
      );
      if (confirmedRows.single['count']! as int >= maxConfirmedNotes) {
        return err(FailureCode.conflict, 'Sticky board is full');
      }
      final board = await _bumpBoardInTx(tx, ownerAccountId, aiAccountId, now);
      await tx.execute(
        "UPDATE sticky_notes SET status='confirmed', revision=revision+1, "
        'board_revision=?, decided_at=?, updated_at=? WHERE id=?',
        [board, now.toIso8601String(), now.toIso8601String(), noteId],
      );
      await _audit(
        tx,
        at: now,
        actorId: ownerAccountId,
        action: 'sticky.approve',
        targetId: noteId,
        meta: <String, Object?>{
          'owner': ownerAccountId,
          'ai': aiAccountId,
          'kind': row['kind'],
          'revision': (row['revision']! as int) + 1,
        },
      );
    } else {
      await tx.execute(
        "UPDATE sticky_notes SET status='rejected', revision=revision+1, "
        'decided_at=?, updated_at=? WHERE id=?',
        [now.toIso8601String(), now.toIso8601String(), noteId],
      );
      await _audit(
        tx,
        at: now,
        actorId: ownerAccountId,
        action: 'sticky.reject',
        targetId: noteId,
        meta: <String, Object?>{
          'owner': ownerAccountId,
          'ai': aiAccountId,
          'kind': row['kind'],
          'revision': (row['revision']! as int) + 1,
        },
      );
    }
    final board = await _boardRevisionInTx(tx, ownerAccountId, aiAccountId);
    final updated = (await tx.query('SELECT * FROM sticky_notes WHERE id=?', [
      noteId,
    ])).single;
    final note = _render(updated, board);
    if (note.isErr) return Err(note.failureOrNull!);
    return Ok(<String, Object?>{'note': note.value, 'boardRevision': board});
  }

  /// PATCH 到期：dueAt/offset 必须同时存在或同时为 null；仅 confirmed。
  Future<Result<Map<String, Object?>>> patchDue({
    required String ownerAccountId,
    required String aiAccountId,
    required String noteId,
    required int expectedRevision,
    required String? dueAt,
    required int? utcOffsetMinutes,
  }) async {
    if (!_validId(ownerAccountId) ||
        !_validId(aiAccountId, kind: 'ai') ||
        !_validId(noteId) ||
        expectedRevision < 1) {
      return err(FailureCode.invalidArgument, 'Invalid sticky due input');
    }
    if ((dueAt == null) != (utcOffsetMinutes == null)) {
      return err(
        FailureCode.invalidArgument,
        'dueAt and utcOffsetMinutes must be both set or both null',
      );
    }
    String? normalizedDue;
    if (dueAt != null) {
      final parsed = DateTime.tryParse(dueAt);
      if (parsed == null ||
          !parsed.isUtc ||
          utcOffsetMinutes! < minUtcOffsetMinutes ||
          utcOffsetMinutes > maxUtcOffsetMinutes) {
        return err(FailureCode.invalidArgument, 'Invalid sticky due');
      }
      normalizedDue = parsed.toUtc().toIso8601String();
    }
    return _database.transaction((tx) async {
      if (!await _ensureOwned(tx, ownerAccountId, aiAccountId)) {
        return err(FailureCode.notFound, 'AI not found');
      }
      final row = (await tx.query(
        'SELECT * FROM sticky_notes WHERE id=? AND owner_account_id=? '
        'AND ai_account_id=?',
        [noteId, ownerAccountId, aiAccountId],
      )).firstOrNull;
      if (row == null) {
        return err(FailureCode.notFound, 'Sticky note not found');
      }
      if (row['status'] != 'confirmed') {
        return err(FailureCode.conflict, 'Sticky note is not confirmed');
      }
      if (row['revision'] != expectedRevision) {
        return err(FailureCode.conflict, 'Sticky revision changed');
      }
      final now = clock.now().toUtc();
      final board = await _bumpBoardInTx(tx, ownerAccountId, aiAccountId, now);
      await tx.execute(
        'UPDATE sticky_notes SET due_at=?, utc_offset_minutes=?, '
        'reminder_delivered_at=NULL, revision=revision+1, board_revision=?, '
        'updated_at=? WHERE id=?',
        [normalizedDue, utcOffsetMinutes, board, now.toIso8601String(), noteId],
      );
      await _audit(
        tx,
        at: now,
        actorId: ownerAccountId,
        action: 'sticky.updateDue',
        targetId: noteId,
        meta: <String, Object?>{
          'owner': ownerAccountId,
          'ai': aiAccountId,
          'kind': row['kind'],
          'revision': expectedRevision + 1,
        },
      );
      final updated = (await tx.query('SELECT * FROM sticky_notes WHERE id=?', [
        noteId,
      ])).single;
      final note = _render(updated, board);
      if (note.isErr) return Err(note.failureOrNull!);
      return Ok(<String, Object?>{'note': note.value, 'boardRevision': board});
    });
  }

  /// 一键清空：operation 重放优先于 CAS；未知 operation 才能执行。
  Future<Result<Map<String, Object?>>> clearAll({
    required String ownerAccountId,
    required String aiAccountId,
    required int expectedBoardRevision,
    required String clientOperationId,
  }) async {
    if (!_validId(ownerAccountId) ||
        !_validId(aiAccountId, kind: 'ai') ||
        expectedBoardRevision < 0 ||
        !_operationIdPattern.hasMatch(clientOperationId)) {
      return err(FailureCode.invalidArgument, 'Invalid sticky clear input');
    }
    return _database.transaction((tx) async {
      if (!await _ensureOwned(tx, ownerAccountId, aiAccountId)) {
        return err(FailureCode.notFound, 'AI not found');
      }
      final previous = await tx.query(
        'SELECT response_json FROM sticky_note_operations '
        'WHERE owner_account_id=? AND ai_account_id=? '
        'AND client_operation_id=?',
        [ownerAccountId, aiAccountId, clientOperationId],
      );
      if (previous.isNotEmpty) {
        final decoded = jsonDecode(previous.single['response_json']! as String);
        if (decoded is! Map) {
          return err(FailureCode.internal, 'Stored clear result is corrupt');
        }
        return Ok(decoded.cast<String, Object?>());
      }
      final current = await _boardRevisionInTx(tx, ownerAccountId, aiAccountId);
      if (current != expectedBoardRevision) {
        return err(FailureCode.conflict, 'Sticky board revision changed');
      }
      final active = await tx.query(
        "SELECT id FROM sticky_notes WHERE owner_account_id=? "
        "AND ai_account_id=? AND status IN ('pending','confirmed')",
        [ownerAccountId, aiAccountId],
      );
      final now = clock.now().toUtc();
      final next = current + 1;
      if (active.isNotEmpty) {
        await tx.execute(
          "UPDATE sticky_notes SET status='cleared', revision=revision+1, "
          'board_revision=?, decided_at=?, updated_at=? '
          "WHERE owner_account_id=? AND ai_account_id=? "
          "AND status IN ('pending','confirmed')",
          [
            next,
            now.toIso8601String(),
            now.toIso8601String(),
            ownerAccountId,
            aiAccountId,
          ],
        );
      }
      await _setBoardInTx(tx, ownerAccountId, aiAccountId, next, now);
      final response = <String, Object?>{
        'clearedCount': active.length,
        'boardRevision': next,
        'applied': true,
      };
      await tx.execute(
        'INSERT INTO sticky_note_operations '
        '(owner_account_id,ai_account_id,client_operation_id,'
        'expected_board_revision,response_json,created_at) '
        'VALUES(?,?,?,?,?,?)',
        [
          ownerAccountId,
          aiAccountId,
          clientOperationId,
          expectedBoardRevision,
          jsonEncode(response),
          now.toIso8601String(),
        ],
      );
      await _audit(
        tx,
        at: now,
        actorId: ownerAccountId,
        action: 'sticky.clear',
        targetId: aiAccountId,
        targetKind: 'sticky_board',
        meta: <String, Object?>{
          'owner': ownerAccountId,
          'ai': aiAccountId,
          'count': active.length,
          'revision': next,
        },
      );
      return Ok(response);
    });
  }

  /// 升级为 FR-53 候选约定（两阶段、可重试幂等）。
  Future<Result<Map<String, Object?>>> upgrade({
    required String ownerAccountId,
    required String aiAccountId,
    required String noteId,
    required int expectedRevision,
  }) async {
    if (!_validId(ownerAccountId) ||
        !_validId(aiAccountId, kind: 'ai') ||
        !_validId(noteId) ||
        expectedRevision < 1) {
      return err(FailureCode.invalidArgument, 'Invalid sticky upgrade input');
    }
    final factory = createCommitmentCandidate;
    if (factory == null) {
      return err(FailureCode.unavailable, 'Commitment service unavailable');
    }
    late StickyCommitmentRequest request;
    final first = await _database.transaction((tx) async {
      if (!await _ensureOwned(tx, ownerAccountId, aiAccountId)) {
        return err(FailureCode.notFound, 'AI not found');
      }
      final row = (await tx.query(
        'SELECT * FROM sticky_notes WHERE id=? AND owner_account_id=? '
        'AND ai_account_id=?',
        [noteId, ownerAccountId, aiAccountId],
      )).firstOrNull;
      if (row == null) {
        return err(FailureCode.notFound, 'Sticky note not found');
      }
      if (row['status'] != 'confirmed' || row['due_at'] == null) {
        return err(
          FailureCode.conflict,
          'Only a confirmed sticky with dueAt can be upgraded',
        );
      }
      if (row['revision'] != expectedRevision) {
        return err(FailureCode.conflict, 'Sticky revision changed');
      }
      final text = _cipher.decrypt(
        row['text']! as String,
        aad: _aad(ownerAccountId, aiAccountId, noteId, field: 'text'),
      );
      if (text.isErr) return Err(text.failureOrNull!);
      String? quote;
      if (row['quote'] != null) {
        final decoded = _cipher.decrypt(
          row['quote']! as String,
          aad: _aad(ownerAccountId, aiAccountId, noteId, field: 'quote'),
        );
        if (decoded.isErr) return Err(decoded.failureOrNull!);
        quote = decoded.value;
      }
      final sourceIds = _decodeSourceIds(row['source_message_ids']! as String);
      if (sourceIds == null) {
        return err(FailureCode.internal, 'Stored sticky source is corrupt');
      }
      request = StickyCommitmentRequest(
        ownerAccountId: ownerAccountId,
        aiAccountId: aiAccountId,
        title: text.value,
        startsAt: row['due_at']! as String,
        utcOffsetMinutes: row['utc_offset_minutes']! as int,
        quote: quote,
        sourceMessageIds: sourceIds,
        dedupeKey: 'sticky:$noteId',
      );
      return Ok(null);
    });
    if (first.isErr) return Err(first.failureOrNull!);

    // Phase 1: commit the FR-53 candidate in its own transaction. It remains a
    // candidate and still needs the existing inbox approval.
    final created = await factory(request);
    if (created.isErr) return Err(created.failureOrNull!);
    final candidate = created.value;
    final commitmentId = candidate['id'];
    if (commitmentId is! String || !_validId(commitmentId)) {
      return err(FailureCode.internal, 'Commitment candidate is invalid');
    }
    // Factory maps are validated too, but are only a phase1 hint: another
    // device can change the real row before phase2. The same-tx fresh read
    // below is authoritative for the link decision.
    final phase1Valid = _validateUpgradeCandidate(
      candidate,
      request,
      clock.now().toUtc(),
    );
    if (phase1Valid.isErr) return Err(phase1Valid.failureOrNull!);
    final reader = readCommitmentCandidate;
    if (reader == null) {
      return err(
        FailureCode.unavailable,
        'Commitment candidate reader unavailable',
      );
    }

    // Phase 2: after the candidate exists, mark the sticky upgraded. If the
    // process dies here, a retry hits the `sticky:<noteId>` dedupe above and
    // then completes this same transition without a second candidate.
    return _database.transaction((tx) async {
      if (!await _ensureOwned(tx, ownerAccountId, aiAccountId)) {
        return err(FailureCode.notFound, 'AI not found');
      }
      final row = (await tx.query(
        'SELECT * FROM sticky_notes WHERE id=? AND owner_account_id=? '
        'AND ai_account_id=?',
        [noteId, ownerAccountId, aiAccountId],
      )).firstOrNull;
      if (row == null) {
        return err(FailureCode.notFound, 'Sticky note not found');
      }
      if (row['status'] != 'confirmed' ||
          row['revision'] != expectedRevision ||
          row['due_at'] != request.startsAt ||
          row['utc_offset_minutes'] != request.utcOffsetMinutes) {
        return err(FailureCode.conflict, 'Sticky state changed during upgrade');
      }
      // Authoritative phase2 read in this same SQLite transaction. Do not query
      // or decrypt companion tables here; M06 supplies the existing wire view
      // through the host-wired reader port.
      final freshResult = await reader(
        tx,
        ownerAccountId: ownerAccountId,
        aiAccountId: aiAccountId,
        commitmentId: commitmentId,
      );
      if (freshResult.isErr) {
        final failure = freshResult.failureOrNull!;
        if (failure.code == FailureCode.notFound) {
          return err(
            FailureCode.conflict,
            'Commitment candidate changed during upgrade',
          );
        }
        return Err(failure);
      }
      final freshCandidate = freshResult.value;
      if (freshCandidate['id'] != commitmentId) {
        return err(
          FailureCode.conflict,
          'Commitment candidate identity changed',
        );
      }
      final now = clock.now().toUtc();
      final freshValid = _validateUpgradeCandidate(
        freshCandidate,
        request,
        now,
      );
      if (freshValid.isErr) return Err(freshValid.failureOrNull!);
      final board = await _bumpBoardInTx(tx, ownerAccountId, aiAccountId, now);
      await tx.execute(
        "UPDATE sticky_notes SET status='upgraded', revision=revision+1, "
        'board_revision=?, upgraded_commitment_id=?, decided_at=?, '
        'updated_at=? WHERE id=?',
        [
          board,
          commitmentId,
          now.toIso8601String(),
          now.toIso8601String(),
          noteId,
        ],
      );
      await _audit(
        tx,
        at: now,
        actorId: ownerAccountId,
        action: 'sticky.upgrade',
        targetId: noteId,
        meta: <String, Object?>{
          'owner': ownerAccountId,
          'ai': aiAccountId,
          'kind': row['kind'],
          'revision': expectedRevision + 1,
        },
      );
      final updated = (await tx.query('SELECT * FROM sticky_notes WHERE id=?', [
        noteId,
      ])).single;
      final note = _render(updated, board);
      if (note.isErr) return Err(note.failureOrNull!);
      return Ok(<String, Object?>{
        'note': note.value,
        'commitment': freshCandidate,
        'boardRevision': board,
      });
    });
  }

  /// 页面提醒位点：仅 confirmed、已到期、未 ack；按 dueAt 升序 ≤50。
  /// 这不是系统通知，也没有后台推送。
  Future<Result<Map<String, Object?>>> reminders({
    required String ownerAccountId,
    required String aiAccountId,
  }) async {
    if (!_validId(ownerAccountId) || !_validId(aiAccountId, kind: 'ai')) {
      return err(FailureCode.invalidArgument, 'Invalid sticky reminder input');
    }
    return _database.transaction((tx) async {
      if (!await _ensureOwned(tx, ownerAccountId, aiAccountId)) {
        return err(FailureCode.notFound, 'AI not found');
      }
      final now = clock.now().toUtc();
      final board = await _boardRevisionInTx(tx, ownerAccountId, aiAccountId);
      final rows = await tx.query(
        "SELECT * FROM sticky_notes WHERE owner_account_id=? "
        "AND ai_account_id=? AND status='confirmed' AND due_at IS NOT NULL "
        'AND due_at<=? AND reminder_delivered_at IS NULL '
        'ORDER BY due_at ASC, rowid ASC LIMIT ?',
        [ownerAccountId, aiAccountId, now.toIso8601String(), maxReminders],
      );
      final items = <Map<String, Object?>>[];
      for (final row in rows) {
        final rendered = _render(row, board);
        if (rendered.isErr) return Err(rendered.failureOrNull!);
        items.add(rendered.value);
      }
      return Ok(<String, Object?>{
        'items': List<Map<String, Object?>>.unmodifiable(items),
      });
    });
  }

  /// 页面提醒回执：只标记已展示，不删除提醒文本，也不递增 board。
  Future<Result<Map<String, Object?>>> acknowledgeReminder({
    required String ownerAccountId,
    required String aiAccountId,
    required String noteId,
    required int expectedRevision,
  }) async {
    if (!_validId(ownerAccountId) ||
        !_validId(aiAccountId, kind: 'ai') ||
        !_validId(noteId) ||
        expectedRevision < 1) {
      return err(FailureCode.invalidArgument, 'Invalid sticky ack input');
    }
    return _database.transaction((tx) async {
      if (!await _ensureOwned(tx, ownerAccountId, aiAccountId)) {
        return err(FailureCode.notFound, 'AI not found');
      }
      final row = (await tx.query(
        'SELECT * FROM sticky_notes WHERE id=? AND owner_account_id=? '
        'AND ai_account_id=?',
        [noteId, ownerAccountId, aiAccountId],
      )).firstOrNull;
      if (row == null) {
        return err(FailureCode.notFound, 'Sticky note not found');
      }
      if (row['status'] != 'confirmed') {
        return err(FailureCode.conflict, 'Sticky note is not confirmed');
      }
      if (row['revision'] != expectedRevision) {
        return err(FailureCode.conflict, 'Sticky revision changed');
      }
      final now = clock.now().toUtc();
      await tx.execute(
        'UPDATE sticky_notes SET reminder_delivered_at=?, revision=revision+1, '
        'updated_at=? WHERE id=?',
        [now.toIso8601String(), now.toIso8601String(), noteId],
      );
      await _audit(
        tx,
        at: now,
        actorId: ownerAccountId,
        action: 'sticky.reminderAck',
        targetId: noteId,
        meta: <String, Object?>{
          'owner': ownerAccountId,
          'ai': aiAccountId,
          'kind': row['kind'],
          'revision': expectedRevision + 1,
        },
      );
      final board = await _boardRevisionInTx(tx, ownerAccountId, aiAccountId);
      final updated = (await tx.query('SELECT * FROM sticky_notes WHERE id=?', [
        noteId,
      ])).single;
      final note = _render(updated, board);
      if (note.isErr) return Err(note.failureOrNull!);
      return Ok(<String, Object?>{'note': note.value, 'boardRevision': board});
    });
  }

  /// 收件箱 list 前调用：把到期候选转 expired 并留一次审计。
  @override
  Future<void> expireCandidatesInTransaction(
    Tx tx, {
    required String ownerAccountId,
    required String aiAccountId,
    required DateTime now,
  }) async {
    final rows = await tx.query(
      "SELECT id,kind,revision FROM sticky_notes WHERE owner_account_id=? "
      "AND ai_account_id=? AND status='pending' "
      'AND proposal_expires_at IS NOT NULL AND proposal_expires_at<=?',
      [ownerAccountId, aiAccountId, now.toIso8601String()],
    );
    for (final row in rows) {
      final id = row['id']! as String;
      await tx.execute(
        "UPDATE sticky_notes SET status='expired', revision=revision+1, "
        'decided_at=?, updated_at=? WHERE id=?',
        [now.toIso8601String(), now.toIso8601String(), id],
      );
      await _audit(
        tx,
        at: now,
        actorId: ownerAccountId,
        action: 'sticky.expire',
        targetId: id,
        meta: <String, Object?>{
          'owner': ownerAccountId,
          'ai': aiAccountId,
          'kind': row['kind'],
          'revision': (row['revision']! as int) + 1,
        },
      );
    }
  }

  /// FR-56 收件箱读取 pending 候选（调用前先过期）。返回完整 note JSON。
  @override
  Future<Result<List<Map<String, Object?>>>> pendingForInboxInTransaction(
    Tx tx, {
    required String ownerAccountId,
    required String aiAccountId,
  }) async {
    final board = await _boardRevisionInTx(tx, ownerAccountId, aiAccountId);
    final rows = await tx.query(
      "SELECT * FROM sticky_notes WHERE owner_account_id=? "
      "AND ai_account_id=? AND status='pending' ORDER BY created_at, rowid",
      [ownerAccountId, aiAccountId],
    );
    final items = <Map<String, Object?>>[];
    for (final row in rows) {
      final rendered = _render(row, board);
      if (rendered.isErr) return Err(rendered.failureOrNull!);
      items.add(rendered.value);
    }
    return Ok(List<Map<String, Object?>>.unmodifiable(items));
  }

  Result<void> _validateUpgradeCandidate(
    Map<String, Object?> candidate,
    StickyCommitmentRequest request,
    DateTime now,
  ) {
    if (candidate['status'] != 'candidate' ||
        candidate['title'] != request.title ||
        candidate['startsAt'] != request.startsAt ||
        candidate['utcOffsetMinutes'] != request.utcOffsetMinutes) {
      return err(
        FailureCode.conflict,
        'Commitment candidate does not match the sticky note',
      );
    }
    final expiryValue = candidate['candidateExpiresAt'];
    final candidateExpiry = expiryValue is String
        ? DateTime.tryParse(expiryValue)
        : null;
    // Deduped rows can be past their proposal TTL without being lazily
    // transitioned. Missing/malformed expiry or expiry at/before now cannot
    // back an upgraded sticky.
    if (candidateExpiry == null ||
        !candidateExpiry.isUtc ||
        !now.isBefore(candidateExpiry)) {
      return err(
        FailureCode.conflict,
        'Commitment candidate is expired or has an invalid expiry',
      );
    }
    return const Ok<void>(null);
  }

  Future<bool> _ensureOwned(
    Tx tx,
    String ownerAccountId,
    String aiAccountId,
  ) async {
    if (!_validId(ownerAccountId) || !_validId(aiAccountId, kind: 'ai')) {
      return false;
    }
    final rows = await tx.query(
      '''
SELECT a.id FROM account a
JOIN ai_operator o ON o.ai_id=a.id
JOIN account h ON h.id=o.operator_id AND h.kind='human' AND h.disabled=0
WHERE a.id=? AND a.kind='ai' AND a.disabled=0 AND o.operator_id=?
''',
      [aiAccountId, ownerAccountId],
    );
    return rows.length == 1;
  }

  Future<int> _boardRevisionInTx(
    Tx tx,
    String ownerAccountId,
    String aiAccountId,
  ) async {
    final rows = await tx.query(
      'SELECT revision FROM sticky_note_boards '
      'WHERE owner_account_id=? AND ai_account_id=?',
      [ownerAccountId, aiAccountId],
    );
    return rows.isEmpty ? 0 : rows.single['revision']! as int;
  }

  Future<int> _bumpBoardInTx(
    Tx tx,
    String ownerAccountId,
    String aiAccountId,
    DateTime now,
  ) async {
    final current = await _boardRevisionInTx(tx, ownerAccountId, aiAccountId);
    final next = current + 1;
    await _setBoardInTx(tx, ownerAccountId, aiAccountId, next, now);
    return next;
  }

  Future<void> _setBoardInTx(
    Tx tx,
    String ownerAccountId,
    String aiAccountId,
    int revision,
    DateTime now,
  ) async {
    final changed = await tx.execute(
      'UPDATE sticky_note_boards SET revision=?, updated_at=? '
      'WHERE owner_account_id=? AND ai_account_id=?',
      [revision, now.toIso8601String(), ownerAccountId, aiAccountId],
    );
    if (changed == 0) {
      await tx.execute(
        'INSERT INTO sticky_note_boards '
        '(owner_account_id,ai_account_id,revision,updated_at) VALUES(?,?,?,?)',
        [ownerAccountId, aiAccountId, revision, now.toIso8601String()],
      );
    }
  }

  Result<Map<String, Object?>> _render(
    Map<String, Object?> row,
    int boardRevision,
  ) {
    final id = row['id']! as String;
    final owner = row['owner_account_id']! as String;
    final ai = row['ai_account_id']! as String;
    final aad = _aad(owner, ai, id, field: 'text');
    final text = _cipher.decrypt(row['text']! as String, aad: aad);
    if (text.isErr) {
      return err(FailureCode.internal, 'Stored sticky note cannot be decoded');
    }
    String? quote;
    if (row['quote'] != null) {
      final decoded = _cipher.decrypt(
        row['quote']! as String,
        aad: _aad(owner, ai, id, field: 'quote'),
      );
      if (decoded.isErr) {
        return err(
          FailureCode.internal,
          'Stored sticky note cannot be decoded',
        );
      }
      quote = decoded.value;
    }
    final sourceIds = _decodeSourceIds(row['source_message_ids']! as String);
    if (sourceIds == null) {
      return err(FailureCode.internal, 'Stored sticky source is corrupt');
    }
    return Ok(<String, Object?>{
      'id': id,
      'aiAccountId': ai,
      'conversationId': row['conversation_id'],
      'kind': row['kind'],
      'text': text.value,
      'quote': quote,
      'sourceMessageIds': sourceIds,
      'status': row['status'],
      'revision': row['revision'],
      'boardRevision': boardRevision,
      'dueAt': row['due_at'],
      'utcOffsetMinutes': row['utc_offset_minutes'],
      'createdAt': row['created_at'],
      'updatedAt': row['updated_at'],
      'decidedAt': row['decided_at'],
      'proposalExpiresAt': row['proposal_expires_at'],
      'upgradedCommitmentId': row['upgraded_commitment_id'],
      'reminderDeliveredAt': row['reminder_delivered_at'],
    });
  }

  String _aad(
    String owner,
    String ai,
    String noteId, {
    required String field,
  }) => 'sticky_notes:$field:$owner:$ai:$noteId';

  List<String>? _decodeSourceIds(String raw) {
    try {
      final value = jsonDecode(raw);
      if (value is! List ||
          value.isEmpty ||
          value.length > maxSourceMessages ||
          value.any((id) => id is! String || !_validId(id))) {
        return null;
      }
      return List<String>.unmodifiable(value.cast<String>());
    } on FormatException {
      return null;
    }
  }

  Future<void> _audit(
    Tx tx, {
    required DateTime at,
    required String actorId,
    required String action,
    required String targetId,
    String targetKind = 'sticky_note',
    Map<String, Object?> meta = const <String, Object?>{},
  }) async {
    final write = _writeAudit;
    if (write == null) return;
    await write(
      tx,
      AuditEntry(
        at: at,
        actorId: actorId,
        action: action,
        targetKind: targetKind,
        targetId: targetId,
        meta: meta,
      ),
    );
  }

  static bool _validId(String raw, {String kind = 'id'}) {
    try {
      validateId(raw, kind: kind);
      return true;
    } on FormatException {
      return false;
    }
  }

  static bool _hasControlCharacters(String value) =>
      RegExp(r'[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]').hasMatch(value);

  static bool _startsWithQuestion(String remainder) {
    for (final marker in const <String>[
      '吗',
      '么',
      '呢',
      '？',
      '?',
      '是',
      '什么',
      '啥',
      '怎么',
      '如何',
    ]) {
      if (remainder.startsWith(marker)) return true;
    }
    return false;
  }

  static bool _hasExplicitMarkerPrefix(String raw) {
    final text = raw.trimLeft();
    for (final label in const <String>['待办', '记得', '别忘了', '链接', '想法']) {
      if (text.startsWith(label)) return true;
    }
    return false;
  }
}
