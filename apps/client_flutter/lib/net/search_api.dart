library;

import 'dart:async';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'host_connection.dart';

/// Strict, read-only client adapter for the host global search (R3/M4 six
/// domains: message, conversation, file, link, favorite, moment).
///
/// `GET /search` is a **bounded scan / blind-index lookup on the host**, not a
/// client full-text index. This layer performs no search of its own: it
/// forwards one trimmed query plus the domain's filter matrix, validates every
/// row the host returns against the exact contract key set and reports typed
/// outcomes. It never ranks, re-orders, caches or invents a hit, and it holds
/// no message store. Authentication renewal (bounded one-shot 401 replay) is
/// inherited from [HostConnection]; the only retry added here is the single
/// legacy message fallback documented on [SearchApi.searchMessages].

/// The six searchable domains of the M4 wire contract.
enum SearchDomain {
  /// UI-only grouped summary tab; never sent on the wire.
  all('', '全部'),
  message('message', '消息'),
  conversation('conversation', '会话'),
  file('file', '文件'),
  link('link', '链接'),
  favorite('favorite', '收藏'),
  moment('moment', '动态');

  const SearchDomain(this.wire, this.label);
  final String wire;
  final String label;

  /// The six searchable domains only; `all` is a client-side grouping.
  static const List<SearchDomain> searchable = [
    message,
    conversation,
    file,
    link,
    favorite,
    moment,
  ];

  static SearchDomain? fromWire(String wire) {
    for (final domain in searchable) {
      if (domain.wire == wire) return domain;
    }
    return null;
  }
}

/// Conversation kind filter/echo (`group|direct` only; AI is a direct chat).
enum ConversationKind {
  group('group', '群聊'),
  direct('direct', '私聊');

  const ConversationKind(this.wire, this.label);
  final String wire;
  final String label;

  static ConversationKind? fromWire(String wire) {
    for (final kind in values) {
      if (kind.wire == wire) return kind;
    }
    return null;
  }
}

/// How the host produced a hit. `blind` came from the encrypted blind index,
/// `scan` from the bounded decrypt-and-compare fallback, `name` from visible
/// name/metadata matching. None implies completeness, ranking or an exhaustive
/// index.
enum SearchHitMode { blind, scan, name }

SearchHitMode _mode(Object? raw) => switch (raw) {
  'blind' => SearchHitMode.blind,
  'scan' => SearchHitMode.scan,
  'name' => SearchHitMode.name,
  _ => throw const FormatException('搜索命中方式无效'),
};

String _id(Object? raw, String kind) {
  if (raw is! String) throw const FormatException('搜索命中标识无效');
  return validateId(raw, kind: kind);
}

String _string(
  Map<Object?, Object?> row,
  String key, {
  bool allowEmpty = true,
}) {
  final value = row[key];
  if (value is! String || (!allowEmpty && value.isEmpty)) {
    throw const FormatException('搜索命中字段无效');
  }
  return value;
}

DateTime _utc(Map<Object?, Object?> row, String key) {
  final raw = row[key];
  if (raw is! String) throw const FormatException('搜索命中时间无效');
  final value = DateTime.tryParse(raw);
  if (value == null || !value.isUtc) {
    throw const FormatException('搜索命中时间无效');
  }
  return value;
}

Map<String, Object?> _body(Object? raw) {
  if (raw is! Map) throw const FormatException('搜索命中正文无效');
  return Map<String, Object?>.unmodifiable(
    raw.map((key, value) => MapEntry('$key', value)),
  );
}

List<String> _stringList(Object? raw, {bool allowNull = false}) {
  if (raw == null && allowNull) return const <String>[];
  if (raw is! List || raw.any((item) => item is! String)) {
    throw const FormatException('搜索命中列表无效');
  }
  return List<String>.unmodifiable(raw.cast<String>());
}

/// Validates the exact contract key set: every key present, nothing extra.
void _exactKeys(Map<Object?, Object?> row, Set<String> keys) {
  if (row.length != keys.length ||
      row.keys.any((key) => key is! String || !keys.contains(key))) {
    throw const FormatException('搜索命中字段无效');
  }
}

/// Base of every validated hit: its domain and a stable identity used only to
/// de-duplicate rows across continuation pages (never to re-rank them).
sealed class SearchHit {
  const SearchHit();

  SearchDomain get hitDomain;

  /// Domain-scoped stable identity (`messageId`, `conversationId`,
  /// `attachmentId`, link `messageId|url`, favorite id, moment id).
  String get stableKey;
}

/// One validated message hit, exactly as the host returned it.
class MessageHit extends SearchHit {
  const MessageHit({
    required this.conversationId,
    required this.messageId,
    required this.seq,
    required this.senderId,
    required this.kind,
    required this.body,
    required this.sentAt,
    required this.mode,
  });

  final String conversationId;
  final String messageId;
  final int seq;
  final String senderId;
  final MessageKind kind;

  /// The stored message body (for text messages, `{'text': ...}`).
  final Map<String, Object?> body;

  /// Always UTC, as the host emits it.
  final DateTime sentAt;
  final SearchHitMode mode;

  @override
  SearchDomain get hitDomain => SearchDomain.message;

  @override
  String get stableKey => messageId;

  static const _keys = {
    'conversationId',
    'messageId',
    'seq',
    'senderId',
    'kind',
    'body',
    'sentAt',
    'mode',
  };

  /// Visible text of this hit, or null when the body carries no `text` string.
  /// This is a projection of the host's stored body, never a re-match.
  String? get text => switch (body['text']) {
    final String value => value,
    _ => null,
  };

  factory MessageHit.fromJson(Object? value) {
    if (value is! Map) throw const FormatException('搜索命中无效');
    _exactKeys(value, _keys);
    final seq = value['seq'];
    final kindRaw = value['kind'];
    final sentAtRaw = value['sentAt'];
    if (seq is! int || seq < 1 || kindRaw is! String || sentAtRaw is! String) {
      throw const FormatException('搜索命中无效');
    }
    final kind = MessageKind.tryParse(kindRaw);
    if (kind == null) throw const FormatException('搜索命中无效');
    return MessageHit(
      conversationId: _id(value['conversationId'], 'conversation'),
      messageId: _id(value['messageId'], 'message'),
      seq: seq,
      senderId: _id(value['senderId'], 'account'),
      kind: kind,
      body: _body(value['body']),
      sentAt: _utc(value, 'sentAt'),
      mode: _mode(value['mode']),
    );
  }
}

/// A visible conversation (group name, direct peer display name or own remark).
class ConversationHit extends SearchHit {
  const ConversationHit({
    required this.conversationId,
    required this.title,
    required this.kind,
  });

  final String conversationId;
  final String title;
  final ConversationKind kind;

  @override
  SearchDomain get hitDomain => SearchDomain.conversation;

  @override
  String get stableKey => conversationId;

  static const _keys = {'conversationId', 'title', 'kind'};

  factory ConversationHit.fromJson(Object? value) {
    if (value is! Map) throw const FormatException('会话命中无效');
    _exactKeys(value, _keys);
    final kind = ConversationKind.fromWire(
      _string(value, 'kind', allowEmpty: false),
    );
    if (kind == null) throw const FormatException('会话命中无效');
    return ConversationHit(
      conversationId: _id(value['conversationId'], 'conversation'),
      title: _string(value, 'title', allowEmpty: false),
      kind: kind,
    );
  }
}

/// An attachment visible to the caller (file name, metadata, permitted text).
class FileHit extends SearchHit {
  const FileHit({
    required this.attachmentId,
    required this.conversationId,
    required this.name,
    required this.kind,
    required this.mime,
    required this.size,
    required this.createdAt,
    required this.snippet,
    required this.mode,
  });

  final String attachmentId;
  final String conversationId;
  final String name;
  final String kind;
  final String mime;
  final int size;
  final DateTime createdAt;

  /// Always a string; empty when only name/metadata matched.
  final String snippet;
  final SearchHitMode mode;

  @override
  SearchDomain get hitDomain => SearchDomain.file;

  @override
  String get stableKey => attachmentId;

  static const _keys = {
    'attachmentId',
    'conversationId',
    'name',
    'kind',
    'mime',
    'size',
    'createdAt',
    'snippet',
    'mode',
  };

  factory FileHit.fromJson(Object? value) {
    if (value is! Map) throw const FormatException('文件命中无效');
    _exactKeys(value, _keys);
    final size = value['size'];
    if (size is! int || size < 0) {
      throw const FormatException('文件命中无效');
    }
    return FileHit(
      attachmentId: _id(value['attachmentId'], 'attachment'),
      conversationId: _id(value['conversationId'], 'conversation'),
      name: _string(value, 'name'),
      kind: _string(value, 'kind', allowEmpty: false),
      mime: _string(value, 'mime', allowEmpty: false),
      size: size,
      createdAt: _utc(value, 'createdAt'),
      snippet: _string(value, 'snippet'),
      mode: _mode(value['mode']),
    );
  }
}

/// A URL extracted from a visible, non-recalled message.
class LinkHit extends SearchHit {
  const LinkHit({
    required this.conversationId,
    required this.messageId,
    required this.seq,
    required this.senderId,
    required this.url,
    required this.domain,
    required this.snippet,
    required this.sentAt,
    required this.mode,
  });

  final String conversationId;
  final String messageId;
  final int seq;
  final String senderId;
  final String url;

  /// The URL host as the host echoed it (wire key `domain`).
  final String domain;
  final String snippet;
  final DateTime sentAt;
  final SearchHitMode mode;

  @override
  SearchDomain get hitDomain => SearchDomain.link;

  @override
  String get stableKey => '$messageId|$url';

  static const _keys = {
    'conversationId',
    'messageId',
    'seq',
    'senderId',
    'url',
    'domain',
    'snippet',
    'sentAt',
    'mode',
  };

  factory LinkHit.fromJson(Object? value) {
    if (value is! Map) throw const FormatException('链接命中无效');
    _exactKeys(value, _keys);
    final seq = value['seq'];
    if (seq is! int || seq < 1) throw const FormatException('链接命中无效');
    final url = _string(value, 'url', allowEmpty: false);
    final parsed = Uri.tryParse(url);
    if (parsed == null ||
        (parsed.scheme != 'http' && parsed.scheme != 'https') ||
        parsed.host.isEmpty) {
      throw const FormatException('链接命中地址无效');
    }
    return LinkHit(
      conversationId: _id(value['conversationId'], 'conversation'),
      messageId: _id(value['messageId'], 'message'),
      seq: seq,
      senderId: _id(value['senderId'], 'account'),
      url: url,
      domain: _string(value, 'domain', allowEmpty: false),
      snippet: _string(value, 'snippet'),
      sentAt: _utc(value, 'sentAt'),
      mode: _mode(value['mode']),
    );
  }
}

/// One of the caller's own favorites whose source message is still visible.
class FavoriteHit extends SearchHit {
  const FavoriteHit({
    required this.id,
    required this.kind,
    required this.messageId,
    required this.conversationId,
    required this.title,
    required this.content,
    required this.tags,
    required this.note,
    required this.createdAt,
    required this.mode,
  });

  final String id;
  final String kind;
  final String? messageId;
  final String? conversationId;
  final String title;
  final String content;

  /// Null when the host has no tags; never coerced to an invented value.
  final List<String>? tags;
  final String? note;
  final DateTime createdAt;
  final SearchHitMode mode;

  @override
  SearchDomain get hitDomain => SearchDomain.favorite;

  @override
  String get stableKey => id;

  bool get hasSourceMessage =>
      messageId != null &&
      messageId!.isNotEmpty &&
      conversationId != null &&
      conversationId!.isNotEmpty;

  static const _keys = {
    'id',
    'kind',
    'messageId',
    'conversationId',
    'title',
    'content',
    'tags',
    'note',
    'createdAt',
    'mode',
  };

  factory FavoriteHit.fromJson(Object? value) {
    if (value is! Map) throw const FormatException('收藏命中无效');
    _exactKeys(value, _keys);
    final messageId = value['messageId'];
    final conversationId = value['conversationId'];
    final note = value['note'];
    final tagsRaw = value['tags'];
    if (note != null && note is! String) {
      throw const FormatException('收藏命中无效');
    }
    return FavoriteHit(
      id: _id(value['id'], 'favorite'),
      kind: _string(value, 'kind', allowEmpty: false),
      messageId: messageId == null ? null : _id(messageId, 'message'),
      conversationId: conversationId == null
          ? null
          : _id(conversationId, 'conversation'),
      title: _string(value, 'title'),
      content: _string(value, 'content'),
      tags: tagsRaw == null ? null : _stringList(tagsRaw),
      note: note as String?,
      createdAt: _utc(value, 'createdAt'),
      mode: _mode(value['mode']),
    );
  }
}

/// A moment (动态) currently visible to the caller.
class MomentHit extends SearchHit {
  const MomentHit({
    required this.momentId,
    required this.authorId,
    required this.authorName,
    required this.text,
    required this.topics,
    required this.createdAt,
    required this.mode,
  });

  final String momentId;
  final String authorId;
  final String authorName;
  final String text;
  final List<String> topics;
  final DateTime createdAt;
  final SearchHitMode mode;

  @override
  SearchDomain get hitDomain => SearchDomain.moment;

  @override
  String get stableKey => momentId;

  static const _keys = {
    'momentId',
    'authorId',
    'authorName',
    'text',
    'topics',
    'createdAt',
    'mode',
  };

  factory MomentHit.fromJson(Object? value) {
    if (value is! Map) throw const FormatException('动态命中无效');
    _exactKeys(value, _keys);
    return MomentHit(
      momentId: _id(value['momentId'], 'moment'),
      authorId: _id(value['authorId'], 'account'),
      authorName: _string(value, 'authorName', allowEmpty: false),
      text: _string(value, 'text'),
      topics: _stringList(value['topics']),
      createdAt: _utc(value, 'createdAt'),
      mode: _mode(value['mode']),
    );
  }
}

SearchHit _parseHit(SearchDomain domain, Object? value) => switch (domain) {
  SearchDomain.message => MessageHit.fromJson(value),
  SearchDomain.conversation => ConversationHit.fromJson(value),
  SearchDomain.file => FileHit.fromJson(value),
  SearchDomain.link => LinkHit.fromJson(value),
  SearchDomain.favorite => FavoriteHit.fromJson(value),
  SearchDomain.moment => MomentHit.fromJson(value),
  SearchDomain.all => throw const FormatException('搜索类型不受支持'),
};

/// Typed outcome of one search read. Transport errors never reach the UI raw.
sealed class SearchOutcome {
  const SearchOutcome();

  @override
  String toString() => 'SearchOutcome(${runtimeType.toString()})';
}

/// The host answered with zero or more validated hits.
///
/// A paged read mirrors the host's truncation envelope: [hasMore] is true only
/// when the host stopped before exhausting the searchable history, and
/// [nextCursor] is then the opaque cursor for the next call. A legacy message
/// host that ignores `paged` answers `{hits}` only: it is treated as complete
/// and flagged with [legacyRangeLimited] so the UI can show 「本次搜索范围有限」
/// instead of claiming full coverage.
class SearchLoaded<T extends SearchHit> extends SearchOutcome {
  const SearchLoaded(
    this.hits, {
    this.domain = SearchDomain.message,
    this.hasMore = false,
    this.nextCursor,
    this.legacyRangeLimited = false,
  }) : assert(!hasMore || nextCursor != null, 'hasMore 必须携带 nextCursor');

  final List<T> hits;
  final SearchDomain domain;

  /// Whether the host stopped early and more searchable history remains.
  /// This is a truncation signal, not a promise that more matches exist.
  final bool hasMore;

  /// Opaque cursor for the next page, present exactly when [hasMore] is true.
  final String? nextCursor;

  /// True when an old host answered the message-only legacy `{hits}` shape:
  /// the page is complete as far as the old host can tell, but its range is
  /// limited and no continuation exists.
  final bool legacyRangeLimited;

  bool get isEmpty => hits.isEmpty;

  @override
  String toString() =>
      'SearchLoaded(${hits.length} hits${hasMore ? ', hasMore' : ''})';
}

/// The caller is not authenticated, or the host denied this account.
/// This is **not** an empty result: nothing about coverage is known.
class SearchUnauthenticated extends SearchOutcome {
  const SearchUnauthenticated();
}

/// The host was unreachable, failed, rejected the request, or timed out.
class SearchUnavailable extends SearchOutcome {
  const SearchUnavailable();
}

/// The host answered, but the payload broke the contract. Nothing is used.
class SearchMalformed extends SearchOutcome {
  const SearchMalformed();
}

/// 宿主明确拒绝了搜索参数（400）：用户改关键词/参数即可，不是故障。
class SearchInvalidArgument extends SearchOutcome {
  const SearchInvalidArgument();
}

/// An old host rejected a non-message domain: the domain is unsupported there,
/// which is different from "no results" and from a generic bad argument.
class SearchLegacyUnsupported extends SearchOutcome {
  const SearchLegacyUnsupported(this.domain);

  final SearchDomain domain;
}

class SearchApi {
  SearchApi(this.connection);

  final HostConnection connection;

  /// Host bound on `q` (see `MessagesModule._search`).
  static const int maxQueryLength = 200;

  /// Host bound on `limit`.
  static const int maxLimit = 100;

  /// Host bound on the opaque `cursor` (see `MessageSearchService._decodeCursor`).
  static const int maxCursorLength = 4096;

  /// Host-accepted attachment kinds for the file domain.
  static const Set<String> fileKinds = {
    'file',
    'image',
    'video',
    'voice',
    'text',
    'live2d',
  };

  /// Host-accepted favorite kinds.
  static const Set<String> favoriteKinds = {'text', 'message', 'link', 'file'};

  /// Host bound on one favorite tag after trimming.
  static const int maxTagLength = 50;

  /// One explicit `GET /search` read in any of the six domains.
  ///
  /// An empty or whitespace-only [query] is a client-side `FormatException`:
  /// no request is sent, because the host would reject it as a bad query.
  /// Returns a [SearchOutcome] for every transport/server failure; only a
  /// locally invalid argument throws.
  ///
  /// By default this keeps the legacy one-shot behaviour: the request carries
  /// no `paged` parameter and the response must be exactly `{hits}` (message)
  /// or `{type, hits}` (file/favorite). With [paged] the request asks for the
  /// truncation envelope (`paged=1`, plus [cursor] for a continuation).
  ///
  /// Older hosts:
  /// * A message host that ignores `paged` answers `{hits}` only; that is
  ///   accepted as a complete but range-limited result.
  /// * A message host that rejects the unknown `paged` parameter with `400
  ///   invalid_argument` gets exactly one retry in the legacy request shape. A
  ///   continuation (one that already carries [cursor]) is never retried.
  /// * A non-message domain rejected with `400 invalid_argument` is reported
  ///   as [SearchLegacyUnsupported], never retried and never shown as empty.
  ///
  /// Filter matrix (invalid combinations throw before any transport call):
  /// message: conversationId/senderId/kind(MessageKind)/from/to;
  /// conversation: kind(group|direct); file: conversationId/senderId/kind/
  /// from/to; link: conversationId/senderId/from/to; favorite: kind/tag/
  /// from/to; moment: authorId/from/to.
  Future<SearchOutcome> searchMessages(
    String query, {
    int limit = 50,
    String? conversationId,
    String? senderId,
    Object? kind,
    String? tag,
    String? authorId,
    DateTime? from,
    DateTime? to,
    String type = 'message',
    bool retryAuthentication = true,
    bool paged = false,
    String? cursor,
  }) async {
    final trimmed = query.trim();
    if (trimmed.isEmpty || trimmed.length > maxQueryLength) {
      throw const FormatException('搜索关键词无效');
    }
    if (limit < 1 || limit > maxLimit) {
      throw const FormatException('搜索条数参数无效');
    }
    final domain = SearchDomain.fromWire(type);
    if (domain == null) throw const FormatException('搜索类型不受支持');
    if (cursor != null &&
        (!paged || cursor.isEmpty || cursor.length > maxCursorLength)) {
      throw const FormatException('搜索游标参数无效');
    }
    // The host exposes conversation/link/moment only in paged form.
    if (!paged &&
        (domain == SearchDomain.conversation ||
            domain == SearchDomain.link ||
            domain == SearchDomain.moment)) {
      throw const FormatException('该搜索域仅支持分页查询');
    }
    if (from != null && to != null && from.toUtc().isAfter(to.toUtc())) {
      throw const FormatException('搜索时间范围无效');
    }

    final parameters = <String, String>{
      'q': trimmed,
      'type': domain.wire,
      'limit': '$limit',
    };
    // Conversation/sender/uploader filter (message, file, link).
    if (conversationId != null) {
      if (domain != SearchDomain.message &&
          domain != SearchDomain.file &&
          domain != SearchDomain.link) {
        throw const FormatException('该搜索域不支持会话筛选');
      }
      try {
        parameters['conversationId'] = validateId(
          conversationId,
          kind: 'conversation',
        );
      } on FormatException {
        throw const FormatException('搜索会话参数无效');
      }
    }
    if (senderId != null) {
      if (domain != SearchDomain.message &&
          domain != SearchDomain.file &&
          domain != SearchDomain.link) {
        throw const FormatException('该搜索域不支持发送者筛选');
      }
      try {
        parameters['senderId'] = validateId(senderId, kind: 'account');
      } on FormatException {
        throw const FormatException('搜索发送者参数无效');
      }
    }
    if (authorId != null) {
      if (domain != SearchDomain.moment) {
        throw const FormatException('该搜索域不支持作者筛选');
      }
      try {
        parameters['authorId'] = validateId(authorId, kind: 'account');
      } on FormatException {
        throw const FormatException('搜索作者参数无效');
      }
    }
    if (tag != null) {
      final normalized = tag.trim();
      if (domain != SearchDomain.favorite ||
          normalized.isEmpty ||
          normalized.length > maxTagLength) {
        throw const FormatException('搜索标签参数无效');
      }
      parameters['tag'] = normalized;
    }
    if (kind != null) {
      switch (domain) {
        case SearchDomain.all:
          throw const FormatException('搜索类型不受支持');
        case SearchDomain.message:
          if (kind is! MessageKind) {
            throw const FormatException('搜索消息类型参数无效');
          }
          parameters['kind'] = kind.wire;
        case SearchDomain.conversation:
          if (ConversationKind.fromWire('$kind') == null) {
            throw const FormatException('搜索会话类型参数无效');
          }
          parameters['kind'] = '$kind';
        case SearchDomain.file:
          if (kind is! String || !fileKinds.contains(kind.trim())) {
            throw const FormatException('搜索文件类型参数无效');
          }
          parameters['kind'] = kind.trim();
        case SearchDomain.favorite:
          if (kind is! String || !favoriteKinds.contains(kind.trim())) {
            throw const FormatException('搜索收藏类型参数无效');
          }
          parameters['kind'] = kind.trim();
        case SearchDomain.link:
        case SearchDomain.moment:
          throw const FormatException('该搜索域不支持类型筛选');
      }
    }
    if (from != null) parameters['from'] = from.toUtc().toIso8601String();
    if (to != null) parameters['to'] = to.toUtc().toIso8601String();
    if (paged) parameters['paged'] = '1';
    if (cursor != null) parameters['cursor'] = cursor;

    final Map<String, Object?> json;
    try {
      json = await connection.request(
        'GET',
        Routes.search,
        query: parameters,
        retryAuthentication: retryAuthentication,
      );
    } on HostRequestException catch (error) {
      if (paged &&
          cursor == null &&
          error.failure.code == FailureCode.invalidArgument) {
        if (domain != SearchDomain.message) {
          // Old hosts know only the message domain: say so honestly.
          return SearchLegacyUnsupported(domain);
        }
        // The host did not recognise `paged`. Retry once in the legacy shape
        // and treat the answer as a complete but range-limited result.
        parameters.remove('paged');
        final Map<String, Object?> legacy;
        try {
          legacy = await connection.request(
            'GET',
            Routes.search,
            query: parameters,
            retryAuthentication: retryAuthentication,
          );
        } on HostRequestException catch (legacyError) {
          return _classify(legacyError);
        } on SocketException {
          return const SearchUnavailable();
        } on HttpException {
          return const SearchUnavailable();
        } on TimeoutException {
          return const SearchUnavailable();
        } on FormatException {
          return const SearchMalformed();
        }
        try {
          return _parse(legacy, domain, paged: false, legacyRequest: true);
        } on FormatException {
          return const SearchMalformed();
        }
      }
      return _classify(error);
    } on SocketException {
      return const SearchUnavailable();
    } on HttpException {
      return const SearchUnavailable();
    } on TimeoutException {
      return const SearchUnavailable();
    } on FormatException {
      return const SearchMalformed();
    }
    try {
      return _parse(json, domain, paged: paged);
    } on FormatException {
      return const SearchMalformed();
    }
  }

  static SearchOutcome _classify(HostRequestException error) =>
      switch (error.failure.code) {
        FailureCode.invalidArgument => const SearchInvalidArgument(),
        FailureCode.unauthenticated ||
        FailureCode.forbidden => const SearchUnauthenticated(),
        _ => const SearchUnavailable(),
      };

  /// Strict envelope parsing per domain.
  ///
  /// message legacy/paged: `{hits}` / `{hits, hasMore, nextCursor?}` (no type
  /// echo). file/favorite legacy: exactly `{type, hits}`. Other paged domains:
  /// `{type, hits, hasMore, nextCursor?}` with the type echo matching the
  /// request. A message host that ignores `paged` may answer `{hits}` only;
  /// that is the sole accepted missing-`hasMore` shape and is range-limited.
  static SearchLoaded _parse(
    Map<String, Object?> json,
    SearchDomain domain, {
    required bool paged,
    bool legacyRequest = false,
  }) {
    final rows = json['hits'];
    if (rows is! List) throw const FormatException('搜索响应无效');
    if (domain == SearchDomain.message) {
      final List<MessageHit> messages = List<MessageHit>.unmodifiable(
        rows.map(MessageHit.fromJson),
      );
      const allowed = {'hits', 'hasMore', 'nextCursor'};
      if (json.keys.any((key) => !allowed.contains(key))) {
        throw const FormatException('搜索响应无效');
      }
      if (!paged) {
        if (json.length != 1) throw const FormatException('搜索响应无效');
        final SearchLoaded<MessageHit> legacy = SearchLoaded(
          messages,
          legacyRangeLimited: legacyRequest,
        );
        return legacy;
      }
      if (!json.containsKey('hasMore')) {
        // Only a legacy message host ignoring `paged` may omit the envelope.
        if (json.containsKey('nextCursor')) {
          throw const FormatException('搜索响应无效');
        }
        final SearchLoaded<MessageHit> limited = SearchLoaded(
          messages,
          legacyRangeLimited: true,
        );
        return limited;
      }
      final hasMore = json['hasMore'];
      if (hasMore is! bool) throw const FormatException('搜索响应无效');
      final nextCursor = json['nextCursor'];
      if (!hasMore) {
        if (json.containsKey('nextCursor')) {
          throw const FormatException('搜索响应无效');
        }
        final SearchLoaded<MessageHit> complete = SearchLoaded(messages);
        return complete;
      }
      if (nextCursor is! String ||
          nextCursor.isEmpty ||
          nextCursor.length > maxCursorLength) {
        throw const FormatException('搜索响应无效');
      }
      final SearchLoaded<MessageHit> truncated = SearchLoaded(
        messages,
        hasMore: true,
        nextCursor: nextCursor,
      );
      return truncated;
    }

    final hits = List<SearchHit>.unmodifiable(
      rows.map((row) => _parseHit(domain, row)),
    );

    if (domain != SearchDomain.message) {
      if (json['type'] != domain.wire) {
        throw const FormatException('搜索响应类型不匹配');
      }
      final legacyTyped =
          !paged &&
          (domain == SearchDomain.file || domain == SearchDomain.favorite);
      final allowed = legacyTyped
          ? const {'type', 'hits'}
          : const {'type', 'hits', 'hasMore', 'nextCursor'};
      if (json.length > allowed.length ||
          json.keys.any((key) => !allowed.contains(key))) {
        throw const FormatException('搜索响应无效');
      }
      if (legacyTyped) return SearchLoaded(hits, domain: domain);
    } else {
      const allowed = {'hits', 'hasMore', 'nextCursor'};
      if (json.keys.any((key) => !allowed.contains(key))) {
        throw const FormatException('搜索响应无效');
      }
      if (!paged) {
        if (json.length != 1) throw const FormatException('搜索响应无效');
        return SearchLoaded(hits, legacyRangeLimited: legacyRequest);
      }
    }

    if (!json.containsKey('hasMore')) {
      // Only a legacy message host ignoring `paged` may omit the envelope.
      if (domain != SearchDomain.message || json.containsKey('nextCursor')) {
        throw const FormatException('搜索响应无效');
      }
      return SearchLoaded(hits, legacyRangeLimited: true);
    }
    final hasMore = json['hasMore'];
    if (hasMore is! bool) throw const FormatException('搜索响应无效');
    if (!hasMore) {
      if (json.containsKey('nextCursor')) {
        throw const FormatException('搜索响应无效');
      }
      return SearchLoaded(hits, domain: domain);
    }
    final nextCursor = json['nextCursor'];
    if (nextCursor is! String ||
        nextCursor.isEmpty ||
        nextCursor.length > maxCursorLength) {
      throw const FormatException('搜索响应无效');
    }
    return SearchLoaded(
      hits,
      domain: domain,
      hasMore: true,
      nextCursor: nextCursor,
    );
  }
}
