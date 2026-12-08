library;

export 'generated_image_attachment.dart' show GeneratedImageAttachment;

import 'dart:async';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'host_connection.dart';
import 'generated_image_attachment.dart';

/// 一条动态的可见范围。服务端是唯一判定方；客户端只原样回传用户选择。
enum MomentVisibility {
  self('self', '仅自己'),
  friends('friends', '好友可见'),
  all('all', '所有人可见');

  const MomentVisibility(this.wire, this.label);
  final String wire;
  final String label;

  static MomentVisibility? tryParse(String raw) {
    for (final value in values) {
      if (value.wire == raw) return value;
    }
    return null;
  }
}

/// 服务端返回的一条动态。严格解析：字段集合、类型、上下界全部校验，
/// 缺失必填字段或出现未知字段都按无效响应拒绝，不猜测也不做部分解析。
/// 唯一的例外是后加的附件/生成图元数据（见 [Moment.fromJson]）。
class Moment {
  const Moment({
    required this.id,
    required this.authorId,
    required this.authorName,
    required this.visibility,
    required this.text,
    required this.topics,
    required this.seq,
    required this.createdAt,
    required this.likeCount,
    required this.commentCount,
    required this.likedByMe,
    this.attachmentId,
    this.generated = false,
    this.generatedLabel,
  });

  final String id;
  final String authorId;
  final String authorName;
  final MomentVisibility visibility;
  final String text;
  final List<String> topics;
  final int seq;
  final DateTime createdAt;
  final int likeCount;
  final int commentCount;
  final bool likedByMe;
  final String? attachmentId;
  final bool generated;
  final String? generatedLabel;

  static const int maxTextLength = 2000;
  static const int maxTopics = 5;
  static const int maxTopicLength = 30;

  factory Moment.fromJson(Object? value) {
    final map = _object(value);
    // Pre-AC-12 hosts return only the base moment fields: attachment metadata and
    // the generated-image markers were added later. Those three keys are optional
    // metadata, so an older host's response decodes as an ordinary text moment
    // (generated=false, no attachment, no generated label) instead of failing the
    // whole feed or publish receipt. Every other field stays required, unknown
    // keys are still rejected, and present values are still fully validated.
    const requiredKeys = {
      'id',
      'authorId',
      'authorName',
      'visibility',
      'text',
      'topics',
      'seq',
      'createdAt',
      'likeCount',
      'commentCount',
      'likedByMe',
    };
    const optionalKeys = {'attachmentId', 'generated', 'generatedLabel'};
    if (!requiredKeys.every(map.containsKey) ||
        map.keys.any(
          (key) => !requiredKeys.contains(key) && !optionalKeys.contains(key),
        )) {
      throw const FormatException();
    }
    final text = _string(map['text']);
    final visibility = MomentVisibility.tryParse(_string(map['visibility']));
    final topics = _topics(map['topics']);
    final createdAt = _utc(map['createdAt']);
    final likedByMe = map['likedByMe'];
    final attachmentId = map['attachmentId'];
    final generated = map['generated'] ?? false;
    final generatedLabel = map['generatedLabel'];
    if (text.trim().isEmpty ||
        text.length > maxTextLength ||
        visibility == null ||
        likedByMe is! bool ||
        (attachmentId != null && attachmentId is! String) ||
        generated is! bool ||
        (generatedLabel != null && generatedLabel is! String) ||
        (generated
            ? attachmentId == null || generatedLabel == null
            : generatedLabel != null)) {
      throw const FormatException();
    }
    return Moment(
      id: _id(map['id']),
      authorId: _id(map['authorId']),
      authorName: _name(map['authorName']),
      visibility: visibility,
      text: text,
      topics: topics,
      seq: _positiveInt(map['seq']),
      createdAt: createdAt,
      likeCount: _nonNegativeInt(map['likeCount']),
      commentCount: _nonNegativeInt(map['commentCount']),
      likedByMe: likedByMe,
      attachmentId: attachmentId == null ? null : _id(attachmentId),
      generated: generated,
      generatedLabel: generatedLabel as String?,
    );
  }

  /// 仅用于把宿主回执（点赞数/已赞）应用到本地行，不改变服务端权威状态。
  Moment copyWith({
    int? likeCount,
    int? commentCount,
    bool? likedByMe,
    String? attachmentId,
    bool? generated,
    String? generatedLabel,
  }) => Moment(
    id: id,
    authorId: authorId,
    authorName: authorName,
    visibility: visibility,
    text: text,
    topics: topics,
    seq: seq,
    createdAt: createdAt,
    likeCount: likeCount ?? this.likeCount,
    commentCount: commentCount ?? this.commentCount,
    likedByMe: likedByMe ?? this.likedByMe,
    attachmentId: attachmentId ?? this.attachmentId,
    generated: generated ?? this.generated,
    generatedLabel: generatedLabel ?? this.generatedLabel,
  );
}

/// 一条评论。评论继承其动态的可见性，客户端不缓存也不推断权限。
class MomentComment {
  const MomentComment({
    required this.id,
    required this.momentId,
    required this.authorId,
    required this.authorName,
    required this.text,
    required this.createdAt,
  });

  final String id;
  final String momentId;
  final String authorId;
  final String authorName;
  final String text;
  final DateTime createdAt;

  static const int maxTextLength = 500;

  factory MomentComment.fromJson(Object? value) {
    final map = _object(value);
    _exact(map, const {
      'id',
      'momentId',
      'authorId',
      'authorName',
      'text',
      'createdAt',
    });
    final text = _string(map['text']);
    if (text.trim().isEmpty || text.length > maxTextLength) {
      throw const FormatException();
    }
    return MomentComment(
      id: _id(map['id']),
      momentId: _id(map['momentId']),
      authorId: _id(map['authorId']),
      authorName: _name(map['authorName']),
      text: text,
      createdAt: _utc(map['createdAt']),
    );
  }
}

/// 一页信息流。`afterSeq` 是向下翻页游标（只取 seq 更小的更早动态）。
class MomentFeed {
  const MomentFeed({
    required this.moments,
    required this.hasMore,
    required this.nextAfterSeq,
  });

  final List<Moment> moments;
  final bool hasMore;
  final int? nextAfterSeq;

  factory MomentFeed.fromJson(Object? value) {
    final map = _object(value);
    _exact(map, const {'moments', 'hasMore', 'nextAfterSeq'});
    final raw = map['moments'];
    final hasMore = map['hasMore'];
    final next = map['nextAfterSeq'];
    if (raw is! List || hasMore is! bool || (next != null && next is! int)) {
      throw const FormatException();
    }
    final moments = <Moment>[for (final row in raw) Moment.fromJson(row)];
    if (next is int &&
        (next < 0 || (moments.isNotEmpty && next != moments.last.seq))) {
      throw const FormatException();
    }
    return MomentFeed(
      moments: List<Moment>.unmodifiable(moments),
      hasMore: hasMore,
      nextAfterSeq: next as int?,
    );
  }
}

/// 点赞/取消点赞后的权威计数回执。
class MomentLikeState {
  const MomentLikeState({required this.liked, required this.likeCount});
  final bool liked;
  final int likeCount;
}

/// 动态/点赞/评论的 HTTP 适配器。
///
/// 读走有界 GET，写一律 `retryAuthentication: false`（失败不自动重放）；
/// 宿主错误映射为 [HostRequestException]，响应体永不回显到 UI。
class MomentsApi {
  MomentsApi(this.connection);

  final HostConnection connection;

  static const int maxFeedResponseBytes = 256 * 1024;
  static const int maxCommentsResponseBytes = 64 * 1024;
  static const int maxLimit = 50;
  static const int maxTopics = 5;

  static const _unavailable = HostRequestException(
    Failure(FailureCode.unavailable, '宿主暂不可用'),
  );

  Future<MomentFeed> list({
    int? afterSeq,
    int limit = 20,
    String? topic,
  }) async {
    if (limit < 1 || limit > maxLimit) {
      throw const FormatException('动态分页参数非法');
    }
    if (afterSeq != null && afterSeq < 0) {
      throw const FormatException('动态分页参数非法');
    }
    String? cleanTopic;
    if (topic != null) {
      cleanTopic = topic.trim();
      if (cleanTopic.isEmpty || cleanTopic.length > Moment.maxTopicLength) {
        throw const FormatException('动态话题非法');
      }
    }
    final query = <String, String>{
      'limit': '$limit',
      'afterSeq': ?afterSeq?.toString(),
      'topic': ?cleanTopic,
    };
    return _guard('动态列表响应无效', () async {
      final json = await connection.getBoundedJsonWithQuery(
        Routes.moments,
        query: query,
        maxResponseBytes: maxFeedResponseBytes,
      );
      return MomentFeed.fromJson(json);
    });
  }

  /// 发布一条动态。
  ///
  /// [clientMomentId] 是离线队列重放时的幂等键：非空时随请求体发送，宿主按
  /// 「作者 + key」去重并原样返回既有动态；为空时保持旧请求体（不含该字段）。
  /// 旧版宿主对未知 body 字段严格拒绝（400），因此该字段只在需要幂等时出现，
  /// 且客户端遇到 `invalidArgument` 时按永久失败保留待同步行、不静默丢弃。
  Future<Moment> create({
    required String text,
    required MomentVisibility visibility,
    List<String> topics = const [],
    String? clientMomentId,
  }) async {
    if (text.trim().isEmpty || text.length > Moment.maxTextLength) {
      throw const FormatException('动态正文需为 1–2000 字');
    }
    if (clientMomentId != null) {
      try {
        validateId(clientMomentId, kind: 'clientMomentId');
      } on FormatException {
        throw const FormatException('离线动态标识非法');
      }
    }
    final cleanTopics = <String>[];
    final seen = <String>{};
    for (final raw in topics) {
      final topic = raw.trim();
      if (topic.isEmpty || topic.length > Moment.maxTopicLength) {
        throw const FormatException('话题最多 5 个，每个 1–30 字');
      }
      if (!seen.add(topic)) throw const FormatException('话题不能重复');
      cleanTopics.add(topic);
    }
    if (cleanTopics.length > maxTopics) {
      throw const FormatException('话题最多 5 个，每个 1–30 字');
    }
    return _guard('发布动态响应无效', () async {
      final json = await connection.request(
        'POST',
        Routes.moments,
        body: <String, Object?>{
          'text': text,
          'visibility': visibility.wire,
          'topics': cleanTopics,
          'clientMomentId': ?clientMomentId,
        },
        retryAuthentication: false,
      );
      return Moment.fromJson(json);
    });
  }

  Future<GeneratedImageAttachment> readAttachment(String momentId) async {
    final path = _momentPath(Routes.momentAttachment, momentId);
    return _guard('动态图片响应无效', () async {
      final json = await connection.getBoundedJson(
        path,
        maxResponseBytes: GeneratedImageAttachment.maxResponseBytes,
      );
      return GeneratedImageAttachment.fromJson(json);
    });
  }

  Future<void> delete(String momentId) async =>
      _writeEmpty('DELETE', _momentPath(Routes.moment, momentId));

  Future<MomentLikeState> like(String momentId) =>
      _like('POST', momentId, duplicateKey: 'duplicate');

  Future<MomentLikeState> unlike(String momentId) =>
      _like('DELETE', momentId, duplicateKey: 'removed');

  Future<MomentLikeState> _like(
    String method,
    String momentId, {
    required String duplicateKey,
  }) async {
    final path = _momentPath(Routes.momentLikes, momentId);
    return _guard('点赞响应无效', () async {
      final json = await connection.request(
        method,
        path,
        retryAuthentication: false,
      );
      _exact(json, {'liked', duplicateKey, 'likeCount'});
      final liked = json['liked'];
      final changed = json[duplicateKey];
      if (liked is! bool || changed is! bool) throw const FormatException();
      return MomentLikeState(
        liked: liked,
        likeCount: _nonNegativeInt(json['likeCount']),
      );
    });
  }

  Future<List<MomentComment>> listComments(String momentId) async {
    final path = _momentPath(Routes.momentComments, momentId);
    return _guard('评论列表响应无效', () async {
      final json = await connection.getBoundedJson(
        path,
        maxResponseBytes: maxCommentsResponseBytes,
      );
      _exact(json, {'comments', 'commentCount'});
      final raw = json['comments'];
      if (raw is! List) throw const FormatException();
      final comments = <MomentComment>[
        for (final row in raw) MomentComment.fromJson(row),
      ];
      if (_nonNegativeInt(json['commentCount']) != comments.length) {
        throw const FormatException();
      }
      return List<MomentComment>.unmodifiable(comments);
    });
  }

  Future<MomentComment> addComment(String momentId, String text) async {
    final path = _momentPath(Routes.momentComments, momentId);
    if (text.trim().isEmpty || text.length > MomentComment.maxTextLength) {
      throw const FormatException('评论需为 1–500 字');
    }
    return _guard('评论响应无效', () async {
      final json = await connection.request(
        'POST',
        path,
        body: <String, Object?>{'text': text},
        retryAuthentication: false,
      );
      _exact(json, {
        'id',
        'momentId',
        'authorId',
        'authorName',
        'text',
        'createdAt',
        'commentCount',
      });
      final comment = MomentComment.fromJson(<String, Object?>{
        for (final entry in json.entries)
          if (entry.key != 'commentCount') entry.key: entry.value,
      });
      if (_nonNegativeInt(json['commentCount']) < 1 ||
          comment.momentId != momentId) {
        throw const FormatException();
      }
      return comment;
    });
  }

  Future<void> deleteComment(String momentId, String commentId) async =>
      _writeEmpty('DELETE', _commentPath(momentId, commentId));

  Future<void> _writeEmpty(String method, String path) =>
      _guard('动态操作响应无效', () async {
        final response = await connection.request(
          method,
          path,
          retryAuthentication: false,
          allowEmptySuccess: true,
        );
        if (response.isNotEmpty) throw const FormatException();
      });

  Future<T> _guard<T>(
    String invalidMessage,
    Future<T> Function() action,
  ) async {
    try {
      return await action();
    } on FormatException {
      throw FormatException(invalidMessage);
    } on SocketException {
      throw _unavailable;
    } on HttpException {
      throw _unavailable;
    } on TimeoutException {
      throw _unavailable;
    }
  }

  String _momentPath(String route, String momentId) {
    validateId(momentId, kind: 'moment');
    return route.replaceFirst('{momentId}', Uri.encodeComponent(momentId));
  }

  String _commentPath(String momentId, String commentId) {
    validateId(momentId, kind: 'moment');
    validateId(commentId, kind: 'comment');
    return Routes.momentComment
        .replaceFirst('{momentId}', Uri.encodeComponent(momentId))
        .replaceFirst('{commentId}', Uri.encodeComponent(commentId));
  }
}

// ---- 严格解析工具：任何不符都抛 FormatException，不返回半成品。----

Map<String, Object?> _object(Object? value) {
  if (value is! Map) throw const FormatException();
  return value.cast<String, Object?>();
}

void _exact(Map<String, Object?> map, Set<String> keys) {
  if (map.length != keys.length || map.keys.any((key) => !keys.contains(key))) {
    throw const FormatException();
  }
}

String _string(Object? value) {
  if (value is! String) throw const FormatException();
  return value;
}

String _id(Object? value) {
  final id = _string(value);
  validateId(id);
  return id;
}

String _name(Object? value) {
  final name = _string(value);
  if (name.trim().isEmpty || name.length > 100) throw const FormatException();
  return name;
}

int _nonNegativeInt(Object? value) {
  if (value is! int || value < 0) throw const FormatException();
  return value;
}

int _positiveInt(Object? value) {
  if (value is! int || value < 1) throw const FormatException();
  return value;
}

DateTime _utc(Object? value) {
  final raw = _string(value);
  final parsed = DateTime.tryParse(raw);
  if (parsed == null) throw const FormatException();
  return parsed.toUtc();
}

List<String> _topics(Object? value) {
  if (value is! List || value.length > Moment.maxTopics) {
    throw const FormatException();
  }
  final topics = <String>[];
  for (final raw in value) {
    final topic = _string(raw).trim();
    if (topic.isEmpty || topic.length > Moment.maxTopicLength) {
      throw const FormatException();
    }
    topics.add(topic);
  }
  return List<String>.unmodifiable(topics);
}
