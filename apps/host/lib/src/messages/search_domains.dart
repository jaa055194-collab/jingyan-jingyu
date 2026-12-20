import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import '../storage/database.dart';
import 'message_store.dart';
import 'searchable_text.dart';

/// 动态域分页搜索端口：与 `MomentService.searchPage` 的签名一致。
///
/// `messages` 模块不能反向依赖 `moments`（模块导入策略），由 composition root
/// 注入 `moments.searchPage`；未注入时动态域搜索 fail-closed（内部错误）。
typedef MomentSearchPage = Future<Result<Map<String, Object?>>> Function({
  required String viewerAccountId,
  required String query,
  required int limit,
  String? authorId,
  DateTime? from,
  DateTime? to,
  Map<String, Object?>? after,
});

/// 判定一条直聊会话对 [accountId] 是否可读（在调用方提供的 [Tx] 内）。
///
/// 由 composition root 封装 `OwnerAiDirectConsent.tagInTx` +
/// `taggedReadInTx` 注入：未标记的普通直聊可读；被 owner-AI 直聊授权标记的
/// 会话只有当前获准的 owner / AI 可读。`messages` 模块不依赖 `social`。
typedef OwnerAiDirectReadableInTx = Future<bool> Function(
  Tx tx,
  String conversationId,
  String accountId,
);

/// 会话域搜索（R3/M4 FR-17）：调用者当前是成员的群聊 + 当前是参与者的私聊。
///
/// 群聊取 `social_conversations` ∩ `social_members(account_id = caller)`；私聊取
/// `direct_conversations`（account_low/account_high = caller），owner-AI 直聊
/// 可见规则经注入的 [OwnerAiDirectReadableInTx] 判定（被标记的会话只有当前
/// 获准的 owner / AI 可读）。只匹配群名或私聊对端显示名
/// （大小写不敏感子串）；结果按 `created_at DESC, id DESC` 稳定键集分页，
/// 每请求最多扫描 [maxScanBatches] × [scanBatchSize] 行（两表合并排序）。
/// 命中仅 3 键：`conversationId, title, kind`，不返回参与者或未读等其它字段。
class ConversationSearchService {
  ConversationSearchService({
    required Database database,
    required OwnerAiDirectReadableInTx ownerAiDirectReadable,
  }) : _database = database,
       _ownerAiDirectReadable = ownerAiDirectReadable;

  final Database _database;

  /// 必填：owner-AI 直聊可见性裁决端口（禁止静默回退到「只按参与者」）。
  final OwnerAiDirectReadableInTx _ownerAiDirectReadable;

  static const int scanBatchSize = 200;
  static const int maxScanBatches = 20;

  Future<Result<Map<String, Object?>>> searchPage({
    required String accountId,
    required String query,
    int limit = 50,
    String? kind,
    DateTime? from,
    DateTime? to,
    Map<String, Object?>? after,
  }) async {
    if (query.trim().isEmpty || query.length > 200 || limit < 1 || limit > 100) {
      return err(FailureCode.invalidArgument, 'Invalid query');
    }
    if (kind != null && kind != 'group' && kind != 'direct') {
      return err(FailureCode.invalidArgument, 'Invalid kind');
    }
    try {
      validateId(accountId, kind: 'account');
    } on FormatException {
      return err(FailureCode.invalidArgument, 'invalid account id');
    }
    final fromMs = from?.toUtc().millisecondsSinceEpoch;
    final toMs = to?.toUtc().millisecondsSinceEpoch;
    int? positionCreatedAt;
    String? positionId;
    if (after != null) {
      final c = after['c'];
      final i = after['i'];
      if (c is! int || i is! String || i.isEmpty) {
        return err(FailureCode.invalidArgument, 'bad cursor');
      }
      positionCreatedAt = c;
      positionId = i;
    }
    final needle = query.toLowerCase();
    return _database.transaction((tx) async {
      final hits = <Map<String, Object?>>[];
      var budget = maxScanBatches;
      var exhausted = false;

      Map<String, Object?>? position() =>
          positionCreatedAt == null || positionId == null
              ? null
              : {'c': positionCreatedAt, 'i': positionId};

      Future<List<_ConversationRow>> groups() async {
        final clauses = <String>['m.account_id = ?'];
        final args = <Object?>[accountId];
        if (fromMs != null) {
          clauses.add('c.created_at >= ?');
          args.add(fromMs);
        }
        if (toMs != null) {
          clauses.add('c.created_at <= ?');
          args.add(toMs);
        }
        if (positionCreatedAt != null && positionId != null) {
          clauses.add('(c.created_at < ? OR (c.created_at = ? AND c.id < ?))');
          args.addAll([positionCreatedAt, positionCreatedAt, positionId]);
        }
        args.add(scanBatchSize);
        final rows = await tx.query(
          'SELECT c.id, c.name, c.created_at FROM social_conversations c '
          'JOIN social_members m ON m.conversation_id = c.id '
          'WHERE ${clauses.join(' AND ')} '
          'ORDER BY c.created_at DESC, c.id DESC LIMIT ?',
          args,
        );
        return [
          for (final row in rows)
            _ConversationRow(
              id: row['id'] as String,
              title: row['name'] as String,
              kind: 'group',
              createdAtMs: row['created_at'] as int,
            ),
        ];
      }

      Future<List<_ConversationRow>> directs() async {
        final clauses = <String>['(d.account_low = ? OR d.account_high = ?)'];
        final args = <Object?>[accountId, accountId];
        if (fromMs != null) {
          clauses.add('d.created_at >= ?');
          args.add(fromMs);
        }
        if (toMs != null) {
          clauses.add('d.created_at <= ?');
          args.add(toMs);
        }
        if (positionCreatedAt != null && positionId != null) {
          clauses.add('(d.created_at < ? OR (d.created_at = ? AND d.id < ?))');
          args.addAll([positionCreatedAt, positionCreatedAt, positionId]);
        }
        args.add(scanBatchSize);
        final rows = await tx.query(
          'SELECT d.id, d.account_low, d.account_high, d.created_at, '
          'low.display_name AS low_name, high.display_name AS high_name '
          'FROM direct_conversations d '
          'LEFT JOIN account low ON low.id = d.account_low '
          'LEFT JOIN account high ON high.id = d.account_high '
          'WHERE ${clauses.join(' AND ')} '
          'ORDER BY d.created_at DESC, d.id DESC LIMIT ?',
          args,
        );
        final visible = <_ConversationRow>[];
        for (final row in rows) {
          final id = row['id'] as String;
          if (!await _ownerAiDirectReadable(tx, id, accountId)) continue;
          final low = row['account_low'] as String;
          final peerName =
              (accountId == low
                      ? row['high_name']
                      : row['low_name'])
                  as String? ??
              '';
          visible.add(
            _ConversationRow(
              id: id,
              title: peerName,
              kind: 'direct',
              createdAtMs: row['created_at'] as int,
            ),
          );
        }
        return visible;
      }

      Future<bool> hasRowsAfter() async {
        if (positionCreatedAt == null || positionId == null) return false;
        if (kind == null || kind == 'group') {
          final clauses = <String>['m.account_id = ?'];
          final args = <Object?>[accountId];
          if (fromMs != null) {
            clauses.add('c.created_at >= ?');
            args.add(fromMs);
          }
          if (toMs != null) {
            clauses.add('c.created_at <= ?');
            args.add(toMs);
          }
          clauses.add(
            '(c.created_at < ? OR (c.created_at = ? AND c.id < ?))',
          );
          args.addAll([positionCreatedAt, positionCreatedAt, positionId]);
          final rows = await tx.query(
            'SELECT 1 FROM social_conversations c '
            'JOIN social_members m ON m.conversation_id = c.id '
            'WHERE ${clauses.join(' AND ')} LIMIT 1',
            args,
          );
          if (rows.isNotEmpty) return true;
        }
        if (kind == null || kind == 'direct') {
          final clauses = <String>['(d.account_low = ? OR d.account_high = ?)'];
          final args = <Object?>[accountId, accountId];
          if (fromMs != null) {
            clauses.add('d.created_at >= ?');
            args.add(fromMs);
          }
          if (toMs != null) {
            clauses.add('d.created_at <= ?');
            args.add(toMs);
          }
          clauses.add(
            '(d.created_at < ? OR (d.created_at = ? AND d.id < ?))',
          );
          args.addAll([positionCreatedAt, positionCreatedAt, positionId]);
          final rows = await tx.query(
            'SELECT 1 FROM direct_conversations d '
            'WHERE ${clauses.join(' AND ')} LIMIT 1',
            args,
          );
          if (rows.isNotEmpty) return true;
        }
        return false;
      }

      while (budget > 0) {
        final groupRows = kind == 'direct' ? <_ConversationRow>[] : await groups();
        final directRows =
            kind == 'group' ? <_ConversationRow>[] : await directs();
        budget--;
        if (groupRows.isEmpty && directRows.isEmpty) {
          exhausted = true;
          break;
        }
        // 同 id 同时出现在两张表是歧义会话：CombinedMembership 拒绝所有访问，
        // 搜索同样不返回。
        final groupIds = {for (final row in groupRows) row.id};
        final directIds = {for (final row in directRows) row.id};
        final ambiguous = groupIds.intersection(directIds);
        final merged = <_ConversationRow>[
          for (final row in groupRows)
            if (!ambiguous.contains(row.id)) row,
          for (final row in directRows)
            if (!ambiguous.contains(row.id)) row,
        ]..sort((a, b) {
          final byTime = b.createdAtMs.compareTo(a.createdAtMs);
          return byTime != 0 ? byTime : b.id.compareTo(a.id);
        });
        for (final row in merged) {
          positionCreatedAt = row.createdAtMs;
          positionId = row.id;
          if (!row.title.toLowerCase().contains(needle)) continue;
          hits.add(<String, Object?>{
            'conversationId': row.id,
            'title': row.title,
            'kind': row.kind,
          });
          if (hits.length >= limit) {
            final more = await hasRowsAfter();
            return Ok({
              'hits': hits,
              'hasMore': more,
              'position': more ? position() : null,
            });
          }
        }
        if (groupRows.length < scanBatchSize &&
            directRows.length < scanBatchSize) {
          exhausted = true;
          break;
        }
      }
      if (hits.length >= limit) {
        final more = await hasRowsAfter();
        return Ok({
          'hits': hits,
          'hasMore': more,
          'position': more ? position() : null,
        });
      }
      if (!exhausted) {
        final more = await hasRowsAfter();
        return Ok({
          'hits': hits,
          'hasMore': more,
          'position': more ? position() : null,
        });
      }
      return Ok({'hits': hits, 'hasMore': false, 'position': null});
    });
  }
}

final class _ConversationRow {
  const _ConversationRow({
    required this.id,
    required this.title,
    required this.kind,
    required this.createdAtMs,
  });

  final String id;
  final String title;
  final String kind;
  final int createdAtMs;
}

/// 链接域搜索（R3/M4 FR-17）：从可读、非闪照、未撤回消息的用户可见文本中
/// 提取 http/https URL；查询匹配 URL 或域名（大小写不敏感子串）。
///
/// 顺序：会话按 conversation_id 升序，会话内按 `seq` 升序，同一消息内按 URL
/// 在可见文本中的出现顺序；续查位置为 `{c: conversationId, s: lastSeq,
/// u: nextUrlIndex}`，由调用方签名进游标。可见性（canRead + firstVisibleSeq）
/// 在每次请求/续页时都重新判定：退出群聊、入群历史下界变化或消息撤回都会
/// 立即生效。每请求最多读取 [maxPagesPerRequest] 页、每页 [scanPageSize] 条。
class LinkSearchService {
  LinkSearchService({required MessageStore store, required Database database})
    : _store = store,
      _database = database;

  final MessageStore _store;
  final Database _database;

  static const int scanPageSize = 200;
  static const int maxPagesPerRequest = 20;

  /// 只识别 http/https；尾部标点/不成对右括号在 [_trimUrl] 中剥离。
  static final RegExp _urlPattern = RegExp(
    'https?://[^\\s<>"\'`]+',
    caseSensitive: false,
  );

  static const String _trailingPunctuation = '.,;:!?)]}>，。；：！？）】》」』、';

  Future<Result<Map<String, Object?>>> searchPage({
    required String accountId,
    required String query,
    required Future<bool> Function(String accountId, String conversationId)
    canRead,
    required Future<int?> Function(String accountId, String conversationId)
    firstVisibleSeq,
    int limit = 50,
    String? conversationId,
    String? senderId,
    DateTime? from,
    DateTime? to,
    Map<String, Object?>? after,
  }) async {
    if (query.trim().isEmpty || query.length > 200 || limit < 1 || limit > 100) {
      return err(FailureCode.invalidArgument, 'Invalid query');
    }
    try {
      validateId(accountId, kind: 'account');
      if (conversationId != null) {
        validateId(conversationId, kind: 'conversation');
      }
      if (senderId != null) validateId(senderId, kind: 'account');
    } on FormatException {
      return err(FailureCode.invalidArgument, 'invalid filter');
    }
    final fromUtc = from?.toUtc();
    final toUtc = to?.toUtc();
    String? resumeConversation;
    var resumeSeq = 0;
    var resumeUrlIndex = 0;
    if (after != null) {
      final c = after['c'];
      final s = after['s'];
      final u = after['u'];
      if (c is! String ||
          c.isEmpty ||
          s is! int ||
          s < 0 ||
          u is! int ||
          u < 0) {
        return err(FailureCode.invalidArgument, 'bad cursor');
      }
      resumeConversation = c;
      resumeSeq = s;
      resumeUrlIndex = u;
    }
    final needle = query.toLowerCase();
    final List<String> conversations;
    if (conversationId != null) {
      conversations = [conversationId];
    } else {
      final rows = await _database.query(
        'SELECT DISTINCT conversation_id FROM messages ORDER BY conversation_id',
      );
      conversations = [
        for (final row in rows) row['conversation_id'] as String,
      ];
    }
    var startIndex = 0;
    if (resumeConversation != null && resumeConversation != '') {
      startIndex = conversations.indexOf(resumeConversation);
      if (startIndex < 0) {
        return Ok({
          'hits': const <Map<String, Object?>>[],
          'hasMore': false,
          'position': null,
        });
      }
    }
    final hits = <Map<String, Object?>>[];
    var budget = maxPagesPerRequest;
    final access = <String, int?>{};

    Future<int?> floorOf(String cid) async {
      if (access.containsKey(cid)) return access[cid];
      int? floor;
      if (await canRead(accountId, cid)) {
        floor = await firstVisibleSeq(accountId, cid);
      }
      access[cid] = floor;
      return floor;
    }

    for (var i = startIndex; i < conversations.length; i++) {
      final cid = conversations[i];
      final floor = await floorOf(cid);
      if (floor == null) continue;
      final resumingHere = i == startIndex && resumeConversation != null;
      var afterSeq = resumingHere ? resumeSeq : floor - 1;
      var resumePending = resumingHere && resumeUrlIndex > 0;
      if (afterSeq < floor - 1) {
        afterSeq = floor - 1;
        resumePending = false;
      }
      // 会话内同一 seq 的消息可能带多个 URL：位置 u>0 表示重读该消息并从
      // 第 u 个 URL 继续，所以落后一条取回该消息本身。
      if (resumePending && afterSeq >= floor) afterSeq -= 1;
      while (true) {
        if (budget <= 0) {
          return Ok({
            'hits': hits,
            'hasMore': true,
            'position': {'c': cid, 's': afterSeq, 'u': 0},
          });
        }
        final page = await _store.since(
          conversationId: cid,
          afterSeq: afterSeq,
          limit: scanPageSize,
        );
        if (page.isErr) return Err(page.failureOrNull!);
        budget--;
        final messages = page.value.messages;
        if (messages.isEmpty) break;
        var lastSeq = afterSeq;
        var messageIndex = 0;
        for (final message in messages) {
          var startUrl = 0;
          if (resumePending) {
            resumePending = false;
            if (message.seq == resumeSeq) startUrl = resumeUrlIndex;
          }
          final isLastMessageInPage = messageIndex == messages.length - 1;
          messageIndex++;
          lastSeq = message.seq;
          if (message.seq < floor) continue;
          if (message.kind == MessageKind.flash) continue;
          if (message.body['recalled'] == true) continue;
          if (senderId != null && message.senderId != senderId) continue;
          final sentAt = message.sentAt.toUtc();
          if (fromUtc != null && sentAt.isBefore(fromUtc)) continue;
          if (toUtc != null && sentAt.isAfter(toUtc)) continue;
          final visible = searchableMessageText(
            message.kind.wire,
            message.body,
          );
          if (visible.isEmpty) continue;
          final urls = _extractUrls(visible);
          if (urls.isEmpty) continue;
          for (var j = startUrl; j < urls.length; j++) {
            final link = urls[j];
            if (!link.url.toLowerCase().contains(needle) &&
                !link.domain.contains(needle)) {
              continue;
            }
            hits.add(<String, Object?>{
              'conversationId': message.conversationId,
              'messageId': message.messageId,
              'seq': message.seq,
              'senderId': message.senderId,
              'url': link.url,
              'domain': link.domain,
              'snippet': _snippetFor(visible, link.url),
              'sentAt': message.sentAt.toIso8601String(),
              'mode': 'scan',
            });
            if (hits.length >= limit) {
              final nextUrl = j + 1 < urls.length ? j + 1 : 0;
              final moreInConversation = page.value.hasMore;
              final laterMessage = !isLastMessageInPage;
              final laterConversation = i < conversations.length - 1;
              final hasMore =
                  nextUrl > 0 ||
                  laterMessage ||
                  moreInConversation ||
                  laterConversation;
              return Ok({
                'hits': hits,
                'hasMore': hasMore,
                'position': hasMore
                    ? {'c': cid, 's': message.seq, 'u': nextUrl}
                    : null,
              });
            }
          }
        }
        afterSeq = lastSeq;
        if (!page.value.hasMore) break;
      }
    }
    return Ok({'hits': hits, 'hasMore': false, 'position': null});
  }

  static List<({String url, String domain})> _extractUrls(String text) {
    final results = <({String url, String domain})>[];
    for (final match in _urlPattern.allMatches(text)) {
      final url = _trimUrl(match.group(0)!);
      if (url.isEmpty) continue;
      final uri = Uri.tryParse(url);
      if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
        continue;
      }
      var domain = uri.host.toLowerCase();
      if (domain.isEmpty) {
        final fallback = RegExp(
          r'^https?://([^/?#]+)',
          caseSensitive: false,
        ).firstMatch(url);
        if (fallback == null) continue;
        var authority = fallback.group(1)!;
        final at = authority.lastIndexOf('@');
        if (at >= 0) authority = authority.substring(at + 1);
        if (authority.startsWith('[')) {
          final close = authority.indexOf(']');
          if (close > 0) authority = authority.substring(0, close + 1);
        } else {
          final colon = authority.indexOf(':');
          if (colon >= 0) authority = authority.substring(0, colon);
        }
        domain = authority.toLowerCase();
        if (domain.isEmpty) continue;
      }
      results.add((url: url, domain: domain));
    }
    return results;
  }

  static String _trimUrl(String raw) {
    var value = raw;
    while (value.isNotEmpty) {
      final last = value[value.length - 1];
      if (!_trailingPunctuation.contains(last)) break;
      if (last == ')' &&
          '('.allMatches(value).length >= ')'.allMatches(value).length) {
        break;
      }
      if (last == ']' &&
          '['.allMatches(value).length >= ']'.allMatches(value).length) {
        break;
      }
      if (last == '}' &&
          '{'.allMatches(value).length >= '}'.allMatches(value).length) {
        break;
      }
      value = value.substring(0, value.length - 1);
    }
    return value;
  }

  static String _snippetFor(String text, String url) {
    const radius = 30;
    final at = text.indexOf(url);
    if (at < 0) return url;
    final start = at - radius < 0 ? 0 : at - radius;
    final end = at + url.length + radius > text.length
        ? text.length
        : at + url.length + radius;
    final prefix = start > 0 ? '…' : '';
    final suffix = end < text.length ? '…' : '';
    return '$prefix${text.substring(start, end)}$suffix';
  }
}
