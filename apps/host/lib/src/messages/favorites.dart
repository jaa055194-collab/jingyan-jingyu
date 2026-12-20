import 'dart:convert';
import 'dart:math';

import 'package:jingyu_core/jingyu_core.dart';

import '../storage/cipher.dart';
import '../storage/database.dart';
import 'favorite_blind_index.dart';
import 'searchable_text.dart';

/// Live server-side history boundary. Null denies access before any source decrypt.
typedef FavoriteVisibility =
    Future<int?> Function(String ownerAccountId, String conversationId);

/// Owner-private favorites. User-authored text/link/file metadata is encrypted.
/// Message favorites store references only, and require current source visibility
/// on creation, listing and search; edits/recalls cannot leave readable snapshots.
class FavoritesService {
  FavoritesService({
    required Database database,
    required ColumnCipher cipher,
    this.clock = const SystemClock(),
    String Function()? newId,
    FavoriteBlindIndexService? blind,
  }) : _database = database,
       _cipher = cipher,
       _newId = newId ?? _randomId,
       _blind = blind;

  final Database _database;
  final ColumnCipher _cipher;
  final Clock clock;
  final String Function() _newId;

  /// Optional favorite-specific blind index. When present, search takes token
  /// candidates first, then falls back to a bounded scan to preserve exact
  /// substring recall (the same blind-then-scan semantics as message search).
  final FavoriteBlindIndexService? _blind;
  static const _kinds = {'text', 'message', 'link', 'file'};

  static String _randomId() {
    final random = Random.secure();
    return base64UrlEncode(List.generate(24, (_) => random.nextInt(256)));
  }

  bool _validId(String id) {
    try {
      validateId(id);
      return true;
    } on FormatException {
      return false;
    }
  }

  Future<Result<Map<String, Object?>>> add({
    required String ownerAccountId,
    required String kind,
    String? messageId,
    String? conversationId,
    String? title,
    String? content,
    List<String>? tags,
    String? note,
    FavoriteVisibility? firstVisibleSeq,
  }) async {
    if (!_validId(ownerAccountId) ||
        !_kinds.contains(kind) ||
        (title != null && title.length > 500) ||
        (content != null && content.length > 65536) ||
        (note != null && note.length > 2000) ||
        (tags != null && tags.length > 20) ||
        (tags != null &&
            tags.any((t) => t.trim().isEmpty || t.length > 50))) {
      return err(FailureCode.invalidArgument, 'Invalid favorite');
    }
    int? first;
    if (kind == 'message') {
      if (messageId == null ||
          conversationId == null ||
          !_validId(messageId) ||
          !_validId(conversationId) ||
          content != null) {
        return err(FailureCode.invalidArgument, 'Message reference required');
      }
      first = await firstVisibleSeq?.call(ownerAccountId, conversationId);
      if (first == null) return err(FailureCode.notFound, 'Not visible');
    } else if (messageId != null ||
        conversationId != null ||
        content == null ||
        content.trim().isEmpty) {
      return err(FailureCode.invalidArgument, 'Content required');
    }
    final id = validateId(_newId(), kind: 'favorite');
    final result = await _database.transaction((tx) async {
      if (kind == 'message') {
        final source = await tx.query(
          'SELECT seq, recalled_at FROM messages WHERE conversation_id = ? AND message_id = ?',
          [conversationId, messageId],
        );
        if (source.isEmpty ||
            source.single['recalled_at'] != null ||
            (source.single['seq'] as int) < first!) {
          return err<Map<String, Object?>>(FailureCode.notFound, 'Not visible');
        }
      }
      await tx.execute(
        '''
INSERT INTO favorites(id, owner_account_id, kind, message_id, conversation_id, title, content, tags, note, created_at)
VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
''',
        [
          id,
          ownerAccountId,
          kind,
          messageId,
          conversationId,
          title == null
              ? null
              : _cipher.encrypt(
                  title,
                  aad: 'favorites:title:$ownerAccountId:$id',
                ),
          kind == 'message'
              ? null
              : _cipher.encrypt(
                  content!,
                  aad: 'favorites:content:$ownerAccountId:$id',
                ),
          tags == null
              ? null
              : _cipher.encrypt(
                  jsonEncode([for (final t in tags) t.trim()]),
                  aad: 'favorites:tags:$ownerAccountId:$id',
                ),
          note == null
              ? null
              : _cipher.encrypt(
                  note,
                  aad: 'favorites:note:$ownerAccountId:$id',
                ),
          clock.now().toUtc().toIso8601String(),
        ],
      );
      return Ok<Map<String, Object?>>({
        'id': id,
        'kind': kind,
        'title': title,
      });
    });
    // Index after the row commits: a message favorite indexes its title only,
    // because its body is the live source and must not be copied into the index.
    final blind = _blind;
    if (blind != null && result.isOk) {
      final tagText = tags == null ? '' : tags.join(' ');
      final searchable = kind == 'message'
          ? '${title ?? ''} $tagText ${note ?? ''}'
          : '${title ?? ''} ${content!} $tagText ${note ?? ''}';
      try {
        await blind.indexFavorite(
          favoriteId: id,
          ownerAccountId: ownerAccountId,
          text: searchable,
        );
      } catch (_) {
        // Indexing must not fail an accepted favorite; search can still scan.
      }
    }
    return result;
  }

  Future<Result<List<Map<String, Object?>>>> list({
    required String ownerAccountId,
    FavoriteVisibility? firstVisibleSeq,
  }) => _read(ownerAccountId, firstVisibleSeq: firstVisibleSeq);

  Future<Result<void>> remove({
    required String ownerAccountId,
    required String favoriteId,
  }) async {
    final Result<void> result = await _database.transaction((tx) async {
      final rows = await tx.query(
        'SELECT id FROM favorites WHERE id = ? AND owner_account_id = ?',
        [favoriteId, ownerAccountId],
      );
      if (rows.isEmpty) return err(FailureCode.notFound, 'Not found');
      await tx.execute(
        'DELETE FROM favorites WHERE id = ? AND owner_account_id = ?',
        [favoriteId, ownerAccountId],
      );
      return const Ok<void>(null);
    });
    if (result.isOk) {
      final blind = _blind;
      if (blind != null) {
        try {
          await blind.removeFavorite(favoriteId);
        } catch (_) {}
      }
    }
    return result;
  }

  /// 更新收藏的标签与备注（整体替换；null 表示清空）。仅本人可改。
  Future<Result<Map<String, Object?>>> updateMeta({
    required String ownerAccountId,
    required String favoriteId,
    required List<String>? tags,
    required String? note,
  }) async {
    if (!_validId(ownerAccountId) ||
        !_validId(favoriteId) ||
        (note != null && note.length > 2000) ||
        (tags != null && tags.length > 20) ||
        (tags != null && tags.any((t) => t.trim().isEmpty || t.length > 50))) {
      return err(FailureCode.invalidArgument, 'Invalid favorite metadata');
    }
    final updated = await _database.transaction((tx) async {
      final rows = await tx.query(
        'SELECT id FROM favorites WHERE id = ? AND owner_account_id = ?',
        [favoriteId, ownerAccountId],
      );
      if (rows.isEmpty) return err(FailureCode.notFound, 'Not found');
      await tx.execute(
        'UPDATE favorites SET tags = ?, note = ? WHERE id = ? AND owner_account_id = ?',
        [
          tags == null
              ? null
              : _cipher.encrypt(
                  jsonEncode([for (final t in tags) t.trim()]),
                  aad: 'favorites:tags:$ownerAccountId:$favoriteId',
                ),
          note == null
              ? null
              : _cipher.encrypt(
                  note,
                  aad: 'favorites:note:$ownerAccountId:$favoriteId',
                ),
          favoriteId,
          ownerAccountId,
        ],
      );
      return const Ok<void>(null);
    });
    if (updated.isErr) return Err(updated.failureOrNull!);
    final blind = _blind;
    if (blind != null) {
      try {
        await _reindex(ownerAccountId, favoriteId, tags, note);
      } catch (_) {
        // Reindex is best-effort; scan fallback keeps search correct.
      }
    }
    return Ok({
      'id': favoriteId,
      'tags': tags == null ? null : [for (final t in tags) t.trim()],
      'note': note,
    });
  }

  Future<void> _reindex(
    String ownerAccountId,
    String favoriteId,
    List<String>? tags,
    String? note,
  ) async {
    final blind = _blind;
    if (blind == null) return;
    final rows = await _database.query(
      'SELECT * FROM favorites WHERE id = ? AND owner_account_id = ?',
      [favoriteId, ownerAccountId],
    );
    if (rows.isEmpty) return;
    final row = rows.single;
    var text = '';
    if (row['title'] != null) {
      final decoded = _cipher.decrypt(
        row['title'] as String,
        aad: 'favorites:title:$ownerAccountId:$favoriteId',
      );
      if (decoded.isOk) text += decoded.value;
    }
    if (row['kind'] != 'message' && row['content'] != null) {
      final decoded = _cipher.decrypt(
        row['content'] as String,
        aad: 'favorites:content:$ownerAccountId:$favoriteId',
      );
      if (decoded.isOk) text += ' ${decoded.value}';
    }
    final tagText = tags == null ? '' : tags.join(' ');
    text += ' $tagText ${note ?? ''}';
    await blind.indexFavorite(
      favoriteId: favoriteId,
      ownerAccountId: ownerAccountId,
      text: text,
    );
  }

  Future<Result<List<Map<String, Object?>>>> search({
    required String ownerAccountId,
    required String query,
    int limit = 50,
    FavoriteVisibility? firstVisibleSeq,
  }) async {
    if (query.trim().isEmpty ||
        query.length > 200 ||
        limit < 1 ||
        limit > 100) {
      return err(FailureCode.invalidArgument, 'Invalid query');
    }
    final needle = query.toLowerCase();
    final hits = <Map<String, Object?>>[];
    final seen = <String>{};

    // Blind-index candidates first (each is still decrypted and re-verified).
    final blind = _blind;
    if (blind != null && FavoriteBlindIndexService.tokensFor(query).isNotEmpty) {
      final candidates = await blind.candidates(
        ownerAccountId: ownerAccountId,
        query: query,
      );
      if (candidates.isErr) return Err(candidates.failureOrNull!);
      for (final favoriteId in candidates.value) {
        if (hits.length >= limit) break;
        if (!seen.add(favoriteId)) continue;
        final rendered = await _renderById(
          ownerAccountId,
          favoriteId,
          firstVisibleSeq,
        );
        if (rendered.isErr) return Err(rendered.failureOrNull!);
        final entry = rendered.value;
        if (entry == null) continue;
        if (!entry.matchText.contains(needle)) continue;
        entry.item['mode'] = 'blind';
        hits.add(entry.item);
      }
    }

    // Scan fallback preserves exact substring recall (token indexes cannot match
    // arbitrary substrings such as part of a Latin word or single characters).
    final rows = await _database.query(
      'SELECT * FROM favorites WHERE owner_account_id = ? ORDER BY rowid',
      [ownerAccountId],
    );
    for (final row in rows) {
      if (hits.length >= limit) break;
      final id = row['id'] as String;
      if (!seen.add(id)) continue;
      final rendered = await _render(row, ownerAccountId, firstVisibleSeq);
      if (rendered.isErr) return Err(rendered.failureOrNull!);
      final entry = rendered.value;
      if (entry == null) continue;
      if (!entry.matchText.contains(needle)) continue;
      entry.item['mode'] = 'scan';
      hits.add(entry.item);
    }
    return Ok(hits);
  }

  /// 分页收藏搜索（R3/M4 FR-17）：按 `created_at DESC, id DESC` 稳定键集分页，
  /// 带 kind/tag/from/to 筛选；每页最多扫描 [maxScanBatches] × [scanBatchSize]
  /// 行，未查完时返回稳定位置由调用方签名进游标，避免扫描回退一次读完全部
  /// 收藏。盲索引只用于标记命中来源 `mode`（blind/scan），排序与完整性始终由
  /// 键集扫描保证；每条命中仍实时复核原消息可见性（撤回/编辑/退群即失效）。
  Future<Result<Map<String, Object?>>> searchPage({
    required String ownerAccountId,
    required String query,
    int limit = 50,
    String? kind,
    String? tag,
    DateTime? from,
    DateTime? to,
    Map<String, Object?>? after,
    FavoriteVisibility? firstVisibleSeq,
  }) async {
    if (query.trim().isEmpty ||
        query.length > 200 ||
        limit < 1 ||
        limit > 100 ||
        (kind != null && !_kinds.contains(kind))) {
      return err(FailureCode.invalidArgument, 'Invalid query');
    }
    try {
      validateId(ownerAccountId, kind: 'account');
    } on FormatException {
      return err(FailureCode.invalidArgument, 'invalid owner id');
    }
    final normalizedTag = tag?.trim().toLowerCase();
    if (normalizedTag != null && normalizedTag.isEmpty) {
      return err(FailureCode.invalidArgument, 'Invalid tag');
    }
    final fromIso = from?.toUtc().toIso8601String();
    final toIso = to?.toUtc().toIso8601String();
    String? positionCreatedAt;
    String? positionId;
    if (after != null) {
      final c = after['c'];
      final i = after['i'];
      if (c is! String || i is! String || c.isEmpty || i.isEmpty) {
        return err(FailureCode.invalidArgument, 'bad cursor');
      }
      positionCreatedAt = c;
      positionId = i;
    }
    final needle = query.toLowerCase();
    // Blind candidates only decide the reported mode; ordering/completeness
    // always come from the keyset scan below.
    final candidateIds = <String>{};
    final blind = _blind;
    if (blind != null &&
        FavoriteBlindIndexService.tokensFor(query).isNotEmpty) {
      final candidates = await blind.candidates(
        ownerAccountId: ownerAccountId,
        query: query,
      );
      if (candidates.isErr) return Err(candidates.failureOrNull!);
      candidateIds.addAll(candidates.value);
    }
    final hits = <Map<String, Object?>>[];
    var budget = maxScanBatches;
    var exhausted = false;

    Map<String, Object?>? position() =>
        positionCreatedAt == null || positionId == null
            ? null
            : {'c': positionCreatedAt, 'i': positionId};

    while (budget > 0) {
      final clauses = <String>['owner_account_id = ?'];
      final args = <Object?>[ownerAccountId];
      if (kind != null) {
        clauses.add('kind = ?');
        args.add(kind);
      }
      if (fromIso != null) {
        clauses.add('created_at >= ?');
        args.add(fromIso);
      }
      if (toIso != null) {
        clauses.add('created_at <= ?');
        args.add(toIso);
      }
      if (positionCreatedAt != null && positionId != null) {
        clauses.add('(created_at < ? OR (created_at = ? AND id < ?))');
        args.addAll([positionCreatedAt, positionCreatedAt, positionId]);
      }
      args.add(scanBatchSize);
      final rows = await _database.query(
        'SELECT * FROM favorites WHERE ${clauses.join(' AND ')} '
        'ORDER BY created_at DESC, id DESC LIMIT ?',
        args,
      );
      budget--;
      if (rows.isEmpty) {
        exhausted = true;
        break;
      }
      for (final row in rows) {
        final rowId = row['id'] as String;
        final rowCreatedAt = row['created_at'] as String;
        positionCreatedAt = rowCreatedAt;
        positionId = rowId;
        final rendered = await _render(row, ownerAccountId, firstVisibleSeq);
        if (rendered.isErr) return Err(rendered.failureOrNull!);
        final entry = rendered.value;
        if (entry == null) continue;
        if (normalizedTag != null) {
          final tags = entry.item['tags'];
          if (tags is! List ||
              !tags.any(
                (value) =>
                    value is String && value.toLowerCase() == normalizedTag,
              )) {
            continue;
          }
        }
        if (!entry.matchText.contains(needle)) continue;
        entry.item['mode'] = candidateIds.contains(rowId) ? 'blind' : 'scan';
        hits.add(entry.item);
        if (hits.length >= limit) {
          final more = await _hasRowsAfter(
            ownerAccountId: ownerAccountId,
            kind: kind,
            fromIso: fromIso,
            toIso: toIso,
            createdAt: rowCreatedAt,
            id: rowId,
          );
          return Ok({
            'hits': hits,
            'hasMore': more,
            'position': more ? position() : null,
          });
        }
      }
      if (rows.length < scanBatchSize) {
        exhausted = true;
        break;
      }
    }
    if (hits.length >= limit) {
      final pos = position();
      final more =
          pos != null &&
          await _hasRowsAfter(
            ownerAccountId: ownerAccountId,
            kind: kind,
            fromIso: fromIso,
            toIso: toIso,
            createdAt: pos['c']! as String,
            id: pos['i']! as String,
          );
      return Ok({'hits': hits, 'hasMore': more, 'position': more ? pos : null});
    }
    if (!exhausted) {
      // Work budget exhausted before the scan finished.
      final pos = position();
      final more =
          pos != null &&
          await _hasRowsAfter(
            ownerAccountId: ownerAccountId,
            kind: kind,
            fromIso: fromIso,
            toIso: toIso,
            createdAt: pos['c']! as String,
            id: pos['i']! as String,
          );
      return Ok({'hits': hits, 'hasMore': more, 'position': more ? pos : null});
    }
    return Ok({'hits': hits, 'hasMore': false, 'position': null});
  }

  /// 分页扫描的单批行数与每请求批数预算（与消息搜索的 20 页 × 200 同量级）。
  static const int scanBatchSize = 200;
  static const int maxScanBatches = 20;

  Future<bool> _hasRowsAfter({
    required String ownerAccountId,
    String? kind,
    String? fromIso,
    String? toIso,
    required String createdAt,
    required String id,
  }) async {
    final clauses = <String>[
      'owner_account_id = ?',
      '(created_at < ? OR (created_at = ? AND id < ?))',
    ];
    final args = <Object?>[ownerAccountId, createdAt, createdAt, id];
    if (kind != null) {
      clauses.add('kind = ?');
      args.add(kind);
    }
    if (fromIso != null) {
      clauses.add('created_at >= ?');
      args.add(fromIso);
    }
    if (toIso != null) {
      clauses.add('created_at <= ?');
      args.add(toIso);
    }
    final rows = await _database.query(
      'SELECT 1 FROM favorites WHERE ${clauses.join(' AND ')} LIMIT 1',
      args,
    );
    return rows.isNotEmpty;
  }

  Future<Result<List<Map<String, Object?>>>> _read(
    String ownerAccountId, {
    String? query,
    int? limit,
    FavoriteVisibility? firstVisibleSeq,
  }) async {
    final rows = await _database.query(
      'SELECT * FROM favorites WHERE owner_account_id = ? ORDER BY rowid',
      [ownerAccountId],
    );
    final needle = query?.toLowerCase();
    final items = <Map<String, Object?>>[];
    for (final row in rows) {
      if (limit != null && items.length >= limit) break;
      final rendered = await _render(row, ownerAccountId, firstVisibleSeq);
      if (rendered.isErr) return Err(rendered.failureOrNull!);
      final entry = rendered.value;
      if (entry == null) continue;
      if (needle != null && !entry.matchText.contains(needle)) continue;
      items.add(entry.item);
    }
    return Ok(items);
  }

  /// 按 id 读一行再渲染（用于盲索引候选，数量少）。
  Future<Result<_Rendered?>> _renderById(
    String ownerAccountId,
    String favoriteId,
    FavoriteVisibility? firstVisibleSeq,
  ) async {
    final rows = await _database.query(
      'SELECT * FROM favorites WHERE id = ? AND owner_account_id = ?',
      [favoriteId, ownerAccountId],
    );
    if (rows.isEmpty) return const Ok(null);
    return _render(rows.single, ownerAccountId, firstVisibleSeq);
  }

  /// 渲染一条收藏为对外结构；返回 Ok(null) 表示当前不可见（应跳过），
  /// 返回 Err 表示存储密文损坏（失败关闭，不返回部分数据）。
  ///
  /// [matchText] 是用户可见字段的匹配文本：消息引用收藏取原消息的可见正文
  /// （`searchableMessageText`），不再对 `jsonEncode(body)` 的键名做匹配。
  Future<Result<_Rendered?>> _render(
    Map<String, Object?> row,
    String ownerAccountId,
    FavoriteVisibility? firstVisibleSeq,
  ) async {
    final favoriteId = row['id'] as String;
    String? content;
    var visibleContent = '';
    if (row['kind'] == 'message') {
      final conv = row['conversation_id'] as String;
      final first = await firstVisibleSeq?.call(ownerAccountId, conv);
      if (first == null) return const Ok(null);
      final source = await _database.query(
        'SELECT body, seq, recalled_at, kind FROM messages '
        'WHERE conversation_id = ? AND message_id = ?',
        [conv, row['message_id']],
      );
      if (source.isEmpty ||
          source.single['recalled_at'] != null ||
          (source.single['seq'] as int) < first) {
        return const Ok(null);
      }
      final decoded = _cipher.decrypt(
        source.single['body'] as String,
        aad: 'messages:body:${row['message_id']}',
      );
      if (decoded.isErr) {
        return err(FailureCode.internal, 'Stored favorite cannot be decoded');
      }
      try {
        final body = jsonDecode(decoded.value);
        if (body is! Map<String, dynamic>) {
          return err(FailureCode.internal, 'Invalid source body');
        }
        content = jsonEncode(body);
        visibleContent = searchableMessageText(
          source.single['kind'] as String,
          Map<String, Object?>.from(body),
        );
      } on FormatException {
        return err(FailureCode.internal, 'Invalid source body');
      }
    } else {
      final decoded = _cipher.decrypt(
        row['content'] as String,
        aad: 'favorites:content:$ownerAccountId:$favoriteId',
      );
      if (decoded.isErr) {
        return err(FailureCode.internal, 'Stored favorite cannot be decoded');
      }
      content = decoded.value;
      visibleContent = content;
    }
    String? title;
    if (row['title'] != null) {
      final decoded = _cipher.decrypt(
        row['title'] as String,
        aad: 'favorites:title:$ownerAccountId:$favoriteId',
      );
      if (decoded.isErr) {
        return err(FailureCode.internal, 'Stored favorite cannot be decoded');
      }
      title = decoded.value;
    }
    List<String>? tags;
    if (row['tags'] != null) {
      final decoded = _cipher.decrypt(
        row['tags'] as String,
        aad: 'favorites:tags:$ownerAccountId:$favoriteId',
      );
      if (decoded.isErr) {
        return err(FailureCode.internal, 'Stored favorite cannot be decoded');
      }
      try {
        final parsed = jsonDecode(decoded.value);
        if (parsed is List) {
          tags = [
            for (final tag in parsed)
              if (tag is String) tag,
          ];
        }
      } on FormatException {
        return err(FailureCode.internal, 'Invalid favorite tags');
      }
    }
    String? note;
    if (row['note'] != null) {
      final decoded = _cipher.decrypt(
        row['note'] as String,
        aad: 'favorites:note:$ownerAccountId:$favoriteId',
      );
      if (decoded.isErr) {
        return err(FailureCode.internal, 'Stored favorite cannot be decoded');
      }
      note = decoded.value;
    }
    final item = <String, Object?>{
      'id': favoriteId,
      'kind': row['kind'],
      'messageId': row['message_id'],
      'conversationId': row['conversation_id'],
      'title': title,
      'content': content,
      'tags': tags,
      'note': note,
      'createdAt': row['created_at'],
    };
    final matchText =
        '${title ?? ''} $visibleContent ${tags?.join(' ') ?? ''} ${note ?? ''}'
            .toLowerCase();
    return Ok(_Rendered(item, matchText));
  }
}

/// 一条收藏的渲染结果与可见匹配文本（内部使用，不进入响应）。
final class _Rendered {
  const _Rendered(this.item, this.matchText);

  final Map<String, Object?> item;
  final String matchText;
}
