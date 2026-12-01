/// CR-10 记忆博物馆宿主权威服务。
///
/// AI 通过 [proposeByAi] 提交可信内部提议，owner 批准后才上墙；owner 自己提议
/// 表示本人已作出决定，因此直接 onWall。墙面只读 onWall，并按查看者执行隐私过滤。
///
/// 明确缺口：宿主尚无生产记忆/相册授权源。`sourceConfirmed` 只是可信调用方或
/// 本人提交的声明，本片只持久化 sourceRef 与该标记，无法验证“双方确认”；视图
/// 另以 `sourceAuthorizationVerified=false` 防止把声明误当成宿主已核验事实。
library;

import 'dart:convert';
import 'dart:math';

import 'package:jingyu_core/jingyu_core.dart';

import '../../audit/audit_log.dart';
import '../../storage/cipher.dart';
import '../../storage/database.dart';

/// 墙面查看视角；HTTP 路由只暴露 owner，AI 视角仅供可信内部调用与测试。
enum MuseumViewer { owner, ai }

/// 记忆博物馆 SQL 服务。
final class MuseumService {
  MuseumService({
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

  static const Set<String> sourceKinds = {'memory', 'album', 'moment'};
  static const Set<String> privacyLevels = {'ownerOnly', 'both'};
  static const int maxCaptionLength = 1000;
  static const int listLimit = 100;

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

  /// 可信 AI 内部调用入口；HTTP 不暴露 AI 身份，也不接受 proposedBy=ai。
  Future<Result<Map<String, Object?>>> proposeByAi({
    required String ownerAccountId,
    required String aiAccountId,
    required String sourceKind,
    required String sourceId,
    required bool sourceConfirmed,
    required String caption,
    required String privacy,
  }) => _propose(
    ownerAccountId: ownerAccountId,
    aiAccountId: aiAccountId,
    sourceKind: sourceKind,
    sourceId: sourceId,
    sourceConfirmed: sourceConfirmed,
    caption: caption,
    privacy: privacy,
    proposedBy: 'ai',
  );

  /// owner 自己策展即本人直接决定，无需再制造一条待本人批准的候选。
  Future<Result<Map<String, Object?>>> proposeByOwner({
    required String ownerAccountId,
    required String aiAccountId,
    required String sourceKind,
    required String sourceId,
    required bool sourceConfirmed,
    required String caption,
    required String privacy,
  }) => _propose(
    ownerAccountId: ownerAccountId,
    aiAccountId: aiAccountId,
    sourceKind: sourceKind,
    sourceId: sourceId,
    sourceConfirmed: sourceConfirmed,
    caption: caption,
    privacy: privacy,
    proposedBy: 'owner',
  );

  Future<Result<Map<String, Object?>>> _propose({
    required String ownerAccountId,
    required String aiAccountId,
    required String sourceKind,
    required String sourceId,
    required bool sourceConfirmed,
    required String caption,
    required String privacy,
    required String proposedBy,
  }) async {
    final normalizedCaption = caption.trim();
    if (!_validId(ownerAccountId) ||
        !_validId(aiAccountId) ||
        !sourceKinds.contains(sourceKind) ||
        !_validId(sourceId) ||
        !sourceConfirmed ||
        normalizedCaption.isEmpty ||
        normalizedCaption.length > maxCaptionLength ||
        !privacyLevels.contains(privacy)) {
      return _invalid('Invalid or unconfirmed museum exhibit');
    }
    final id = _newId();
    if (!_validId(id)) return _invalid('Invalid generated exhibit id');
    return _database.transaction((tx) async {
      if (!await _ensureOwned(tx, ownerAccountId, aiAccountId)) {
        return _notFound();
      }
      final now = clock.now().toUtc().toIso8601String();
      final direct = proposedBy == 'owner';
      await tx.execute(
        '''INSERT INTO museum_exhibits
        (id,owner_account_id,ai_account_id,source_kind,source_id,source_ref,
         source_confirmed,proposed_by,caption,privacy,status,created_at,
         approved_at,removed_at)
        VALUES(?,?,?,?,?,?,1,?,?,?,?,?,?,NULL)''',
        [
          id,
          ownerAccountId,
          aiAccountId,
          sourceKind,
          sourceId,
          '$sourceKind:$sourceId',
          proposedBy,
          _cipher.encrypt(
            normalizedCaption,
            aad: _captionAad(ownerAccountId, aiAccountId, id),
          ),
          privacy,
          direct ? 'onWall' : 'proposed',
          now,
          direct ? now : null,
        ],
      );
      await _audit(
        tx,
        actorId: direct ? ownerAccountId : aiAccountId,
        action: 'museum.propose',
        targetId: id,
        meta: {
          'aiAccountId': aiAccountId,
          'proposedBy': proposedBy,
          'privacy': privacy,
        },
      );
      final row = (await tx.query('SELECT * FROM museum_exhibits WHERE id=?', [
        id,
      ])).single;
      return _render(row);
    });
  }

  /// owner 管理列表含 proposed/onWall/removed；AI 无此管理视角。
  Future<Result<List<Map<String, Object?>>>> listExhibits({
    required String ownerAccountId,
    required String aiAccountId,
  }) async {
    if (!_validId(ownerAccountId) || !_validId(aiAccountId)) {
      return _invalid('Invalid museum list input');
    }
    return _database.transaction((tx) async {
      if (!await _ensureOwned(tx, ownerAccountId, aiAccountId)) {
        return _notFound();
      }
      final rows = await tx.query(
        'SELECT * FROM museum_exhibits WHERE owner_account_id=? '
        'AND ai_account_id=? ORDER BY created_at DESC,rowid DESC LIMIT ?',
        [ownerAccountId, aiAccountId, listLimit],
      );
      return _renderList(rows);
    });
  }

  /// 按 owner/AI 视角读墙面。ownerOnly 永不出现在 AI 视角；双方只看 onWall。
  Future<Result<List<Map<String, Object?>>>> listWallFor({
    required String ownerAccountId,
    required String aiAccountId,
    required MuseumViewer viewer,
  }) async {
    if (!_validId(ownerAccountId) || !_validId(aiAccountId)) {
      return _invalid('Invalid museum wall input');
    }
    return _database.transaction((tx) async {
      if (!await _ensureOwned(tx, ownerAccountId, aiAccountId)) {
        return _notFound();
      }
      final privacyWhere = viewer == MuseumViewer.owner
          ? ''
          : "AND privacy='both'";
      final rows = await tx.query(
        'SELECT * FROM museum_exhibits WHERE owner_account_id=? '
        "AND ai_account_id=? AND status='onWall' $privacyWhere "
        'ORDER BY created_at ASC,rowid ASC LIMIT ?',
        [ownerAccountId, aiAccountId, listLimit],
      );
      return _renderList(rows);
    });
  }

  /// 仅 AI 的 proposed 候选可以由 owner 批准；撤下/已上墙均不能重复批准。
  Future<Result<Map<String, Object?>>> approve({
    required String ownerAccountId,
    required String exhibitId,
  }) async {
    if (!_validId(ownerAccountId) || !_validId(exhibitId)) {
      return _invalid('Invalid museum approval');
    }
    return _database.transaction((tx) async {
      final row = await _ownedExhibit(tx, ownerAccountId, exhibitId);
      if (row == null) return _notFound();
      if (row['status'] != 'proposed' || row['proposed_by'] != 'ai') {
        return _conflict('Exhibit is not an AI proposal awaiting approval');
      }
      if (row['source_confirmed'] != 1) {
        return _conflict('Exhibit source is not confirmed');
      }
      final now = clock.now().toUtc().toIso8601String();
      await tx.execute(
        "UPDATE museum_exhibits SET status='onWall',approved_at=? "
        "WHERE id=? AND status='proposed'",
        [now, exhibitId],
      );
      await _audit(
        tx,
        actorId: ownerAccountId,
        action: 'museum.approve',
        targetId: exhibitId,
      );
      return _render(
        (await tx.query('SELECT * FROM museum_exhibits WHERE id=?', [
          exhibitId,
        ])).single,
      );
    });
  }

  /// 仅已上墙展品可撤下；removed 不再出现在任何墙面视角。
  Future<Result<Map<String, Object?>>> remove({
    required String ownerAccountId,
    required String exhibitId,
  }) async {
    if (!_validId(ownerAccountId) || !_validId(exhibitId)) {
      return _invalid('Invalid museum removal');
    }
    return _database.transaction((tx) async {
      final row = await _ownedExhibit(tx, ownerAccountId, exhibitId);
      if (row == null) return _notFound();
      if (row['status'] != 'onWall') {
        return _conflict('Only an on-wall exhibit can be removed');
      }
      final now = clock.now().toUtc().toIso8601String();
      await tx.execute(
        "UPDATE museum_exhibits SET status='removed',removed_at=? WHERE id=?",
        [now, exhibitId],
      );
      await _audit(
        tx,
        actorId: ownerAccountId,
        action: 'museum.remove',
        targetId: exhibitId,
      );
      return _render(
        (await tx.query('SELECT * FROM museum_exhibits WHERE id=?', [
          exhibitId,
        ])).single,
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

  Future<Map<String, Object?>?> _ownedExhibit(
    Tx tx,
    String owner,
    String exhibitId,
  ) async {
    final rows = await tx.query(
      '''SELECT e.* FROM museum_exhibits e
      JOIN account ai ON ai.id=e.ai_account_id AND ai.kind='ai' AND ai.disabled=0
      JOIN ai_operator o ON o.ai_id=e.ai_account_id AND o.operator_id=?
      JOIN account h ON h.id=o.operator_id AND h.kind='human' AND h.disabled=0
      WHERE e.id=? AND e.owner_account_id=?''',
      [owner, exhibitId, owner],
    );
    return rows.isEmpty ? null : rows.single;
  }

  Result<List<Map<String, Object?>>> _renderList(
    List<Map<String, Object?>> rows,
  ) {
    final items = <Map<String, Object?>>[];
    for (final row in rows) {
      final rendered = _render(row);
      if (rendered.isErr) return Err(rendered.failureOrNull!);
      items.add(rendered.value);
    }
    return Ok(List<Map<String, Object?>>.unmodifiable(items));
  }

  Result<Map<String, Object?>> _render(Map<String, Object?> row) {
    final id = row['id']! as String;
    final owner = row['owner_account_id']! as String;
    final ai = row['ai_account_id']! as String;
    final caption = _cipher.decrypt(
      row['caption']! as String,
      aad: _captionAad(owner, ai, id),
    );
    if (caption.isErr) {
      return err(FailureCode.internal, 'Stored exhibit cannot be decoded');
    }
    return Ok(<String, Object?>{
      'id': id,
      'ownerAccountId': owner,
      'aiAccountId': ai,
      'sourceKind': row['source_kind'],
      'sourceId': row['source_id'],
      'sourceRef': row['source_ref'],
      'sourceConfirmed': row['source_confirmed'] == 1,
      'sourceAuthorizationVerified': false,
      'proposedBy': row['proposed_by'],
      'caption': caption.value,
      'privacy': row['privacy'],
      'status': row['status'],
      'createdAt': row['created_at'],
      'approvedAt': row['approved_at'],
      'removedAt': row['removed_at'],
    });
  }

  String _captionAad(String owner, String ai, String exhibitId) =>
      'museum_exhibits:caption:$owner:$ai:$exhibitId';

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
        targetKind: 'museum_exhibit',
        targetId: targetId,
        meta: meta,
      ),
    );
  }
}
