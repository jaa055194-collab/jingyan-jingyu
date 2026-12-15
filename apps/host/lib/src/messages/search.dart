import 'dart:convert';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import '../storage/database.dart';
import 'blind_index.dart';
import 'message_store.dart';

/// 全局消息搜索（FR-17 / AC-20 的服务端子集）。
///
/// 正文在库内加密，无法直接建立明文 FTS 索引；这里对“当前账号可见”的会话
/// 逐页解密扫描，按发送者/类型/时间过滤并限制返回条数。可见性完全由注入的
/// 成员策略判定，绝不返回非成员或早于入群历史的正文。
///
/// 搜索分两个有界阶段：先按会话读取盲索引候选（每批上限 200，按 seq 游标
/// 续页），再扫描未被索引候选覆盖的消息（英文词内子串、旧索引和未索引行）。
/// 两阶段共享一个每请求 20 页的工作预算；用尽时返回稳定游标，客户端可继续。
class MessageSearchService {
  MessageSearchService({
    required Database database,
    required MessageStore store,
    BlindIndexService? blind,
  }) : _database = database,
       _store = store,
       _blind = blind;

  final Database _database;
  final MessageStore _store;
  final BlindIndexService? _blind;

  static const int _maxPagesPerRequest = 20;
  static const int _scanPageSize = 200;
  static const int _candidateBatchSize = 200;

  /// 兼容旧调用：返回命中列表，不暴露分页封套。
  Future<Result<List<Map<String, Object?>>>> search({
    required String accountId,
    required String query,
    required Future<bool> Function(String accountId, String conversationId)
    canRead,
    required Future<int?> Function(String accountId, String conversationId)
    firstVisibleSeq,
    String? senderId,
    MessageKind? kind,
    DateTime? from,
    DateTime? to,
    int limit = 50,
  }) async {
    final page = await searchPage(
      accountId: accountId,
      query: query,
      canRead: canRead,
      firstVisibleSeq: firstVisibleSeq,
      senderId: senderId,
      kind: kind,
      from: from,
      to: to,
      limit: limit,
    );
    if (page.isErr) return Err(page.failureOrNull!);
    return Ok((page.value['hits']! as List).cast<Map<String, Object?>>());
  }

  /// 有界分页搜索。`hasMore` 与 `nextCursor` 始终成对出现；游标绑定当前
  /// 查询与筛选条件，不接受来自另一次查询的游标。
  Future<Result<Map<String, Object?>>> searchPage({
    required String accountId,
    required String query,
    required Future<bool> Function(String accountId, String conversationId)
    canRead,
    required Future<int?> Function(String accountId, String conversationId)
    firstVisibleSeq,
    String? senderId,
    MessageKind? kind,
    DateTime? from,
    DateTime? to,
    int limit = 50,
    String? cursor,
  }) async {
    final fromUtc = from?.toUtc();
    final toUtc = to?.toUtc();
    final needle = query.toLowerCase();
    final hits = <Map<String, Object?>>[];
    final seen = <String>{};
    final access = <String, int?>{};

    Future<int?> visibleFloor(String conversationId) async {
      if (access.containsKey(conversationId)) return access[conversationId];
      int? floor;
      if (await canRead(accountId, conversationId)) {
        floor = await firstVisibleSeq(accountId, conversationId);
      }
      access[conversationId] = floor;
      return floor;
    }

    bool matches(
      Map<String, Object?> body,
      String sender,
      String kindWire,
      DateTime sentAt,
    ) {
      if (senderId != null && sender != senderId) return false;
      if (kind != null && kind.wire != kindWire) return false;
      if (fromUtc != null && sentAt.toUtc().isBefore(fromUtc)) return false;
      if (toUtc != null && sentAt.toUtc().isAfter(toUtc)) return false;
      return jsonEncode(body).toLowerCase().contains(needle);
    }

    final cursorResult = _decodeCursor(
      cursor,
      query: query,
      senderId: senderId,
      kind: kind,
      from: fromUtc,
      to: toUtc,
    );
    if (cursorResult.isErr) return Err(cursorResult.failureOrNull!);
    final resume = cursorResult.value;

    final conversationRows = await _database.query(
      'SELECT DISTINCT conversation_id FROM messages ORDER BY conversation_id',
    );
    final conversations = [
      for (final row in conversationRows)
        row['conversation_id'] as String,
    ];
    final blind = _blind;

    if (resume != null && !conversations.contains(resume.conversationId)) {
      return Ok(_page(hits, nextCursor: null));
    }

    var phase = resume?.phase ?? 'blind';
    if (phase == 'blind' &&
        (blind == null || BlindIndexService.tokensFor(query).isEmpty)) {
      // A one-character latin query has no blind-index token at all; going
      // straight to the bounded scan avoids a per-conversation no-op query.
      phase = 'scan';
    }
    var resumeConversation = resume?.conversationId;
    var resumeAfterSeq = resume?.afterSeq;
    var budget = _maxPagesPerRequest;

    while (true) {
      if (phase == 'blind') {
        var startIndex = 0;
        if (resumeConversation != null) {
          startIndex = conversations.indexOf(resumeConversation);
        }
        if (blind != null) {
          for (var i = startIndex; i < conversations.length; i++) {
            final conversationId = conversations[i];
            final floor = await visibleFloor(conversationId);
            if (floor == null) {
              resumeAfterSeq = null;
              continue;
            }
            var afterSeq =
                i == startIndex && resumeAfterSeq != null
                    ? resumeAfterSeq
                    : floor - 1;
            if (afterSeq < floor - 1) afterSeq = floor - 1;
            while (hits.length < limit) {
              if (budget <= 0) {
                return Ok(
                  _page(
                    hits,
                    nextCursor: _encodeCursor(
                      phase: 'blind',
                      conversationId: conversationId,
                      afterSeq: afterSeq,
                      query: query,
                      senderId: senderId,
                      kind: kind,
                      from: fromUtc,
                      to: toUtc,
                    ),
                  ),
                );
              }
              final candidatePage = await blind.candidatesInConversation(
                conversationId: conversationId,
                query: query,
                afterSeq: afterSeq,
                limit: _candidateBatchSize,
              );
              if (candidatePage.isErr) return Err(candidatePage.failureOrNull!);
              budget--;
              final entries = candidatePage.value;
              if (entries.isEmpty) break;
              final ids = [
                for (final entry in entries) entry['messageId'] as String,
              ];
              final resolved = await blind.resolve(ids);
              resolved.sort(
                (a, b) => (a['seq'] as int).compareTo(b['seq'] as int),
              );
              var lastSeq = afterSeq;
              for (final row in resolved) {
                lastSeq = row['seq'] as int;
                final conversation = row['conversationId'] as String;
                final first = await visibleFloor(conversation);
                if (first == null || lastSeq < first) continue;
                final body = (row['body'] as Map).cast<String, Object?>();
                final kindWire = row['kind'] as String;
                final sentAt = DateTime.parse(row['sentAt'] as String);
                if (!matches(body, row['senderId'] as String, kindWire, sentAt)) {
                  continue;
                }
                final id = row['messageId'] as String;
                if (!seen.add(id)) continue;
                hits.add({
                  'conversationId': conversation,
                  'messageId': id,
                  'seq': lastSeq,
                  'senderId': row['senderId'],
                  'kind': kindWire,
                  'body': body,
                  'sentAt': sentAt.toIso8601String(),
                  'mode': 'blind',
                });
                if (hits.length >= limit) break;
              }
              afterSeq =
                  resolved.isEmpty
                      ? entries.last['seq'] as int
                      : lastSeq;
              if (hits.length >= limit) {
                return Ok(
                  _page(
                    hits,
                    nextCursor: _encodeCursor(
                      phase: 'blind',
                      conversationId: conversationId,
                      afterSeq: afterSeq,
                      query: query,
                      senderId: senderId,
                      kind: kind,
                      from: fromUtc,
                      to: toUtc,
                    ),
                  ),
                );
              }
              if (entries.length < _candidateBatchSize) break;
            }
            resumeAfterSeq = null;
          }
        }
        phase = 'scan';
        resumeConversation = null;
        resumeAfterSeq = null;
        continue;
      }

      if (phase == 'scan') {
        var startIndex = 0;
        if (resumeConversation != null) {
          startIndex = conversations.indexOf(resumeConversation);
        }
        for (var i = startIndex; i < conversations.length; i++) {
          final conversationId = conversations[i];
          final floor = await visibleFloor(conversationId);
          if (floor == null) {
            resumeAfterSeq = null;
            continue;
          }
          var afterSeq =
              i == startIndex && resumeAfterSeq != null
                  ? resumeAfterSeq
                  : floor - 1;
          if (afterSeq < floor - 1) afterSeq = floor - 1;
          while (hits.length < limit) {
            if (budget <= 0) {
              return Ok(
                _page(
                  hits,
                  nextCursor: _encodeCursor(
                    phase: 'scan',
                    conversationId: conversationId,
                    afterSeq: afterSeq,
                    query: query,
                    senderId: senderId,
                    kind: kind,
                    from: fromUtc,
                    to: toUtc,
                  ),
                ),
              );
            }
            final page = await _store.since(
              conversationId: conversationId,
              afterSeq: afterSeq,
              limit: _scanPageSize,
            );
            if (page.isErr) return Err(page.failureOrNull!);
            budget--;
            final messages = page.value.messages;
            if (messages.isEmpty) break;
            final indexed =
                blind == null
                    ? const <String>{}
                    : await blind.indexedMessageIds(
                      [for (final message in messages) message.messageId],
                      query,
                    );
            var lastProcessedSeq = afterSeq;
            for (final message in messages) {
              lastProcessedSeq = message.seq;
              if (indexed.contains(message.messageId)) continue;
              if (!seen.add(message.messageId)) continue;
              if (!matches(
                message.body,
                message.senderId,
                message.kind.wire,
                message.sentAt,
              )) {
                continue;
              }
              hits.add({
                'conversationId': message.conversationId,
                'messageId': message.messageId,
                'seq': message.seq,
                'senderId': message.senderId,
                'kind': message.kind.wire,
                'body': message.body,
                'sentAt': message.sentAt.toIso8601String(),
                'mode': 'scan',
              });
              if (hits.length >= limit) break;
            }
            afterSeq = lastProcessedSeq;
            if (hits.length >= limit) {
              return Ok(
                _page(
                  hits,
                  nextCursor: _encodeCursor(
                    phase: 'scan',
                    conversationId: conversationId,
                    afterSeq: afterSeq,
                    query: query,
                    senderId: senderId,
                    kind: kind,
                    from: fromUtc,
                    to: toUtc,
                  ),
                ),
              );
            }
            if (!page.value.hasMore) break;
          }
          resumeAfterSeq = null;
        }
        return Ok(_page(hits, nextCursor: null));
      }
      return Ok(_page(hits, nextCursor: null));
    }
  }

  Map<String, Object?> _page(
    List<Map<String, Object?>> hits, {
    required String? nextCursor,
  }) => {
    'hits': hits,
    'hasMore': nextCursor != null,
    'nextCursor': ?nextCursor,
  };

  String _encodeCursor({
    required String phase,
    required String conversationId,
    required int afterSeq,
    required String query,
    required String? senderId,
    required MessageKind? kind,
    required DateTime? from,
    required DateTime? to,
  }) => base64Url.encode(
    utf8.encode(
      jsonEncode({
        'v': 1,
        'p': phase,
        'c': conversationId,
        'a': afterSeq,
        'q': query,
        's': senderId,
        'k': kind?.wire,
        'f': from?.toUtc().toIso8601String(),
        't': to?.toUtc().toIso8601String(),
      }),
    ),
  );

  Result<_SearchCursor?> _decodeCursor(
    String? raw, {
    required String query,
    required String? senderId,
    required MessageKind? kind,
    required DateTime? from,
    required DateTime? to,
  }) {
    if (raw == null) return const Ok(null);
    if (raw.isEmpty || raw.length > 4096) {
      return err(FailureCode.invalidArgument, 'bad cursor');
    }
    try {
      final decoded = jsonDecode(
        utf8.decode(base64Url.decode(base64Url.normalize(raw))),
      );
      if (decoded is! Map<String, dynamic>) throw const FormatException();
      final phase = decoded['p'];
      final conversationId = decoded['c'];
      final afterSeq = decoded['a'];
      if (decoded['v'] != 1 ||
          (phase != 'blind' && phase != 'scan') ||
          conversationId is! String ||
          conversationId.isEmpty ||
          afterSeq is! int ||
          afterSeq < 0) {
        throw const FormatException();
      }
      if (decoded['q'] != query ||
          decoded['s'] != senderId ||
          decoded['k'] != kind?.wire ||
          decoded['f'] != from?.toUtc().toIso8601String() ||
          decoded['t'] != to?.toUtc().toIso8601String()) {
        throw const FormatException();
      }
      return Ok(
        _SearchCursor(
          phase: phase as String,
          conversationId: conversationId,
          afterSeq: afterSeq,
        ),
      );
    } catch (_) {
      return err(FailureCode.invalidArgument, 'bad cursor');
    }
  }
}

final class _SearchCursor {
  const _SearchCursor({
    required this.phase,
    required this.conversationId,
    required this.afterSeq,
  });

  final String phase;
  final String conversationId;
  final int afterSeq;
}
