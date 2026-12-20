import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';

import '../storage/cipher.dart';
import '../storage/database.dart';

/// 加密盲索引：只存 token 的 HMAC 与 message_id 映射，密钥用列加密保存。
///
/// 目的：在正文保持 AES-GCM 加密落库的前提下，为搜索提供候选集，避免全量解密。
/// 已知边界：存在 token 等值/频率泄露；不是明文 FTS，不支持任意子串与短语。
class BlindIndexService {
  BlindIndexService({required Database database, required ColumnCipher cipher})
    : _database = database,
      _cipher = cipher;

  final Database _database;
  final ColumnCipher _cipher;
  List<int>? _keyCache;

  static final RegExp _cjk = RegExp(r'[\u3400-\u4DBF\u4E00-\u9FFF]+');
  static final RegExp _latin = RegExp(r'[a-z0-9]+');

  /// 规范化分词：中文 unigram + bigram；英文/数字按连续词（≥2）。
  ///
  /// 单字入索引使「鲸」这类单字查询与 contains 语义一致；英文词内子串
  /// 仍由扫描回退覆盖（索引不保存任意英文子串）。
  static Set<String> tokensFor(String text) {
    final normalized = text.toLowerCase();
    final tokens = <String>{};
    for (final match in _cjk.allMatches(normalized)) {
      final run = match.group(0)!;
      for (var i = 0; i < run.length; i++) {
        tokens.add(run[i]);
        if (i + 1 < run.length) tokens.add(run.substring(i, i + 2));
      }
    }
    for (final match in _latin.allMatches(normalized)) {
      final word = match.group(0)!;
      if (word.length >= 2) tokens.add(word);
    }
    return tokens;
  }

  Future<Result<List<int>>> _key() async {
    final cached = _keyCache;
    if (cached != null) return Ok(cached);
    final rows = await _database.query(
      'SELECT sealed FROM search_index_key WHERE id = ?',
      ['primary'],
    );
    if (rows.isEmpty) {
      final random = Random.secure();
      final key = List<int>.generate(32, (_) => random.nextInt(256));
      final sealed = _cipher.encrypt(
        base64Encode(key),
        aad: 'search:index-key',
      );
      await _database.execute(
        'INSERT INTO search_index_key(id, sealed) VALUES (?, ?)',
        ['primary', sealed],
      );
      _keyCache = key;
      return Ok(key);
    }
    final decoded = _cipher.decrypt(
      rows.single['sealed'] as String,
      aad: 'search:index-key',
    );
    if (decoded.isErr) {
      return err(FailureCode.internal, 'search index key cannot be decoded');
    }
    final key = base64Decode(decoded.value);
    if (key.length != 32) {
      return err(FailureCode.internal, 'search index key is invalid');
    }
    _keyCache = key;
    return Ok(key);
  }

  Future<Result<String>> _hmac(String token) async {
    final key = await _key();
    if (key.isErr) return Err(key.failureOrNull!);
    final digest = Hmac(sha256, key.value).convert(utf8.encode(token));
    return Ok(base64UrlEncode(digest.bytes));
  }

  /// HMACs for [tokens] without exposing the index key.
  ///
  /// Hybrid recall runs its own scoped candidate query (owner/AI/conversation
  /// join in SQL) and only needs the token digests; equal-token and frequency
  /// leakage stays the same as the search blind index.
  Future<Result<List<String>>> tokenHmacs(Iterable<String> tokens) async {
    final result = <String>[];
    for (final token in tokens) {
      final hmac = await _hmac(token);
      if (hmac.isErr) return Err(hmac.failureOrNull!);
      result.add(hmac.value);
    }
    return Ok(result);
  }

  Future<Result<void>> indexMessage({
    required String messageId,
    required String conversationId,
    required Map<String, Object?> body,
  }) async {
    final tokens = tokensFor(jsonEncode(body));
    final hmacs = <String>[];
    for (final token in tokens) {
      final hmac = await _hmac(token);
      if (hmac.isErr) return Err(hmac.failureOrNull!);
      hmacs.add(hmac.value);
    }
    return _database.transaction((tx) async {
      await tx.execute(
        'DELETE FROM message_search_tokens WHERE message_id = ?',
        [messageId],
      );
      for (final hmac in hmacs) {
        await tx.execute(
          'INSERT OR IGNORE INTO message_search_tokens(message_id, conversation_id, token_hmac) VALUES (?, ?, ?)',
          [messageId, conversationId, hmac],
        );
      }
      return const Ok(null);
    });
  }

  Future<void> removeMessage(String messageId) => _database.execute(
    'DELETE FROM message_search_tokens WHERE message_id = ?',
    [messageId],
  );

  /// 查询匹配全部 token 的候选 message_id。
  Future<Result<List<String>>> candidates(String query) async {
    final tokens = tokensFor(query);
    if (tokens.isEmpty) return Ok(const <String>[]);
    final hmacs = <String>[];
    for (final token in tokens) {
      final hmac = await _hmac(token);
      if (hmac.isErr) return Err(hmac.failureOrNull!);
      hmacs.add(hmac.value);
    }
    final placeholders = List.filled(hmacs.length, '?').join(',');
    final rows = await _database.query(
      '''
SELECT message_id FROM message_search_tokens
WHERE token_hmac IN ($placeholders)
GROUP BY message_id
HAVING COUNT(DISTINCT token_hmac) = ?
''',
      [...hmacs, hmacs.length],
    );
    return Ok([for (final row in rows) row['message_id'] as String]);
  }

  /// 高频判定阈值：某个查询 token 的全局出现次数不超过该值时走锚点精确
  /// 召回；探测到的 token 全部超过该值时才走按 seq 推进的有界窗口。
  static const int highFrequencyThreshold = 500;

  /// 最多探测多少个 token 的出现次数来挑选锚点（优先探测更长的 token，
  /// 中文 bigram 通常比 unigram 更有选择性）。
  static const int _anchorProbeTokens = 8;

  /// 仅供测试观测：候选批实际读取的消息行数 / 走的路径。生产代码不读取。
  int debugRowsExamined = 0;
  int debugAnchorBatches = 0;
  int debugWindowBatches = 0;

  /// 会话内有界候选批：按 seq 升序返回 [afterSeq] 之后最多 [limit] 条窗口/
  /// 锚点内的候选；[CandidateBatch.lastSeq] 是这一批实际覆盖到的最后 seq。
  ///
  /// 旧的 `GROUP BY message_id HAVING COUNT(...)` 在高频 token 上会先聚合
  /// 全量候选再取前 200 条（10 万候选 P95≈250ms）。这里改为混合策略：
  /// * 低频：取最有选择性的 token 作「锚点」，经 `token_hmac` 索引直接定位
  ///   候选消息并按 seq 排序（稀疏命中仍可一跳直达，保留盲索引快速召回）；
  /// * 高频（探测到的 token 都很常见）：先按 seq 取 [limit] 条消息行窗口，
  ///   再在窗口内用主键索引校验全部 token，单批工作量只与窗口大小有关。
  /// 两种路径都按「实际扫描到的最后 seq」推进，因此稀疏命中、未索引消息
  /// （留给扫描阶段）与续查语义都不变。
  Future<Result<CandidateBatch>> candidatesInConversation({
    required String conversationId,
    required String query,
    required int afterSeq,
    required int limit,
  }) async {
    final tokens = tokensFor(query);
    if (tokens.isEmpty) {
      return Ok(
        CandidateBatch(
          candidates: const <Map<String, Object?>>[],
          lastSeq: afterSeq,
          exhausted: true,
          windowed: false,
        ),
      );
    }
    final hmacByToken = <String, String>{};
    for (final token in tokens) {
      final hmac = await _hmac(token);
      if (hmac.isErr) return Err(hmac.failureOrNull!);
      hmacByToken[token] = hmac.value;
    }
    final allHmacs = hmacByToken.values.toList(growable: false);
    // 探测最长（通常最有选择性）的若干 token，挑出现次数最少的一个作锚点。
    // 只探测有界数量的 token，避免长中文查询放大 COUNT 查询次数。
    final probe = tokens.toList()
      ..sort((a, b) {
        final byLength = b.length.compareTo(a.length);
        return byLength != 0 ? byLength : a.compareTo(b);
      });
    String? anchor;
    var best = highFrequencyThreshold + 1;
    for (final token in probe.take(_anchorProbeTokens)) {
      final rows = await _database.query(
        'SELECT COUNT(*) AS n FROM ('
        'SELECT 1 FROM message_search_tokens WHERE token_hmac = ? LIMIT ?'
        ')',
        [hmacByToken[token], highFrequencyThreshold + 1],
      );
      final count = rows.single['n'] as int;
      if (count < best) {
        best = count;
        anchor = token;
      }
      if (count == 0) break;
    }
    if (anchor != null && best <= highFrequencyThreshold) {
      return _anchorCandidates(
        conversationId: conversationId,
        anchorHmac: hmacByToken[anchor]!,
        allHmacs: allHmacs,
        afterSeq: afterSeq,
        limit: limit,
      );
    }
    return _windowCandidates(
      conversationId: conversationId,
      allHmacs: allHmacs,
      afterSeq: afterSeq,
      limit: limit,
    );
  }

  /// 低频锚点路径：先取锚点 token 命中的前 [limit] 条消息（经 hmac 索引），
  /// 再在内存里用 [allHmacs] 验证全部 token。锚点出现次数 ≤ 阈值，因此扫描量
  /// 有界且与全会话总量无关。
  Future<Result<CandidateBatch>> _anchorCandidates({
    required String conversationId,
    required String anchorHmac,
    required List<String> allHmacs,
    required int afterSeq,
    required int limit,
  }) async {
    final rows = await _database.query(
      '''
SELECT m.message_id, m.seq FROM messages m
JOIN message_search_tokens t ON t.message_id = m.message_id
  AND t.token_hmac = ?
WHERE m.conversation_id = ? AND m.seq > ?
ORDER BY m.seq LIMIT ?
''',
      [anchorHmac, conversationId, afterSeq, limit],
    );
    debugAnchorBatches++;
    debugRowsExamined += rows.length;
    if (rows.isEmpty) {
      return Ok(
        CandidateBatch(
          candidates: const <Map<String, Object?>>[],
          lastSeq: afterSeq,
          exhausted: true,
          windowed: false,
        ),
      );
    }
    final lastSeq = rows.last['seq'] as int;
    final matched = await _matchingIds(
      [for (final row in rows) row['message_id'] as String],
      allHmacs,
    );
    return Ok(
      CandidateBatch(
        candidates: <Map<String, Object?>>[
          for (final row in rows)
            if (matched.contains(row['message_id']))
              <String, Object?>{
                'messageId': row['message_id'] as String,
                'seq': row['seq'] as int,
              },
        ],
        lastSeq: lastSeq,
        exhausted: rows.length < limit,
        windowed: false,
      ),
    );
  }

  /// 高频窗口路径：先按 seq 取 [limit] 条消息行窗口，再在窗口内校验 token。
  /// 每批工作量只与窗口大小有关，不随全会话匹配总量增长。
  Future<Result<CandidateBatch>> _windowCandidates({
    required String conversationId,
    required List<String> allHmacs,
    required int afterSeq,
    required int limit,
  }) async {
    final rows = await _database.query(
      '''
SELECT message_id, seq FROM messages
WHERE conversation_id = ? AND seq > ?
ORDER BY seq LIMIT ?
''',
      [conversationId, afterSeq, limit],
    );
    debugWindowBatches++;
    debugRowsExamined += rows.length;
    if (rows.isEmpty) {
      return Ok(
        CandidateBatch(
          candidates: const <Map<String, Object?>>[],
          lastSeq: afterSeq,
          exhausted: true,
          windowed: true,
        ),
      );
    }
    final lastSeq = rows.last['seq'] as int;
    final matched = await _matchingIds(
      [for (final row in rows) row['message_id'] as String],
      allHmacs,
    );
    return Ok(
      CandidateBatch(
        candidates: <Map<String, Object?>>[
          for (final row in rows)
            if (matched.contains(row['message_id']))
              <String, Object?>{
                'messageId': row['message_id'] as String,
                'seq': row['seq'] as int,
              },
        ],
        lastSeq: lastSeq,
        exhausted: rows.length < limit,
        windowed: true,
      ),
    );
  }

  /// 给定消息中，拥有 [hmacs] 全部 token 的 message_id 集合（有界批量）。
  Future<Set<String>> _matchingIds(
    List<String> messageIds,
    List<String> hmacs,
  ) async {
    if (messageIds.isEmpty || hmacs.isEmpty) return <String>{};
    final ids = List.filled(messageIds.length, '?').join(',');
    final marks = List.filled(hmacs.length, '?').join(',');
    final rows = await _database.query(
      '''
SELECT message_id FROM message_search_tokens
WHERE message_id IN ($ids) AND token_hmac IN ($marks)
GROUP BY message_id HAVING COUNT(DISTINCT token_hmac)=?
''',
      [...messageIds, ...hmacs, hmacs.length],
    );
    return {for (final row in rows) row['message_id'] as String};
  }

  /// 给定消息中，拥有 [query] 全部 token 的 message_id 集合（有界批量）。
  Future<Set<String>> indexedMessageIds(
    List<String> messageIds,
    String query,
  ) async {
    final tokens = tokensFor(query);
    if (messageIds.isEmpty || tokens.isEmpty) return <String>{};
    final hmacs = <String>[];
    for (final token in tokens) {
      final hmac = await _hmac(token);
      if (hmac.isErr) return <String>{};
      hmacs.add(hmac.value);
    }
    final ids = List.filled(messageIds.length, '?').join(',');
    final marks = List.filled(hmacs.length, '?').join(',');
    final rows = await _database.query(
      '''
SELECT message_id FROM message_search_tokens
WHERE message_id IN ($ids) AND token_hmac IN ($marks)
GROUP BY message_id HAVING COUNT(DISTINCT token_hmac)=?
''',
      [...messageIds, ...hmacs, hmacs.length],
    );
    return {for (final row in rows) row['message_id'] as String};
  }

  /// 读取候选消息并解密正文；不可解密或已不存在的行被跳过。
  Future<List<Map<String, Object?>>> resolve(List<String> messageIds) async {
    if (messageIds.isEmpty) return const [];
    final placeholders = List.filled(messageIds.length, '?').join(',');
    final rows = await _database.query(
      'SELECT * FROM messages WHERE message_id IN ($placeholders)',
      messageIds,
    );
    final resolved = <Map<String, Object?>>[];
    for (final row in rows) {
      final id = row['message_id'] as String;
      final decoded = _cipher.decrypt(
        row['body'] as String,
        aad: 'messages:body:$id',
      );
      if (decoded.isErr) continue;
      try {
        final body = jsonDecode(decoded.value);
        if (body is! Map<String, dynamic>) continue;
        resolved.add({
          'conversationId': row['conversation_id'],
          'messageId': id,
          'seq': row['seq'],
          'senderId': row['sender_id'],
          'kind': row['kind'],
          'body': Map<String, Object?>.unmodifiable(body),
          'sentAt': row['sent_at'],
        });
      } on FormatException {
        continue;
      }
    }
    return resolved;
  }
}

/// 会话内一批有界候选：[lastSeq] 是该批实际覆盖到的最后 seq；[exhausted]
/// 为真表示该会话在 [lastSeq] 之后已没有更多消息/锚点候选。
final class CandidateBatch {
  const CandidateBatch({
    required this.candidates,
    required this.lastSeq,
    required this.exhausted,
    required this.windowed,
  });

  final List<Map<String, Object?>> candidates;
  final int lastSeq;
  final bool exhausted;

  /// 仅测试观测：true 表示走的是高频有界窗口，false 表示低频锚点召回。
  final bool windowed;
}
