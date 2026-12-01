/// CR-01 灵魂画布宿主权威服务。
///
/// 服务端在事务内为每笔分配递增 seq，客户端以 afterSeq 轮询差集；本片没有
/// WebSocket/实时推送，实时渲染由客户端负责。会话始终绑定当前人类 owner 与
/// 其名下未停用 AI，跨 owner 一律按不存在回答。
///
/// 颜色、工具与坐标点列作为正文 JSON 用 ColumnCipher 加密，AAD 绑定
/// owner+sessionId+strokeId；clientStrokeId 在会话内唯一，重放返回首次笔画。
/// AI 端口默认不装配且从不自动调用，recordAiStroke 只供可信内部桥接使用。
/// 导出只保存带“共创”标注的清单，不渲染或返回伪造图片字节。
library;

import 'dart:convert';
import 'dart:math';

import 'package:jingyu_core/jingyu_core.dart';

import '../../audit/audit_log.dart';
import '../../storage/cipher.dart';
import '../../storage/database.dart';
import 'canvas_models.dart';

/// 画布审计写入器，通常接 SqliteAuditLog.recordInTransaction。
typedef CanvasAuditWriter = Future<void> Function(Tx tx, AuditEntry entry);

/// 灵魂画布持久化、差集同步、AI 参与开关与导出清单服务。
final class CanvasService {
  CanvasService({
    required Database database,
    required ColumnCipher cipher,
    this.clock = const SystemClock(),
    this.aiParticipant,
    String Function()? newId,
    CanvasAuditWriter? writeAudit,
  }) : _database = database,
       _cipher = cipher,
       _newId = newId ?? _randomId,
       _writeAudit = writeAudit;

  final Database _database;
  final ColumnCipher _cipher;
  final Clock clock;

  /// 可选模型/工具端口；本服务不会自动调用它。
  final CanvasAiParticipant? aiParticipant;
  final String Function() _newId;
  final CanvasAuditWriter? _writeAudit;

  static const int maxBatchSize = 50;
  static const int maxPointCount = 2048;
  static const int maxPullLimit = 200;
  static const int defaultPullLimit = 100;
  static const int sessionListLimit = 100;
  static const int _maxSqliteInteger = 0x7fffffffffffffff;
  static const Set<String> participationModes = <String>{
    'perStroke',
    'turn',
    'off',
  };
  static const Set<String> toolTypes = <String>{
    'pen',
    'pencil',
    'brush',
    'marker',
    'eraser',
    'fill',
    'text',
  };
  static final RegExp _clientStrokeIdPattern = RegExp(
    r'^[A-Za-z0-9_-]{1,128}$',
  );
  static final RegExp _colorPattern = RegExp(
    r'^#[0-9A-Fa-f]{6}([0-9A-Fa-f]{2})?$',
  );

  static const String _ownedSessionSelect = '''
SELECT s.* FROM canvas_sessions s
JOIN account h ON h.id=s.owner_account_id AND h.kind='human' AND h.disabled=0
JOIN account ai ON ai.id=s.ai_account_id AND ai.kind='ai' AND ai.disabled=0
JOIN ai_operator o ON o.ai_id=s.ai_account_id
 AND o.operator_id=s.owner_account_id
''';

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

  static bool _validCursor(int value) =>
      value >= 0 && value <= _maxSqliteInteger;

  static bool _validStroke(CanvasStrokeInput stroke) {
    if (!_clientStrokeIdPattern.hasMatch(stroke.clientStrokeId) ||
        !_colorPattern.hasMatch(stroke.color) ||
        !toolTypes.contains(stroke.tool) ||
        stroke.points.isEmpty ||
        stroke.points.length > maxPointCount) {
      return false;
    }
    return stroke.points.every((point) => point.x.isFinite && point.y.isFinite);
  }

  static String _contentAad(
    String ownerAccountId,
    String sessionId,
    String strokeId,
  ) => 'canvas_strokes:content:$ownerAccountId:$sessionId:$strokeId';

  String _generatedId() {
    final id = _newId();
    if (!_validId(id)) throw const _InvalidGeneratedCanvasId();
    return id;
  }

  /// 创建 owner 与其名下 active AI 的共同画板。
  /// [conversationId] 若提供，必须是该 owner 与 AI 的 canonical 私聊 id
  /// （`direct_conversations` 的 account_low/high 恰为这对账号），否则 400。
  Future<Result<Map<String, Object?>>> create({
    required String ownerAccountId,
    required String aiAccountId,
    String? conversationId,
  }) async {
    if (!_validId(ownerAccountId) ||
        !_validId(aiAccountId) ||
        (conversationId != null && !_validId(conversationId))) {
      return err(FailureCode.invalidArgument, 'Invalid canvas session');
    }
    try {
      final id = _generatedId();
      return await _database.transaction<Result<Map<String, Object?>>>((
        tx,
      ) async {
        final owned = await tx.query(
          '''
SELECT ai.id FROM account ai
JOIN ai_operator o ON o.ai_id=ai.id AND o.operator_id=?
JOIN account h ON h.id=o.operator_id AND h.kind='human' AND h.disabled=0
WHERE ai.id=? AND ai.kind='ai' AND ai.disabled=0
''',
          <Object?>[ownerAccountId, aiAccountId],
        );
        if (owned.isEmpty) {
          return err(FailureCode.notFound, 'Canvas AI not found');
        }
        // conversationId 只接受 owner↔该 AI 的 canonical 私聊，防止把画布绑定到
        // 不存在或他人的会话；群会话绑定尚未实现（本片明确缺口）。
        final conversation = conversationId;
        if (conversation != null) {
          final low = ownerAccountId.compareTo(aiAccountId) < 0
              ? ownerAccountId
              : aiAccountId;
          final high = low == ownerAccountId ? aiAccountId : ownerAccountId;
          final direct = await tx.query(
            '''
SELECT id FROM direct_conversations
WHERE id=? AND account_low=? AND account_high=?
''',
            <Object?>[conversation, low, high],
          );
          if (direct.isEmpty) {
            return err(
              FailureCode.invalidArgument,
              'Canvas conversation is not an owner-AI direct conversation',
            );
          }
        }
        final now = clock.now().toUtc().toIso8601String();
        await tx.execute(
          '''
INSERT INTO canvas_sessions(
 id,owner_account_id,ai_account_id,conversation_id,participation,
 next_seq,created_at,updated_at)
VALUES(?,?,?,?,'off',1,?,?)
''',
          <Object?>[id, ownerAccountId, aiAccountId, conversationId, now, now],
        );
        await _audit(
          tx,
          actorId: ownerAccountId,
          action: 'canvas.create',
          targetId: id,
          meta: <String, Object?>{'aiAccountId': aiAccountId},
        );
        final row = (await tx.query(
          'SELECT * FROM canvas_sessions WHERE id=?',
          <Object?>[id],
        )).single;
        return Ok(_sessionView(row));
      });
    } on _InvalidGeneratedCanvasId {
      return err(FailureCode.internal, 'Invalid generated canvas id');
    }
  }

  /// 本人画布元数据列表；只列当前仍归属且未停用的 AI 会话。
  Future<Result<List<Map<String, Object?>>>> list({
    required String ownerAccountId,
  }) async {
    if (!_validId(ownerAccountId)) {
      return err(FailureCode.invalidArgument, 'Invalid canvas owner');
    }
    final rows = await _database.query(
      '$_ownedSessionSelect WHERE s.owner_account_id=? '
      'ORDER BY s.rowid DESC LIMIT ?',
      <Object?>[ownerAccountId, sessionListLimit],
    );
    return Ok(<Map<String, Object?>>[
      for (final row in rows) _sessionView(row),
    ]);
  }

  /// 单个本人画布元数据，不含笔画正文。
  Future<Result<Map<String, Object?>>> get({
    required String ownerAccountId,
    required String sessionId,
  }) async {
    if (!_validId(ownerAccountId) || !_validId(sessionId)) {
      return err(FailureCode.invalidArgument, 'Invalid canvas session id');
    }
    final row = await _ownedSession(_database.query, ownerAccountId, sessionId);
    if (row == null) return err(FailureCode.notFound, 'Canvas not found');
    return Ok(_sessionView(row));
  }

  /// 追加当前人类的本人笔画批次，支持逐笔幂等重放。
  Future<Result<Map<String, Object?>>> appendStrokes({
    required String ownerAccountId,
    required String sessionId,
    required List<CanvasStrokeInput> strokes,
  }) => _append(
    ownerAccountId: ownerAccountId,
    sessionId: sessionId,
    strokes: strokes,
    aiWrite: false,
  );

  /// 可信内部 AI 写入口；off 时拒绝，perStroke/turn 只表示允许与参与粒度。
  ///
  /// 本方法不会调用模型端口，调用方必须提供已经由真实模型/工具产生的笔画。
  Future<Result<Map<String, Object?>>> recordAiStroke({
    required String ownerAccountId,
    required String sessionId,
    required List<CanvasStrokeInput> strokes,
  }) => _append(
    ownerAccountId: ownerAccountId,
    sessionId: sessionId,
    strokes: strokes,
    aiWrite: true,
  );

  Future<Result<Map<String, Object?>>> _append({
    required String ownerAccountId,
    required String sessionId,
    required List<CanvasStrokeInput> strokes,
    required bool aiWrite,
  }) async {
    if (!_validId(ownerAccountId) ||
        !_validId(sessionId) ||
        strokes.isEmpty ||
        strokes.length > maxBatchSize ||
        strokes.any((stroke) => !_validStroke(stroke))) {
      return err(FailureCode.invalidArgument, 'Invalid canvas strokes');
    }
    try {
      return await _database.transaction<Result<Map<String, Object?>>>((
        tx,
      ) async {
        final session = await _ownedSession(
          tx.query,
          ownerAccountId,
          sessionId,
        );
        if (session == null) {
          return err(FailureCode.notFound, 'Canvas not found');
        }
        if (aiWrite && session['participation'] == 'off') {
          return err(FailureCode.forbidden, 'Canvas AI participation is off');
        }
        final actorId = aiWrite
            ? session['ai_account_id']! as String
            : ownerAccountId;
        var nextSeq = session['next_seq']! as int;

        // 在首次写入前完成所有既有重放的读取与解密，避免坏密文造成部分提交。
        final renderedByClientId = <String, Map<String, Object?>>{};
        for (final input in strokes) {
          if (renderedByClientId.containsKey(input.clientStrokeId)) continue;
          final existing = await tx.query(
            'SELECT * FROM canvas_strokes WHERE session_id=? AND client_stroke_id=?',
            <Object?>[sessionId, input.clientStrokeId],
          );
          if (existing.isEmpty) continue;
          final rendered = _renderStroke(existing.single, ownerAccountId);
          if (rendered.isErr) return Err(rendered.failureOrNull!);
          renderedByClientId[input.clientStrokeId] = rendered.value;
        }

        final output = <Map<String, Object?>>[];
        final duplicates = <String>[];
        var inserted = 0;
        final now = clock.now().toUtc().toIso8601String();
        for (final input in strokes) {
          final previous = renderedByClientId[input.clientStrokeId];
          if (previous != null) {
            output.add(previous);
            duplicates.add(input.clientStrokeId);
            continue;
          }
          final strokeId = _generatedId();
          final plaintext = jsonEncode(<String, Object?>{
            'color': input.color,
            'tool': input.tool,
            'points': <Object?>[
              for (final point in input.points)
                <String, Object?>{'x': point.x, 'y': point.y},
            ],
          });
          await tx.execute(
            '''
INSERT INTO canvas_strokes(
 id,session_id,seq,actor_account_id,client_stroke_id,content,created_at)
VALUES(?,?,?,?,?,?,?)
''',
            <Object?>[
              strokeId,
              sessionId,
              nextSeq,
              actorId,
              input.clientStrokeId,
              _cipher.encrypt(
                plaintext,
                aad: _contentAad(ownerAccountId, sessionId, strokeId),
              ),
              now,
            ],
          );
          final view = _newStrokeView(
            id: strokeId,
            sessionId: sessionId,
            seq: nextSeq,
            actorAccountId: actorId,
            input: input,
            createdAt: now,
          );
          renderedByClientId[input.clientStrokeId] = view;
          output.add(view);
          nextSeq += 1;
          inserted += 1;
        }
        if (inserted > 0) {
          final changed = await tx.execute(
            'UPDATE canvas_sessions SET next_seq=?,updated_at=? WHERE id=?',
            <Object?>[nextSeq, now, sessionId],
          );
          if (changed != 1) {
            throw StateError('Canvas session changed during stroke append');
          }
          await _audit(
            tx,
            actorId: actorId,
            action: aiWrite ? 'canvas.aiStroke' : 'canvas.stroke',
            targetId: sessionId,
            meta: <String, Object?>{
              'count': inserted,
              'duplicateCount': duplicates.length,
            },
          );
        }
        return Ok(<String, Object?>{
          'strokes': List<Map<String, Object?>>.unmodifiable(output),
          'duplicateClientStrokeIds': List<String>.unmodifiable(duplicates),
          'lastSeq': nextSeq - 1,
        });
      });
    } on _InvalidGeneratedCanvasId {
      return err(FailureCode.internal, 'Invalid generated stroke id');
    }
  }

  /// 轮询差集同步源：返回 seq 严格大于 afterSeq 的有界升序笔画。
  Future<Result<Map<String, Object?>>> strokesSince({
    required String ownerAccountId,
    required String sessionId,
    int afterSeq = 0,
    int limit = defaultPullLimit,
  }) async {
    if (!_validId(ownerAccountId) ||
        !_validId(sessionId) ||
        !_validCursor(afterSeq) ||
        limit < 1 ||
        limit > maxPullLimit) {
      return err(FailureCode.invalidArgument, 'Invalid canvas sync input');
    }
    return _database.transaction<Result<Map<String, Object?>>>((tx) async {
      final session = await _ownedSession(tx.query, ownerAccountId, sessionId);
      if (session == null) {
        return err(FailureCode.notFound, 'Canvas not found');
      }
      final rows = await tx.query(
        'SELECT * FROM canvas_strokes WHERE session_id=? AND seq>? '
        'ORDER BY seq ASC LIMIT ?',
        <Object?>[sessionId, afterSeq, limit],
      );
      final output = <Map<String, Object?>>[];
      for (final row in rows) {
        final rendered = _renderStroke(row, ownerAccountId);
        if (rendered.isErr) return Err(rendered.failureOrNull!);
        output.add(rendered.value);
      }
      return Ok(<String, Object?>{
        'strokes': List<Map<String, Object?>>.unmodifiable(output),
        'lastSeq': (session['next_seq']! as int) - 1,
      });
    });
  }

  /// 本人随时修改 AI 参与粒度；off 立即阻止后续 AI 写入。
  Future<Result<Map<String, Object?>>> setParticipation({
    required String ownerAccountId,
    required String sessionId,
    required String participation,
  }) async {
    if (!_validId(ownerAccountId) ||
        !_validId(sessionId) ||
        !participationModes.contains(participation)) {
      return err(FailureCode.invalidArgument, 'Invalid canvas participation');
    }
    return _database.transaction<Result<Map<String, Object?>>>((tx) async {
      final session = await _ownedSession(tx.query, ownerAccountId, sessionId);
      if (session == null) {
        return err(FailureCode.notFound, 'Canvas not found');
      }
      if (session['participation'] != participation) {
        final now = clock.now().toUtc().toIso8601String();
        await tx.execute(
          'UPDATE canvas_sessions SET participation=?,updated_at=? WHERE id=?',
          <Object?>[participation, now, sessionId],
        );
        await _audit(
          tx,
          actorId: ownerAccountId,
          action: 'canvas.participation',
          targetId: sessionId,
          meta: <String, Object?>{'participation': participation},
        );
      }
      final updated = (await tx.query(
        'SELECT * FROM canvas_sessions WHERE id=?',
        <Object?>[sessionId],
      )).single;
      return Ok(_sessionView(updated));
    });
  }

  /// 生成带“共创”标注的导出清单；图片渲染和分享均在客户端完成。
  Future<Result<Map<String, Object?>>> createExport({
    required String ownerAccountId,
    required String sessionId,
  }) async {
    if (!_validId(ownerAccountId) || !_validId(sessionId)) {
      return err(FailureCode.invalidArgument, 'Invalid canvas export');
    }
    try {
      return await _database.transaction<Result<Map<String, Object?>>>((
        tx,
      ) async {
        final session = await _ownedSession(
          tx.query,
          ownerAccountId,
          sessionId,
        );
        if (session == null) {
          return err(FailureCode.notFound, 'Canvas not found');
        }
        final countRows = await tx.query(
          'SELECT COUNT(*) AS count FROM canvas_strokes WHERE session_id=?',
          <Object?>[sessionId],
        );
        final count = countRows.single['count']! as int;
        final id = _generatedId();
        final exportedAt = clock.now().toUtc().toIso8601String();
        await tx.execute(
          '''
INSERT INTO canvas_exports(
 id,session_id,co_created,watermark_text,stroke_count,exported_at)
VALUES(?,?,1,'共创',?,?)
''',
          <Object?>[id, sessionId, count, exportedAt],
        );
        await _audit(
          tx,
          actorId: ownerAccountId,
          action: 'canvas.export',
          targetId: id,
          targetKind: 'canvas_export',
          meta: <String, Object?>{'sessionId': sessionId, 'strokeCount': count},
        );
        return Ok(<String, Object?>{
          'id': id,
          'sessionId': sessionId,
          'coCreated': true,
          'watermarkText': '共创',
          'strokeCount': count,
          'exportedAt': exportedAt,
          'manifestKind': 'canvas-stroke-manifest-v1',
        });
      });
    } on _InvalidGeneratedCanvasId {
      return err(FailureCode.internal, 'Invalid generated export id');
    }
  }

  Future<Map<String, Object?>?> _ownedSession(
    Future<List<Map<String, Object?>>> Function(String, [List<Object?>]) query,
    String ownerAccountId,
    String sessionId,
  ) async {
    final rows = await query(
      '$_ownedSessionSelect WHERE s.id=? AND s.owner_account_id=?',
      <Object?>[sessionId, ownerAccountId],
    );
    return rows.isEmpty ? null : rows.single;
  }

  Map<String, Object?> _sessionView(Map<String, Object?> row) =>
      <String, Object?>{
        'id': row['id'],
        'aiAccountId': row['ai_account_id'],
        'conversationId': row['conversation_id'],
        'participation': row['participation'],
        'lastSeq': (row['next_seq']! as int) - 1,
        'createdAt': row['created_at'],
        'updatedAt': row['updated_at'],
      };

  Map<String, Object?> _newStrokeView({
    required String id,
    required String sessionId,
    required int seq,
    required String actorAccountId,
    required CanvasStrokeInput input,
    required String createdAt,
  }) => <String, Object?>{
    'id': id,
    'sessionId': sessionId,
    'seq': seq,
    'actorAccountId': actorAccountId,
    'clientStrokeId': input.clientStrokeId,
    'color': input.color,
    'tool': input.tool,
    'points': List<Map<String, Object?>>.unmodifiable(<Map<String, Object?>>[
      for (final point in input.points)
        <String, Object?>{'x': point.x, 'y': point.y},
    ]),
    'createdAt': createdAt,
  };

  Result<Map<String, Object?>> _renderStroke(
    Map<String, Object?> row,
    String ownerAccountId,
  ) {
    final id = row['id']! as String;
    final sessionId = row['session_id']! as String;
    final decrypted = _cipher.decrypt(
      row['content']! as String,
      aad: _contentAad(ownerAccountId, sessionId, id),
    );
    if (decrypted.isErr) {
      return err(
        FailureCode.internal,
        'Stored canvas stroke cannot be decoded',
      );
    }
    final content = _decodeContent(decrypted.value);
    if (content == null) {
      return err(FailureCode.internal, 'Stored canvas stroke is corrupt');
    }
    return Ok(<String, Object?>{
      'id': id,
      'sessionId': sessionId,
      'seq': row['seq'],
      'actorAccountId': row['actor_account_id'],
      'clientStrokeId': row['client_stroke_id'],
      'color': content.color,
      'tool': content.tool,
      'points': List<Map<String, Object?>>.unmodifiable(content.points),
      'createdAt': row['created_at'],
    });
  }

  ({String color, String tool, List<Map<String, Object?>> points})?
  _decodeContent(String plaintext) {
    try {
      final decoded = jsonDecode(plaintext);
      if (decoded is! Map ||
          decoded.length != 3 ||
          decoded['color'] is! String ||
          decoded['tool'] is! String ||
          decoded['points'] is! List) {
        return null;
      }
      final color = decoded['color']! as String;
      final tool = decoded['tool']! as String;
      final rawPoints = decoded['points']! as List;
      if (!_colorPattern.hasMatch(color) ||
          !toolTypes.contains(tool) ||
          rawPoints.isEmpty ||
          rawPoints.length > maxPointCount) {
        return null;
      }
      final points = <Map<String, Object?>>[];
      for (final raw in rawPoints) {
        if (raw is! Map ||
            raw.length != 2 ||
            !raw.containsKey('x') ||
            !raw.containsKey('y') ||
            raw['x'] is! num ||
            raw['y'] is! num) {
          return null;
        }
        final x = raw['x']! as num;
        final y = raw['y']! as num;
        if (!x.isFinite || !y.isFinite) return null;
        points.add(<String, Object?>{'x': x, 'y': y});
      }
      return (color: color, tool: tool, points: points);
    } on FormatException {
      return null;
    }
  }

  Future<void> _audit(
    Tx tx, {
    required String actorId,
    required String action,
    required String targetId,
    String targetKind = 'canvas_session',
    Map<String, Object?> meta = const <String, Object?>{},
  }) async {
    final write = _writeAudit;
    if (write == null) return;
    await write(
      tx,
      AuditEntry(
        at: clock.now().toUtc(),
        actorId: actorId,
        action: action,
        targetKind: targetKind,
        targetId: targetId,
        meta: meta,
      ),
    );
  }
}

final class _InvalidGeneratedCanvasId implements Exception {
  const _InvalidGeneratedCanvasId();
}
