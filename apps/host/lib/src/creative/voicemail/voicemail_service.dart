/// CR-11 异步语音信箱宿主权威服务。
///
/// 留言只能属于当前人类 owner 与其名下未停用 AI；跨 owner 一律按不存在回答。
/// `audioRef` 通过注入端口确认是 owner 已上传的附件，服务不读取或复制音频本体。
/// 转写正文与摘要以 [ColumnCipher] 加密，AAD 绑定 owner+messageId+字段。
///
/// [VoicemailTranscriber] 默认不装配：留言保持 `pending` 并说明未配置；厂商抛错
/// 或返回无效文本则标为 `failed`。两种详情都保留 audioRef 与 playable=true，
/// 绝不生成伪造转写。真实厂商、系统通知和未接来电入口不在本片装配。
library;

import 'dart:convert';
import 'dart:math';

import 'package:jingyu_core/jingyu_core.dart';

import '../../audit/audit_log.dart';
import '../../storage/cipher.dart';
import '../../storage/database.dart';
import '../creative_time.dart';

/// 校验附件确实属于 owner 的端口，避免 voicemail 依赖或修改既有附件服务。
/// 校验在留言事务内执行：实现必须使用传入的 [Tx] 查询，不能再调用外层
/// Database（SqliteDatabase 会拒绝事务 Zone 内的外层查询）。
typedef VoicemailAttachmentExists =
    Future<bool> Function(
      Tx tx, {
      required String ownerAccountId,
      required String attachmentId,
    });

/// 一次真实转写调用的输出；两个字段都必须有非空文本才会标记为 `ok`。
final class VoicemailTranscription {
  const VoicemailTranscription({
    required this.transcript,
    required this.summary,
  });

  final String transcript;
  final String summary;
}

/// AI 转写与要点摘要端口。生产厂商适配器由后续装配注入。
abstract interface class VoicemailTranscriber {
  Future<VoicemailTranscription> transcribe({required String audioRef});
}

/// 语音留言持久化、归属校验、转写降级与 AI 主动留言闸门。
final class VoicemailService {
  VoicemailService({
    required Database database,
    required ColumnCipher cipher,
    required VoicemailAttachmentExists attachmentExists,
    VoicemailTranscriber? transcriber,
    this.clock = const SystemClock(),
    this.aiDailyLimit = 1,
    String Function()? newId,
    Future<void> Function(Tx tx, AuditEntry entry)? writeAudit,
  }) : assert(aiDailyLimit >= 0),
       _database = database,
       _cipher = cipher,
       _attachmentExists = attachmentExists,
       _transcriber = transcriber,
       _newId = newId ?? _randomId,
       _writeAudit = writeAudit;

  final Database _database;
  final ColumnCipher _cipher;
  final VoicemailAttachmentExists _attachmentExists;
  final VoicemailTranscriber? _transcriber;
  final Clock clock;

  /// 每个 owner+AI 在每个显式时区自然日允许的 AI 主动留言数；0 表示禁用。
  final int aiDailyLimit;
  final String Function() _newId;
  final Future<void> Function(Tx tx, AuditEntry entry)? _writeAudit;

  static const int minUtcOffsetMinutes = -720;
  static const int maxUtcOffsetMinutes = 840;
  static const int maxTranscriptLength = 20000;
  static const int maxSummaryLength = 1000;
  static const int maxListLimit = 100;

  static String _randomId() {
    final random = Random.secure();
    return base64UrlEncode(List<int>.generate(24, (_) => random.nextInt(256)));
  }

  static bool _validId(String raw) {
    try {
      validateId(raw);
      return true;
    } on FormatException {
      return false;
    }
  }

  /// owner 主动给自己的 AI 登记一条已上传语音；direction 只能由服务端确定。
  Future<Result<Map<String, Object?>>> leaveFromOwner({
    required String ownerAccountId,
    required String aiAccountId,
    required String audioRef,
    required int durationMs,
    required int utcOffsetMinutes,
  }) => _leave(
    ownerAccountId: ownerAccountId,
    aiAccountId: aiAccountId,
    audioRef: audioRef,
    durationMs: durationMs,
    utcOffsetMinutes: utcOffsetMinutes,
    direction: 'ownerToAi',
  );

  /// AI 可信内部留言入口，不对 HTTP 开放。
  ///
  /// 归属/active 校验、显式静默窗、自然日上限都在写库前执行。日期与本地墙钟
  /// 只由服务端 [clock] 和 [utcOffsetMinutes] 推导；[quietWindow] 支持跨夜，
  /// 起止相同沿用 shared creative 语义表示无静默窗。
  Future<Result<Map<String, Object?>>> leaveFromAi({
    required String ownerAccountId,
    required String aiAccountId,
    required String audioRef,
    required int durationMs,
    required int utcOffsetMinutes,
    required SilentWindow quietWindow,
  }) => _leave(
    ownerAccountId: ownerAccountId,
    aiAccountId: aiAccountId,
    audioRef: audioRef,
    durationMs: durationMs,
    utcOffsetMinutes: utcOffsetMinutes,
    direction: 'aiToOwner',
    quietWindow: quietWindow,
  );

  Future<Result<Map<String, Object?>>> _leave({
    required String ownerAccountId,
    required String aiAccountId,
    required String audioRef,
    required int durationMs,
    required int utcOffsetMinutes,
    required String direction,
    SilentWindow? quietWindow,
  }) async {
    if (!_validId(ownerAccountId) ||
        !_validId(aiAccountId) ||
        !_validId(audioRef) ||
        durationMs <= 0 ||
        utcOffsetMinutes < minUtcOffsetMinutes ||
        utcOffsetMinutes > maxUtcOffsetMinutes) {
      return err(FailureCode.invalidArgument, 'Invalid voicemail');
    }
    late final String id;
    final now = clock.now().toUtc();
    final createdAt = now.toIso8601String();
    final localWall = now.add(Duration(minutes: utcOffsetMinutes));
    final localDay = dayKey(localWall);
    final isAi = direction == 'aiToOwner';
    final initialError = _transcriber == null
        ? 'Transcriber not configured'
        : null;

    final inserted = await _database.transaction<Result<void>>((tx) async {
      if (!await _ensureOwned(tx, ownerAccountId, aiAccountId)) {
        return err<void>(FailureCode.notFound, 'AI not found');
      }
      if (isAi) {
        final window = quietWindow;
        if (window == null) {
          return err<void>(
            FailureCode.invalidArgument,
            'AI quiet window is required',
          );
        }
        if (window.containsWall(localWall)) {
          return err<void>(FailureCode.conflict, 'AI quiet window');
        }
        final countRows = await tx.query(
          '''
SELECT COUNT(*) AS count FROM voicemail_messages
WHERE owner_account_id=? AND ai_account_id=? AND direction='aiToOwner'
  AND day_key=?
''',
          [ownerAccountId, aiAccountId, localDay],
        );
        if ((countRows.single['count']! as int) >= aiDailyLimit) {
          return err<void>(FailureCode.conflict, 'AI daily voicemail limit');
        }
      }
      final bool attachmentExists;
      try {
        attachmentExists = await _attachmentExists(
          tx,
          ownerAccountId: ownerAccountId,
          attachmentId: audioRef,
        );
      } catch (_) {
        return err<void>(
          FailureCode.unavailable,
          'Attachment verification unavailable',
        );
      }
      if (!attachmentExists) {
        return err<void>(
          FailureCode.invalidArgument,
          'Audio attachment not found',
        );
      }
      // 所有 AI/归属/附件闸门通过后才分配 id；被拒绝的尝试不消耗序号。
      try {
        id = validateId(_newId(), kind: 'voicemail');
      } on FormatException {
        return err<void>(FailureCode.invalidArgument, 'Invalid voicemail id');
      }
      await tx.execute(
        '''
INSERT INTO voicemail_messages(
  id,owner_account_id,ai_account_id,direction,audio_ref,duration_ms,
  utc_offset_minutes,day_key,transcript,summary,transcript_status,
  transcript_error,created_at,listened_at
) VALUES(?,?,?,?,?,?,?,?,NULL,NULL,?,?,?,NULL)
''',
        [
          id,
          ownerAccountId,
          aiAccountId,
          direction,
          audioRef,
          durationMs,
          utcOffsetMinutes,
          localDay,
          'pending',
          initialError,
          createdAt,
        ],
      );
      await _audit(
        tx,
        at: now,
        actorId: isAi ? aiAccountId : ownerAccountId,
        action: isAi ? 'voicemail.leaveFromAi' : 'voicemail.leaveFromOwner',
        messageId: id,
      );
      return const Ok<void>(null);
    });
    if (inserted.isErr) return Err(inserted.failureOrNull!);

    final transcriber = _transcriber;
    if (transcriber == null) return _load(ownerAccountId, id);
    late final VoicemailTranscription transcription;
    try {
      transcription = await transcriber.transcribe(audioRef: audioRef);
    } catch (_) {
      return _transcriptionFailed(ownerAccountId, id);
    }
    if (transcription.transcript.trim().isEmpty ||
        transcription.summary.trim().isEmpty ||
        transcription.transcript.length > maxTranscriptLength ||
        transcription.summary.length > maxSummaryLength) {
      return _transcriptionFailed(ownerAccountId, id);
    }
    await _database.execute(
      '''
UPDATE voicemail_messages
SET transcript=?,summary=?,transcript_status='ok',transcript_error=NULL
WHERE id=? AND owner_account_id=?
''',
      [
        _cipher.encrypt(
          transcription.transcript,
          aad: _aad(ownerAccountId, id, 'transcript'),
        ),
        _cipher.encrypt(
          transcription.summary,
          aad: _aad(ownerAccountId, id, 'summary'),
        ),
        id,
        ownerAccountId,
      ],
    );
    return _load(ownerAccountId, id);
  }

  Future<Result<Map<String, Object?>>> _transcriptionFailed(
    String ownerAccountId,
    String messageId,
  ) async {
    await _database.execute(
      '''
UPDATE voicemail_messages
SET transcript=NULL,summary=NULL,transcript_status='failed',
    transcript_error='Transcriber failed'
WHERE id=? AND owner_account_id=?
''',
      [messageId, ownerAccountId],
    );
    return _load(ownerAccountId, messageId);
  }

  /// 当前 owner 在某个自有、未停用 AI 下的最近留言（最多 100 条）。
  Future<Result<List<Map<String, Object?>>>> list({
    required String ownerAccountId,
    required String aiAccountId,
  }) async {
    if (!_validId(ownerAccountId) || !_validId(aiAccountId)) {
      return err(FailureCode.invalidArgument, 'Invalid voicemail list');
    }
    return _database.transaction((tx) async {
      if (!await _ensureOwned(tx, ownerAccountId, aiAccountId)) {
        return err<List<Map<String, Object?>>>(
          FailureCode.notFound,
          'AI not found',
        );
      }
      final rows = await tx.query(
        '''
SELECT v.*,
  CASE WHEN att.id IS NOT NULL AND att.kind='voice' AND att.mime LIKE 'audio/%'
    THEN 1 ELSE 0 END AS attachment_playable
FROM voicemail_messages v
LEFT JOIN attachments att ON att.id=v.audio_ref
WHERE v.owner_account_id=? AND v.ai_account_id=?
ORDER BY v.created_at DESC,v.rowid DESC LIMIT ?
''',
        [ownerAccountId, aiAccountId, maxListLimit],
      );
      final items = <Map<String, Object?>>[];
      for (final row in rows) {
        final view = _view(row);
        if (view.isErr) return Err(view.failureOrNull!);
        items.add(view.value);
      }
      return Ok<List<Map<String, Object?>>>(
        List<Map<String, Object?>>.unmodifiable(items),
      );
    });
  }

  /// 仅本人可读；owner 只有在接收方（direction=aiToOwner）时首次打开才记录
  /// listenedAt，自己发出的 ownerToAi 留言由 AI 接收方经 [readForAi] 记录。
  /// 不论 pending/ok/failed 都返回 audioRef 与 playable，不让转写阻塞播放。
  Future<Result<Map<String, Object?>>> get({
    required String ownerAccountId,
    required String messageId,
  }) async {
    if (!_validId(ownerAccountId) || !_validId(messageId)) {
      return err(FailureCode.invalidArgument, 'Invalid voicemail id');
    }
    return _database.transaction((tx) async {
      final row = await _ownedRow(tx, ownerAccountId, messageId);
      if (row == null) {
        return err<Map<String, Object?>>(FailureCode.notFound, 'Not found');
      }
      var effective = row;
      if (row['listened_at'] == null && row['direction'] == 'aiToOwner') {
        final listenedAt = clock.now().toUtc().toIso8601String();
        await tx.execute(
          '''
UPDATE voicemail_messages SET listened_at=?
WHERE id=? AND owner_account_id=? AND listened_at IS NULL
''',
          [listenedAt, messageId, ownerAccountId],
        );
        effective = <String, Object?>{...row, 'listened_at': listenedAt};
      }
      return _view(effective);
    });
  }

  /// AI 接收方的可信内部读取（不开放 HTTP）：只能读取发给自己的 ownerToAi
  /// 留言，首次读取记录 listenedAt，重复读取保留首次时间。
  Future<Result<Map<String, Object?>>> readForAi({
    required String aiAccountId,
    required String messageId,
  }) async {
    if (!_validId(aiAccountId) || !_validId(messageId)) {
      return err(FailureCode.invalidArgument, 'Invalid voicemail id');
    }
    return _database.transaction((tx) async {
      final rows = await tx.query(
        '''
SELECT v.*,
  CASE WHEN att.id IS NOT NULL AND att.kind='voice' AND att.mime LIKE 'audio/%'
    THEN 1 ELSE 0 END AS attachment_playable
FROM voicemail_messages v
LEFT JOIN attachments att ON att.id=v.audio_ref
JOIN account h ON h.id=v.owner_account_id
  AND h.kind='human' AND h.disabled=0
JOIN account a ON a.id=v.ai_account_id
  AND a.kind='ai' AND a.disabled=0
JOIN ai_operator o ON o.ai_id=v.ai_account_id
  AND o.operator_id=v.owner_account_id
WHERE v.id=? AND v.ai_account_id=? AND v.direction='ownerToAi'
''',
        [messageId, aiAccountId],
      );
      if (rows.isEmpty) {
        return err<Map<String, Object?>>(FailureCode.notFound, 'Not found');
      }
      var row = rows.single;
      if (row['listened_at'] == null) {
        final listenedAt = clock.now().toUtc().toIso8601String();
        await tx.execute(
          '''
UPDATE voicemail_messages SET listened_at=? WHERE id=? AND listened_at IS NULL
''',
          [listenedAt, messageId],
        );
        row = <String, Object?>{...row, 'listened_at': listenedAt};
      }
      return _view(row);
    });
  }

  Future<Result<Map<String, Object?>>> _load(
    String ownerAccountId,
    String messageId,
  ) => _database.transaction((tx) async {
    final row = await _ownedRow(tx, ownerAccountId, messageId);
    if (row == null) {
      return err<Map<String, Object?>>(FailureCode.notFound, 'Not found');
    }
    return _view(row);
  });

  Future<Map<String, Object?>?> _ownedRow(
    Tx tx,
    String ownerAccountId,
    String messageId,
  ) async {
    final rows = await tx.query(
      '''
SELECT v.*,
  CASE WHEN att.id IS NOT NULL AND att.kind='voice' AND att.mime LIKE 'audio/%'
    THEN 1 ELSE 0 END AS attachment_playable
FROM voicemail_messages v
LEFT JOIN attachments att ON att.id=v.audio_ref
JOIN account h ON h.id=v.owner_account_id
  AND h.kind='human' AND h.disabled=0
JOIN account a ON a.id=v.ai_account_id
  AND a.kind='ai' AND a.disabled=0
JOIN ai_operator o ON o.ai_id=v.ai_account_id
  AND o.operator_id=v.owner_account_id
WHERE v.id=? AND v.owner_account_id=?
''',
      [messageId, ownerAccountId],
    );
    return rows.isEmpty ? null : rows.single;
  }

  Future<bool> _ensureOwned(
    Tx tx,
    String ownerAccountId,
    String aiAccountId,
  ) async {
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

  Result<Map<String, Object?>> _view(Map<String, Object?> row) {
    final id = row['id']! as String;
    final owner = row['owner_account_id']! as String;
    String? transcript;
    if (row['transcript'] != null) {
      final decoded = _cipher.decrypt(
        row['transcript']! as String,
        aad: _aad(owner, id, 'transcript'),
      );
      if (decoded.isErr) {
        return err(FailureCode.internal, 'Stored voicemail cannot be decoded');
      }
      transcript = decoded.value;
    }
    String? summary;
    if (row['summary'] != null) {
      final decoded = _cipher.decrypt(
        row['summary']! as String,
        aad: _aad(owner, id, 'summary'),
      );
      if (decoded.isErr) {
        return err(FailureCode.internal, 'Stored voicemail cannot be decoded');
      }
      summary = decoded.value;
    }
    return Ok(<String, Object?>{
      'id': id,
      'aiAccountId': row['ai_account_id'],
      'direction': row['direction'],
      'audioRef': row['audio_ref'],
      'durationMs': row['duration_ms'],
      'utcOffsetMinutes': row['utc_offset_minutes'],
      'transcriptStatus': row['transcript_status'],
      'transcript': transcript,
      'summary': summary,
      'transcriptError': row['transcript_error'],
      'createdAt': row['created_at'],
      'listenedAt': row['listened_at'],
      // 附件被删除或并非可播放语音时如实降级；audioRef 始终保留便于排查。
      'playable': row['attachment_playable'] == 1,
    });
  }

  String _aad(String ownerAccountId, String messageId, String field) =>
      'voicemail:$field:$ownerAccountId:$messageId';

  Future<void> _audit(
    Tx tx, {
    required DateTime at,
    required String actorId,
    required String action,
    required String messageId,
  }) async {
    final writer = _writeAudit;
    if (writer == null) return;
    await writer(
      tx,
      AuditEntry(
        at: at,
        actorId: actorId,
        action: action,
        targetKind: 'voicemail',
        targetId: messageId,
        meta: const <String, Object?>{},
      ),
    );
  }
}
