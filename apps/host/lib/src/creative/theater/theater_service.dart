/// CR-05 双人小剧场宿主权威服务。
///
/// * 剧本含标题、世界书与背景设定；会话只能由当前人类 owner 为其名下
///   未停用 AI 创建，跨 owner 一律按 notFound 回答。
/// * 存档采用“加密完整快照 + 存档点截断”：restore 先校验快照，再删除当前
///   分支全部回合并重建到存档点，之后推进会写入新的后续分支。旧存档仍凭
///   自己的快照保留，因此即使另一个更早日存档曾截断当前分支也可恢复。
/// * 本服务不持有、不查询 persona、正式记忆、消息或朋友圈依赖；剧场存档
///   与这些域完全分离。集锦只生成带标注的剧场记录，不直接发布朋友圈。
/// * 集锦和叙述长度/条数均有上限。与 FR-59 同级的内容安全策略由真实生成
///   侧负责；本片只做有界摘录、generated/watermark 标注和数量限额，不冒充
///   内容审核或真实模型。
/// * 风格预设只有 pattern/replacement，导入一律 pendingReview，人工通过后
///   才能由 [applyPreset] 处理展示文本副本；预设从不进入 Narrator 输入。
///
/// 明确缺口：未接真实模型、实时渲染、图片分享渲染和自动人工审查工作流。
library;

import 'dart:convert';
import 'dart:math';

import 'package:jingyu_core/jingyu_core.dart';

import '../../audit/audit_log.dart';
import '../../storage/cipher.dart';
import '../../storage/database.dart';
import 'theater_models.dart';

typedef TheaterAuditWriter = Future<void> Function(Tx tx, AuditEntry entry);

typedef _PreparedTheaterTurn = ({
  TheaterNarrationRequest request,
  int branchRevision,
});

final class TheaterService {
  TheaterService({
    required Database database,
    required ColumnCipher cipher,
    this.clock = const SystemClock(),
    TheaterNarrator? narrator,
    String Function()? newId,
    TheaterAuditWriter? writeAudit,
  }) : _database = database,
       _cipher = cipher,
       _narrator = narrator ?? const UnavailableTheaterNarrator(),
       _newId = newId ?? _randomId,
       _writeAudit = writeAudit;

  final Database _database;
  final ColumnCipher _cipher;
  final Clock clock;
  final TheaterNarrator _narrator;
  final String Function() _newId;
  final TheaterAuditWriter? _writeAudit;

  static const int maxScriptsPerOwner = 100;
  static const int maxSessionsPerOwner = 100;
  static const int maxTurnsPerSession = 200;
  static const int maxSavesPerSession = 20;
  static const int maxHighlightsPerSession = 20;
  static const int maxPresetsPerOwner = 100;
  static const int maxTitleLength = 120;
  static const int maxWorldBookLength = 12000;
  static const int maxBackgroundLength = 4000;
  static const int maxTurnInputLength = 2000;
  static const int maxNarrationLength = 12000;
  static const int maxHighlightTurns = 6;
  static const int maxHighlightExcerptLength = 500;
  static const int maxHighlightContentLength = 8000;
  static const int maxPresetNameLength = 80;
  static const int maxPresetRules = 20;
  static const int maxPatternLength = 256;
  static const int maxReplacementLength = 512;
  static const int maxPresetSourceLength = 8192;
  static const int maxDisplayTextLength = 20000;
  static const String generatedAnnotation = 'AI 生成 · 剧场精彩集锦';
  static const String generatedWatermark = 'AI生成';

  static String _randomId() {
    final random = Random.secure();
    return base64UrlEncode(
      List<int>.generate(24, (_) => random.nextInt(256)),
    ).replaceAll('=', '');
  }

  static bool _validId(String raw) {
    try {
      validateId(raw);
      return true;
    } on FormatException {
      return false;
    }
  }

  String? _issuedId() {
    final id = _newId();
    return _validId(id) ? id : null;
  }

  Result<T> _invalid<T>(String message) =>
      err(FailureCode.invalidArgument, message);

  Result<T> _notFound<T>() => err(FailureCode.notFound, 'Not found');

  Result<T> _conflict<T>(String message) => err(FailureCode.conflict, message);

  Result<T> _storedCorrupt<T>() =>
      err(FailureCode.internal, 'Stored theater content cannot be decoded');

  String _now() => clock.now().toUtc().toIso8601String();

  Future<bool> _ownerExists(Tx tx, String ownerAccountId) async {
    final rows = await tx.query(
      "SELECT id FROM account WHERE id=? AND kind='human' AND disabled=0",
      [ownerAccountId],
    );
    return rows.length == 1;
  }

  Future<bool> _ownedAi(Tx tx, String owner, String ai) async {
    final rows = await tx.query(
      '''
SELECT a.id FROM account a
JOIN ai_operator o ON o.ai_id=a.id AND o.operator_id=?
JOIN account h ON h.id=o.operator_id AND h.kind='human' AND h.disabled=0
WHERE a.id=? AND a.kind='ai' AND a.disabled=0
''',
      [owner, ai],
    );
    return rows.length == 1;
  }

  /// 创建新剧本及会话，或提交已有 [scriptId] 在同一剧本下另开会话。
  Future<Result<Map<String, Object?>>> createSession({
    required String ownerAccountId,
    required String aiAccountId,
    String? scriptId,
    String? scriptTitle,
    String? worldBook,
    String? background,
  }) async {
    if (!_validId(ownerAccountId) || !_validId(aiAccountId)) {
      return _invalid('Invalid theater owner or AI');
    }
    final reuse = scriptId != null;
    if (reuse &&
        (!_validId(scriptId) ||
            scriptTitle != null ||
            worldBook != null ||
            background != null)) {
      return _invalid('Invalid theater script reference');
    }
    final title = scriptTitle?.trim();
    final world = worldBook?.trim();
    final setting = background?.trim();
    if (!reuse &&
        (title == null ||
            title.isEmpty ||
            title.length > maxTitleLength ||
            world == null ||
            world.isEmpty ||
            world.length > maxWorldBookLength ||
            setting == null ||
            setting.isEmpty ||
            setting.length > maxBackgroundLength)) {
      return _invalid('Invalid theater script');
    }

    return _database.transaction((tx) async {
      if (!await _ownedAi(tx, ownerAccountId, aiAccountId)) {
        return _notFound();
      }
      final sessionCount = await tx.query(
        'SELECT COUNT(*) AS count FROM theater_sessions WHERE owner_account_id=?',
        [ownerAccountId],
      );
      if (sessionCount.single['count']! as int >= maxSessionsPerOwner) {
        return _conflict('Theater session limit reached');
      }
      var ownedScriptId = scriptId;
      if (reuse) {
        final scripts = await tx.query(
          'SELECT id FROM theater_scripts WHERE id=? AND owner_account_id=?',
          [ownedScriptId, ownerAccountId],
        );
        if (scripts.isEmpty) return _notFound();
      } else {
        final scriptCount = await tx.query(
          'SELECT COUNT(*) AS count FROM theater_scripts WHERE owner_account_id=?',
          [ownerAccountId],
        );
        if (scriptCount.single['count']! as int >= maxScriptsPerOwner) {
          return _conflict('Theater script limit reached');
        }
        ownedScriptId = _issuedId();
        if (ownedScriptId == null) {
          return err(FailureCode.internal, 'Invalid generated script id');
        }
        await tx.execute(
          '''
INSERT INTO theater_scripts
(id,owner_account_id,title,world_book,background,created_at)
VALUES(?,?,?,?,?,?)
''',
          [
            ownedScriptId,
            ownerAccountId,
            _cipher.encrypt(
              title!,
              aad: _scriptAad(ownerAccountId, ownedScriptId, 'title'),
            ),
            _cipher.encrypt(
              world!,
              aad: _scriptAad(ownerAccountId, ownedScriptId, 'world_book'),
            ),
            _cipher.encrypt(
              setting!,
              aad: _scriptAad(ownerAccountId, ownedScriptId, 'background'),
            ),
            _now(),
          ],
        );
      }
      final sessionId = _issuedId();
      if (sessionId == null) {
        return err(FailureCode.internal, 'Invalid generated session id');
      }
      final now = _now();
      await tx.execute(
        '''
INSERT INTO theater_sessions
(id,owner_account_id,ai_account_id,script_id,current_turn,current_save_id,
 created_at,updated_at)
VALUES(?,?,?,?,0,NULL,?,?)
''',
        [sessionId, ownerAccountId, aiAccountId, ownedScriptId, now, now],
      );
      await _audit(
        tx,
        actorId: ownerAccountId,
        action: 'theater.session.create',
        targetId: sessionId,
        meta: <String, Object?>{
          'scriptId': ownedScriptId,
          'aiAccountId': aiAccountId,
        },
      );
      final session = await _ownedSession(tx, ownerAccountId, sessionId);
      if (session == null) return _storedCorrupt();
      return _sessionDetailInTx(tx, session);
    });
  }

  Future<Result<List<Map<String, Object?>>>> listSessions({
    required String ownerAccountId,
  }) async {
    if (!_validId(ownerAccountId)) return _invalid('Invalid theater owner');
    final rows = await _database.query(
      '''
SELECT s.*,r.title AS script_title FROM theater_sessions s
JOIN theater_scripts r ON r.id=s.script_id
JOIN account h ON h.id=s.owner_account_id AND h.kind='human' AND h.disabled=0
JOIN account a ON a.id=s.ai_account_id AND a.kind='ai' AND a.disabled=0
JOIN ai_operator o ON o.ai_id=a.id AND o.operator_id=s.owner_account_id
WHERE s.owner_account_id=?
ORDER BY s.updated_at DESC,s.rowid DESC LIMIT ?
''',
      [ownerAccountId, maxSessionsPerOwner],
    );
    final items = <Map<String, Object?>>[];
    for (final row in rows) {
      final scriptId = row['script_id']! as String;
      final title = _cipher.decrypt(
        row['script_title']! as String,
        aad: _scriptAad(ownerAccountId, scriptId, 'title'),
      );
      if (title.isErr) return _storedCorrupt();
      items.add(<String, Object?>{
        'id': row['id'],
        'aiAccountId': row['ai_account_id'],
        'scriptId': scriptId,
        'scriptTitle': title.value,
        'currentTurn': row['current_turn'],
        'currentSaveId': row['current_save_id'],
        'createdAt': row['created_at'],
        'updatedAt': row['updated_at'],
      });
    }
    return Ok(List<Map<String, Object?>>.unmodifiable(items));
  }

  Future<Result<Map<String, Object?>>> getSession({
    required String ownerAccountId,
    required String sessionId,
  }) async {
    if (!_validId(ownerAccountId) || !_validId(sessionId)) {
      return _invalid('Invalid theater session');
    }
    return _database.transaction((tx) async {
      final session = await _ownedSession(tx, ownerAccountId, sessionId);
      if (session == null) return _notFound();
      return _sessionDetailInTx(tx, session);
    });
  }

  /// 推进一个真实 Narrator 回合。无端口时只返回 configurationRequired。
  Future<Result<Map<String, Object?>>> advance({
    required String ownerAccountId,
    required String sessionId,
    required String input,
  }) async {
    final normalized = input.trim();
    if (!_validId(ownerAccountId) ||
        !_validId(sessionId) ||
        normalized.isEmpty ||
        normalized.length > maxTurnInputLength) {
      return _invalid('Invalid theater turn');
    }
    final prepared = await _database.transaction<Result<_PreparedTheaterTurn>>((
      tx,
    ) async {
      final session = await _ownedSession(tx, ownerAccountId, sessionId);
      if (session == null) return _notFound<_PreparedTheaterTurn>();
      final currentTurn = session['current_turn']! as int;
      if (currentTurn >= maxTurnsPerSession) {
        return _conflict('Theater turn limit reached');
      }
      final branchRevision = session['branch_revision']! as int;
      final detail = await _sessionDetailInTx(tx, session);
      if (detail.isErr) {
        return Err<_PreparedTheaterTurn>(detail.failureOrNull!);
      }
      final script = (detail.value['script']! as Map).cast<String, Object?>();
      final turns = (detail.value['turns']! as List)
          .cast<Map<String, Object?>>();
      return Ok<_PreparedTheaterTurn>((
        request: TheaterNarrationRequest(
          worldBook: script['worldBook']! as String,
          background: script['background']! as String,
          history: <TheaterNarrationTurn>[
            for (final turn in turns)
              TheaterNarrationTurn(
                sequence: turn['sequence']! as int,
                userInput: turn['userInput']! as String,
                narration: turn['narration']! as String,
              ),
          ],
          input: normalized,
        ),
        branchRevision: branchRevision,
      ));
    });
    if (prepared.isErr) {
      return Err(prepared.failureOrNull!);
    }

    // 模型调用不持有 SQLite 写事务；风格预设没有进入这个请求的通道。
    final request = prepared.value.request;
    final narrated = await _narrator.narrate(request);
    if (narrated.isErr) return Err(narrated.failureOrNull!);
    final narration = narrated.value.trim();
    if (narration.isEmpty || narration.length > maxNarrationLength) {
      return err(
        FailureCode.modelUnavailable,
        'Narrator returned invalid narration',
      );
    }

    return _database.transaction((tx) async {
      final session = await _ownedSession(tx, ownerAccountId, sessionId);
      if (session == null) return _notFound();
      final expectedTurn = request.history.length;
      final currentTurn = session['current_turn']! as int;
      if (currentTurn != expectedTurn) {
        return _conflict('Theater progress changed during narration');
      }
      final turnId = _issuedId();
      if (turnId == null) {
        return err(FailureCode.internal, 'Invalid generated turn id');
      }
      final now = _now();
      final updatedRows = await tx.execute(
        'UPDATE theater_sessions SET current_turn=?,updated_at=? '
        'WHERE id=? AND owner_account_id=? AND current_turn=? '
        'AND branch_revision=?',
        [
          expectedTurn + 1,
          now,
          sessionId,
          ownerAccountId,
          expectedTurn,
          prepared.value.branchRevision,
        ],
      );
      if (updatedRows != 1) {
        return _conflict('Theater branch changed during narration');
      }
      await tx.execute(
        '''
INSERT INTO theater_turns
(id,session_id,owner_account_id,sequence,user_input,narration,created_at)
VALUES(?,?,?,?,?,?,?)
''',
        [
          turnId,
          sessionId,
          ownerAccountId,
          expectedTurn + 1,
          _cipher.encrypt(
            normalized,
            aad: _turnAad(ownerAccountId, turnId, 'input'),
          ),
          _cipher.encrypt(
            narration,
            aad: _turnAad(ownerAccountId, turnId, 'narration'),
          ),
          now,
        ],
      );
      await _audit(
        tx,
        actorId: ownerAccountId,
        action: 'theater.turn.append',
        targetId: sessionId,
        meta: <String, Object?>{'turnId': turnId, 'sequence': expectedTurn + 1},
      );
      final updated = await _ownedSession(tx, ownerAccountId, sessionId);
      if (updated == null) return _storedCorrupt();
      return _sessionDetailInTx(tx, updated);
    });
  }

  /// 保存当前回合完整加密快照；列表只暴露指针元数据。
  Future<Result<Map<String, Object?>>> createSave({
    required String ownerAccountId,
    required String sessionId,
  }) async {
    if (!_validId(ownerAccountId) || !_validId(sessionId)) {
      return _invalid('Invalid theater save');
    }
    return _database.transaction((tx) async {
      final session = await _ownedSession(tx, ownerAccountId, sessionId);
      if (session == null) return _notFound();
      final count = await tx.query(
        'SELECT COUNT(*) AS count FROM theater_saves WHERE session_id=?',
        [sessionId],
      );
      if (count.single['count']! as int >= maxSavesPerSession) {
        return _conflict('Theater save limit reached');
      }
      final detail = await _sessionDetailInTx(tx, session);
      if (detail.isErr) return Err(detail.failureOrNull!);
      final currentTurn = session['current_turn']! as int;
      final snapshot = jsonEncode(<String, Object?>{
        'version': 1,
        'turns': detail.value['turns'],
      });
      final saveId = _issuedId();
      if (saveId == null) {
        return err(FailureCode.internal, 'Invalid generated save id');
      }
      final now = _now();
      await tx.execute(
        '''
INSERT INTO theater_saves
(id,session_id,owner_account_id,turn_sequence,snapshot,created_at)
VALUES(?,?,?,?,?,?)
''',
        [
          saveId,
          sessionId,
          ownerAccountId,
          currentTurn,
          _cipher.encrypt(snapshot, aad: _saveAad(ownerAccountId, saveId)),
          now,
        ],
      );
      await tx.execute(
        'UPDATE theater_sessions SET current_save_id=?,updated_at=? '
        'WHERE id=? AND owner_account_id=?',
        [saveId, now, sessionId, ownerAccountId],
      );
      await _audit(
        tx,
        actorId: ownerAccountId,
        action: 'theater.save.create',
        targetId: saveId,
        meta: <String, Object?>{'sessionId': sessionId, 'turn': currentTurn},
      );
      return Ok(<String, Object?>{
        'id': saveId,
        'sessionId': sessionId,
        'turnSequence': currentTurn,
        'createdAt': now,
      });
    });
  }

  Future<Result<List<Map<String, Object?>>>> listSaves({
    required String ownerAccountId,
    required String sessionId,
  }) async {
    if (!_validId(ownerAccountId) || !_validId(sessionId)) {
      return _invalid('Invalid theater save list');
    }
    return _database.transaction((tx) async {
      final session = await _ownedSession(tx, ownerAccountId, sessionId);
      if (session == null) return _notFound();
      final rows = await tx.query(
        'SELECT * FROM theater_saves WHERE session_id=? AND owner_account_id=? '
        'ORDER BY created_at,rowid LIMIT ?',
        [sessionId, ownerAccountId, maxSavesPerSession],
      );
      return Ok(<Map<String, Object?>>[
        for (final row in rows)
          <String, Object?>{
            'id': row['id'],
            'sessionId': sessionId,
            'turnSequence': row['turn_sequence'],
            'createdAt': row['created_at'],
          },
      ]);
    });
  }

  /// 恢复前先完整解析并验证快照；绝不边解密边删除当前分支。
  Future<Result<Map<String, Object?>>> restore({
    required String ownerAccountId,
    required String sessionId,
    required String saveId,
  }) async {
    if (!_validId(ownerAccountId) ||
        !_validId(sessionId) ||
        !_validId(saveId)) {
      return _invalid('Invalid theater restore');
    }
    return _database.transaction((tx) async {
      final session = await _ownedSession(tx, ownerAccountId, sessionId);
      if (session == null) return _notFound();
      final saves = await tx.query(
        'SELECT * FROM theater_saves WHERE id=? AND session_id=? '
        'AND owner_account_id=?',
        [saveId, sessionId, ownerAccountId],
      );
      if (saves.isEmpty) return _notFound();
      final save = saves.single;
      final decoded = _cipher.decrypt(
        save['snapshot']! as String,
        aad: _saveAad(ownerAccountId, saveId),
      );
      if (decoded.isErr) return _storedCorrupt();
      final expectedTurn = save['turn_sequence']! as int;
      final snapshot = _decodeSnapshot(decoded.value, expectedTurn);
      if (snapshot == null) return _storedCorrupt();

      // 语义：按存档点截断当前分支；快照恢复后，后续推进覆盖为新分支。
      await tx.execute('DELETE FROM theater_turns WHERE session_id=?', [
        sessionId,
      ]);
      for (final turn in snapshot) {
        final turnId = turn['id']! as String;
        await tx.execute(
          '''
INSERT INTO theater_turns
(id,session_id,owner_account_id,sequence,user_input,narration,created_at)
VALUES(?,?,?,?,?,?,?)
''',
          [
            turnId,
            sessionId,
            ownerAccountId,
            turn['sequence'],
            _cipher.encrypt(
              turn['userInput']! as String,
              aad: _turnAad(ownerAccountId, turnId, 'input'),
            ),
            _cipher.encrypt(
              turn['narration']! as String,
              aad: _turnAad(ownerAccountId, turnId, 'narration'),
            ),
            turn['createdAt'],
          ],
        );
      }
      await tx.execute(
        'UPDATE theater_sessions SET current_turn=?,current_save_id=?,'
        'branch_revision=branch_revision+1,updated_at=? '
        'WHERE id=? AND owner_account_id=?',
        [expectedTurn, saveId, _now(), sessionId, ownerAccountId],
      );
      await _audit(
        tx,
        actorId: ownerAccountId,
        action: 'theater.save.restore',
        targetId: saveId,
        meta: <String, Object?>{'sessionId': sessionId, 'turn': expectedTurn},
      );
      final updated = await _ownedSession(tx, ownerAccountId, sessionId);
      if (updated == null) return _storedCorrupt();
      return _sessionDetailInTx(tx, updated);
    });
  }

  /// 从最近最多六回合生成有界摘录记录，不调用模型、不直接发朋友圈。
  Future<Result<Map<String, Object?>>> createHighlight({
    required String ownerAccountId,
    required String sessionId,
  }) async {
    if (!_validId(ownerAccountId) || !_validId(sessionId)) {
      return _invalid('Invalid theater highlight');
    }
    return _database.transaction((tx) async {
      final session = await _ownedSession(tx, ownerAccountId, sessionId);
      if (session == null) return _notFound();
      final count = await tx.query(
        'SELECT COUNT(*) AS count FROM theater_highlights WHERE session_id=?',
        [sessionId],
      );
      if (count.single['count']! as int >= maxHighlightsPerSession) {
        return _conflict('Theater highlight limit reached');
      }
      final detail = await _sessionDetailInTx(tx, session);
      if (detail.isErr) return Err(detail.failureOrNull!);
      final allTurns = (detail.value['turns']! as List)
          .cast<Map<String, Object?>>();
      if (allTurns.isEmpty) return _conflict('No theater turns to highlight');
      final start = max(0, allTurns.length - maxHighlightTurns);
      final selected = allTurns.sublist(start);
      final buffer = StringBuffer()
        ..writeln(generatedAnnotation)
        ..writeln('[$generatedWatermark]');
      for (final turn in selected) {
        buffer
          ..writeln('第 ${turn['sequence']} 回合')
          ..writeln('你：${_excerpt(turn['userInput']! as String)}')
          ..writeln('剧场：${_excerpt(turn['narration']! as String)}');
      }
      final content = buffer.toString().trimRight();
      if (content.length > maxHighlightContentLength) {
        return _storedCorrupt();
      }
      final highlightId = _issuedId();
      if (highlightId == null) {
        return err(FailureCode.internal, 'Invalid generated highlight id');
      }
      final now = _now();
      await tx.execute(
        '''
INSERT INTO theater_highlights
(id,session_id,owner_account_id,content,generated,annotation,watermark,
 turn_count,created_at)
VALUES(?,?,?,?,1,?,?,?,?)
''',
        [
          highlightId,
          sessionId,
          ownerAccountId,
          _cipher.encrypt(
            content,
            aad: _highlightAad(ownerAccountId, highlightId),
          ),
          generatedAnnotation,
          generatedWatermark,
          selected.length,
          now,
        ],
      );
      await _audit(
        tx,
        actorId: ownerAccountId,
        action: 'theater.highlight.create',
        targetId: highlightId,
        meta: <String, Object?>{
          'sessionId': sessionId,
          'turnCount': selected.length,
        },
      );
      return Ok(<String, Object?>{
        'id': highlightId,
        'sessionId': sessionId,
        'content': content,
        'generated': true,
        'annotation': generatedAnnotation,
        'watermark': generatedWatermark,
        'turnCount': selected.length,
        'createdAt': now,
      });
    });
  }

  /// 导入社区呈现规则。类型系统只接收规则对象，HTTP 层另做字段白名单。
  Future<Result<Map<String, Object?>>> importPreset({
    required String ownerAccountId,
    required String name,
    required List<TheaterStyleRule> rules,
  }) async {
    final normalizedName = name.trim();
    if (!_validId(ownerAccountId) ||
        normalizedName.isEmpty ||
        normalizedName.length > maxPresetNameLength ||
        !_validRules(rules)) {
      return _invalid('Invalid theater style preset');
    }
    return _database.transaction((tx) async {
      if (!await _ownerExists(tx, ownerAccountId)) return _notFound();
      final count = await tx.query(
        'SELECT COUNT(*) AS count FROM theater_style_presets '
        'WHERE owner_account_id=?',
        [ownerAccountId],
      );
      if (count.single['count']! as int >= maxPresetsPerOwner) {
        return _conflict('Theater preset limit reached');
      }
      final presetId = _issuedId();
      if (presetId == null) {
        return err(FailureCode.internal, 'Invalid generated preset id');
      }
      final now = _now();
      final content = jsonEncode(<String, Object?>{
        'name': normalizedName,
        'rules': <Map<String, Object?>>[
          for (final rule in rules) rule.toJson(),
        ],
      });
      await tx.execute(
        '''
INSERT INTO theater_style_presets
(id,owner_account_id,content,status,created_at,reviewed_at)
VALUES(?,?,?,'pendingReview',?,NULL)
''',
        [
          presetId,
          ownerAccountId,
          _cipher.encrypt(content, aad: _presetAad(ownerAccountId, presetId)),
          now,
        ],
      );
      await _audit(
        tx,
        actorId: ownerAccountId,
        action: 'theater.preset.import',
        targetId: presetId,
      );
      return Ok(<String, Object?>{
        'id': presetId,
        'name': normalizedName,
        'rules': <Map<String, Object?>>[
          for (final rule in rules) rule.toJson(),
        ],
        'status': 'pendingReview',
        'createdAt': now,
        'reviewedAt': null,
      });
    });
  }

  Future<Result<List<Map<String, Object?>>>> listPresets({
    required String ownerAccountId,
  }) async {
    if (!_validId(ownerAccountId)) return _invalid('Invalid preset owner');
    final rows = await _database.query(
      'SELECT * FROM theater_style_presets WHERE owner_account_id=? '
      'ORDER BY created_at,rowid LIMIT ?',
      [ownerAccountId, maxPresetsPerOwner],
    );
    final items = <Map<String, Object?>>[];
    for (final row in rows) {
      final rendered = await _presetView(row);
      if (rendered.isErr) return Err(rendered.failureOrNull!);
      items.add(rendered.value);
    }
    return Ok(List<Map<String, Object?>>.unmodifiable(items));
  }

  Future<Result<Map<String, Object?>>> reviewPreset({
    required String ownerAccountId,
    required String presetId,
    required String decision,
  }) async {
    if (!_validId(ownerAccountId) ||
        !_validId(presetId) ||
        !const <String>{'approve', 'reject'}.contains(decision)) {
      return _invalid('Invalid theater preset review');
    }
    return _database.transaction((tx) async {
      final rows = await tx.query(
        'SELECT * FROM theater_style_presets WHERE id=? AND owner_account_id=?',
        [presetId, ownerAccountId],
      );
      if (rows.isEmpty) return _notFound();
      if (rows.single['status'] != 'pendingReview') {
        return _conflict('Theater preset is already reviewed');
      }
      final status = decision == 'approve' ? 'approved' : 'rejected';
      await tx.execute(
        'UPDATE theater_style_presets SET status=?,reviewed_at=? '
        'WHERE id=? AND owner_account_id=?',
        [status, _now(), presetId, ownerAccountId],
      );
      await _audit(
        tx,
        actorId: ownerAccountId,
        action: decision == 'approve'
            ? 'theater.preset.approve'
            : 'theater.preset.reject',
        targetId: presetId,
      );
      final updated = (await tx.query(
        'SELECT * FROM theater_style_presets WHERE id=? AND owner_account_id=?',
        [presetId, ownerAccountId],
      )).single;
      return _presetView(updated);
    });
  }

  /// 只返回一个新的展示字符串；pending/rejected 原样返回且 applied=false。
  /// 本方法不接收会话、Narrator、世界书或模型请求，不能污染模型输入。
  Future<Result<Map<String, Object?>>> applyPreset({
    required String ownerAccountId,
    required String presetId,
    required String displayText,
  }) async {
    if (!_validId(ownerAccountId) ||
        !_validId(presetId) ||
        displayText.length > maxDisplayTextLength) {
      return _invalid('Invalid theater display text');
    }
    final rows = await _database.query(
      'SELECT * FROM theater_style_presets WHERE id=? AND owner_account_id=?',
      [presetId, ownerAccountId],
    );
    if (rows.isEmpty) return _notFound();
    final row = rows.single;
    final status = row['status']! as String;
    if (status != 'approved') {
      return Ok(<String, Object?>{
        'text': displayText,
        'applied': false,
        'status': status,
      });
    }
    final content = await _presetContent(row);
    if (content.isErr) return Err(content.failureOrNull!);
    var formatted = displayText;
    try {
      for (final rule in content.value.rules) {
        formatted = formatted.replaceAllMapped(
          RegExp(rule.pattern),
          (match) => _expandReplacement(rule.replacement, match),
        );
        if (formatted.length > maxDisplayTextLength) {
          return _invalid('Formatted display text is too long');
        }
      }
    } on FormatException {
      return _storedCorrupt();
    }
    return Ok(<String, Object?>{
      'text': formatted,
      'applied': true,
      'status': 'approved',
    });
  }

  Future<Map<String, Object?>?> _ownedSession(
    Tx tx,
    String owner,
    String sessionId,
  ) async {
    final rows = await tx.query(
      '''
SELECT s.* FROM theater_sessions s
JOIN account h ON h.id=s.owner_account_id AND h.kind='human' AND h.disabled=0
JOIN account a ON a.id=s.ai_account_id AND a.kind='ai' AND a.disabled=0
JOIN ai_operator o ON o.ai_id=a.id AND o.operator_id=s.owner_account_id
WHERE s.id=? AND s.owner_account_id=?
''',
      [sessionId, owner],
    );
    return rows.isEmpty ? null : rows.single;
  }

  Future<Result<Map<String, Object?>>> _sessionDetailInTx(
    Tx tx,
    Map<String, Object?> session,
  ) async {
    final owner = session['owner_account_id']! as String;
    final sessionId = session['id']! as String;
    final scriptId = session['script_id']! as String;
    final scripts = await tx.query(
      'SELECT * FROM theater_scripts WHERE id=? AND owner_account_id=?',
      [scriptId, owner],
    );
    if (scripts.isEmpty) return _storedCorrupt();
    final script = _scriptView(scripts.single);
    if (script.isErr) return Err(script.failureOrNull!);
    final rows = await tx.query(
      'SELECT * FROM theater_turns WHERE session_id=? AND owner_account_id=? '
      'AND sequence<=? ORDER BY sequence',
      [sessionId, owner, session['current_turn']],
    );
    final turns = <Map<String, Object?>>[];
    for (final row in rows) {
      final turn = _turnView(row);
      if (turn.isErr) return Err(turn.failureOrNull!);
      turns.add(turn.value);
    }
    return Ok(<String, Object?>{
      'id': sessionId,
      'aiAccountId': session['ai_account_id'],
      'script': script.value,
      'currentTurn': session['current_turn'],
      'currentSaveId': session['current_save_id'],
      'turns': List<Map<String, Object?>>.unmodifiable(turns),
      'createdAt': session['created_at'],
      'updatedAt': session['updated_at'],
    });
  }

  Result<Map<String, Object?>> _scriptView(Map<String, Object?> row) {
    final id = row['id']! as String;
    final owner = row['owner_account_id']! as String;
    final title = _cipher.decrypt(
      row['title']! as String,
      aad: _scriptAad(owner, id, 'title'),
    );
    final world = _cipher.decrypt(
      row['world_book']! as String,
      aad: _scriptAad(owner, id, 'world_book'),
    );
    final background = _cipher.decrypt(
      row['background']! as String,
      aad: _scriptAad(owner, id, 'background'),
    );
    if (title.isErr || world.isErr || background.isErr) {
      return _storedCorrupt();
    }
    return Ok(<String, Object?>{
      'id': id,
      'title': title.value,
      'worldBook': world.value,
      'background': background.value,
      'createdAt': row['created_at'],
    });
  }

  Result<Map<String, Object?>> _turnView(Map<String, Object?> row) {
    final id = row['id']! as String;
    final owner = row['owner_account_id']! as String;
    final input = _cipher.decrypt(
      row['user_input']! as String,
      aad: _turnAad(owner, id, 'input'),
    );
    final narration = _cipher.decrypt(
      row['narration']! as String,
      aad: _turnAad(owner, id, 'narration'),
    );
    if (input.isErr || narration.isErr) return _storedCorrupt();
    return Ok(<String, Object?>{
      'id': id,
      'sequence': row['sequence'],
      'userInput': input.value,
      'narration': narration.value,
      'createdAt': row['created_at'],
    });
  }

  List<Map<String, Object?>>? _decodeSnapshot(String raw, int expectedTurn) {
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map || decoded['version'] != 1) return null;
      final source = decoded['turns'];
      if (source is! List ||
          source.length != expectedTurn ||
          source.length > maxTurnsPerSession) {
        return null;
      }
      final turns = <Map<String, Object?>>[];
      final ids = <String>{};
      for (var index = 0; index < source.length; index++) {
        final value = source[index];
        if (value is! Map) return null;
        final id = value['id'];
        final sequence = value['sequence'];
        final input = value['userInput'];
        final narration = value['narration'];
        final createdAt = value['createdAt'];
        if (id is! String ||
            !_validId(id) ||
            !ids.add(id) ||
            sequence != index + 1 ||
            input is! String ||
            input.length > maxTurnInputLength ||
            narration is! String ||
            narration.isEmpty ||
            narration.length > maxNarrationLength ||
            createdAt is! String ||
            DateTime.tryParse(createdAt) == null) {
          return null;
        }
        turns.add(<String, Object?>{
          'id': id,
          'sequence': sequence,
          'userInput': input,
          'narration': narration,
          'createdAt': createdAt,
        });
      }
      return turns;
    } on FormatException {
      return null;
    }
  }

  bool _validRules(List<TheaterStyleRule> rules) {
    if (rules.isEmpty || rules.length > maxPresetRules) return false;
    var totalLength = 0;
    for (final rule in rules) {
      totalLength += rule.pattern.length + rule.replacement.length;
      if (rule.pattern.isEmpty ||
          rule.pattern.length > maxPatternLength ||
          rule.replacement.length > maxReplacementLength ||
          totalLength > maxPresetSourceLength) {
        return false;
      }
      try {
        RegExp(rule.pattern);
      } on FormatException {
        return false;
      }
    }
    return true;
  }

  Future<Result<Map<String, Object?>>> _presetView(
    Map<String, Object?> row,
  ) async {
    final content = await _presetContent(row);
    if (content.isErr) return Err(content.failureOrNull!);
    return Ok(<String, Object?>{
      'id': row['id'],
      'name': content.value.name,
      'rules': <Map<String, Object?>>[
        for (final rule in content.value.rules) rule.toJson(),
      ],
      'status': row['status'],
      'createdAt': row['created_at'],
      'reviewedAt': row['reviewed_at'],
    });
  }

  Future<Result<({String name, List<TheaterStyleRule> rules})>> _presetContent(
    Map<String, Object?> row,
  ) async {
    final id = row['id']! as String;
    final owner = row['owner_account_id']! as String;
    final decrypted = _cipher.decrypt(
      row['content']! as String,
      aad: _presetAad(owner, id),
    );
    if (decrypted.isErr) return _storedCorrupt();
    try {
      final decoded = jsonDecode(decrypted.value);
      if (decoded is! Map) return _storedCorrupt();
      final name = decoded['name'];
      final rawRules = decoded['rules'];
      if (name is! String || rawRules is! List) return _storedCorrupt();
      final rules = <TheaterStyleRule>[];
      for (final raw in rawRules) {
        if (raw is! Map ||
            raw.length != 2 ||
            raw['pattern'] is! String ||
            raw['replacement'] is! String) {
          return _storedCorrupt();
        }
        rules.add(
          TheaterStyleRule(
            pattern: raw['pattern']! as String,
            replacement: raw['replacement']! as String,
          ),
        );
      }
      if (name.trim().isEmpty ||
          name.length > maxPresetNameLength ||
          !_validRules(rules)) {
        return _storedCorrupt();
      }
      return Ok((
        name: name,
        rules: List<TheaterStyleRule>.unmodifiable(rules),
      ));
    } on FormatException {
      return _storedCorrupt();
    }
  }

  String _expandReplacement(String replacement, Match match) =>
      replacement.replaceAllMapped(RegExp(r'\$([0-9]+)'), (reference) {
        final group = int.parse(reference.group(1)!);
        if (group > match.groupCount) return '';
        return match.group(group) ?? '';
      });

  String _excerpt(String value) => value.length <= maxHighlightExcerptLength
      ? value
      : '${value.substring(0, maxHighlightExcerptLength)}…';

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
        targetKind: 'theater',
        targetId: targetId,
        meta: meta,
      ),
    );
  }

  String _scriptAad(String owner, String id, String field) =>
      'theater_scripts:$field:$owner:$id';

  String _turnAad(String owner, String id, String field) =>
      'theater_turns:$field:$owner:$id';

  String _saveAad(String owner, String id) =>
      'theater_saves:snapshot:$owner:$id';

  String _highlightAad(String owner, String id) =>
      'theater_highlights:content:$owner:$id';

  String _presetAad(String owner, String id) =>
      'theater_style_presets:content:$owner:$id';
}
