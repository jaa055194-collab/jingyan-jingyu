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

  /// 会话内有界候选页：按 seq 升序，只取 [afterSeq] 之后最多 [limit] 条。
  ///
  /// 候选仍可能在正文/过滤条件上不匹配，调用方必须 resolve 后复核。
  Future<Result<List<Map<String, Object?>>>> candidatesInConversation({
    required String conversationId,
    required String query,
    required int afterSeq,
    required int limit,
  }) async {
    final tokens = tokensFor(query);
    if (tokens.isEmpty) return Ok(const <Map<String, Object?>>[]);
    final hmacs = <String>[];
    for (final token in tokens) {
      final hmac = await _hmac(token);
      if (hmac.isErr) return Err(hmac.failureOrNull!);
      hmacs.add(hmac.value);
    }
    final placeholders = List.filled(hmacs.length, '?').join(',');
    final rows = await _database.query(
      '''
SELECT m.message_id, m.seq FROM messages m
JOIN (
  SELECT message_id FROM message_search_tokens
  WHERE conversation_id=? AND token_hmac IN ($placeholders)
  GROUP BY message_id
  HAVING COUNT(DISTINCT token_hmac)=?
) c ON c.message_id=m.message_id
WHERE m.conversation_id=? AND m.seq>?
ORDER BY m.seq LIMIT ?
''',
      [conversationId, ...hmacs, hmacs.length, conversationId, afterSeq, limit],
    );
    return Ok([
      for (final row in rows)
        {
          'messageId': row['message_id'] as String,
          'seq': row['seq'] as int,
        },
    ]);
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
