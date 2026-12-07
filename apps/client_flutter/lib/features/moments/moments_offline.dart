/// 本机加密离线朋友圈：只缓存当前账号本人（及其本人 AI，若服务端未来支持）
/// 的动态，并把离线发布/删除排入有界队列，联网后幂等重放。
///
/// 边界（与工单/CONTRACT-v1 §A 一致，报告里也要如实记录）：
/// * 离线只允许「本人人类内容」的发布与删除；点赞/评论不做离线队列，直接抛
///   [FailureCode.unavailable] 让页面诚实提示。离线「编辑」只指发布前草稿，
///   不实现编辑已发布动态（宿主没有 PATCH）。
/// * `@自己的 AI` 只是正文文本；AI 自主发动态/评论是宿主既有缺口（403
///   fail-closed），这里不伪造，也不缓存他人内容。
/// * 队列重放必须携带 `clientMomentId` 幂等键；宿主升级前会拒绝未知 body
///   字段，客户端把 `invalidArgument` 当永久失败保留「同步失败」提示，不静默
///   丢弃、也不退回无 key 重发（会破坏「一条离线动态只出现一次」的保证）。
/// * 持久化只有一个 section：[offlineMomentsSection]，经账号级
///   [ClientPersistence]（Android 为 Keystore vault）落盘，只存本人 id、正文
///   与话题，不存好友/他人数据，也不写明文文件。
library;

import 'dart:typed_data';

import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:jingyu_core/jingyu_core.dart';

import '../../net/host_connection.dart';
import '../../net/moments_api.dart';

/// 离线朋友圈在账号持久化里的 section key。
const String offlineMomentsSection = 'moments.offline.v1';

/// section 格式版本；未知版本按「坏缓存」容忍为空缓存，不猜测字段。
const int offlineMomentsVersion = 1;

/// 缓存上限：只保留最近 200 条已同步的本人动态（待同步行另计）。
const int offlineMomentsMaxCached = 200;

/// 待同步队列上限；满了就诚实失败，不悄悄丢用户内容。
const int offlineMomentsMaxPending = 100;

final RegExp _offlineIdPattern = RegExp(r'^[A-Za-z0-9_-]{1,64}$');

/// 离线/在线统一的朋友圈数据源。
///
/// `storage` 是当前账号的 [ClientPersistence]（Android 为 Keystore 加密
/// vault，测试使用文件适配器）；`ownerId` 限定缓存/队列只属于这个账号，
/// 解码时也会丢弃其他作者的缓存行（隐私硬约束）。`api` 为 null 表示本进程
/// 永不在线（例如未连接宿主），此时所有写操作都只能进入本机队列。
class OfflineMomentsRepository {
  OfflineMomentsRepository({
    required ClientPersistence storage,
    required String ownerId,
    MomentsApi Function()? api,
    required bool Function() isOnline,
    String? ownerDisplayName,
  }) : _storage = storage, // ignore: prefer_initializing_formals
       _ownerId = validateId(ownerId, kind: 'account'),
       _ownerDisplayName = _cleanDisplayName(ownerDisplayName, ownerId),
       _api = api, // ignore: prefer_initializing_formals
       _isOnline = isOnline; // ignore: prefer_initializing_formals

  final ClientPersistence _storage;
  final String _ownerId;

  /// 本机合成 pending 行时显示的作者名；未注入时回退为 ownerId（诚实可见）。
  final String _ownerDisplayName;
  final MomentsApi Function()? _api;
  final bool Function() _isOnline;

  /// 本仓库所有读写串行化，避免 feed 缓存与队列重放交叉覆盖。
  Future<void> _tail = Future<void>.value();

  bool _loaded = false;
  bool _offline = false;
  DateTime? _cachedAt;
  List<_CachedMoment> _moments = const <_CachedMoment>[];
  List<_PendingOp> _queue = const <_PendingOp>[];
  bool _queueCorrupt = false;
  Object? _rawQueue;
  int _localCounter = 0;

  static String _cleanDisplayName(String? raw, String ownerId) {
    if (raw == null) return ownerId;
    final name = raw.trim();
    if (name.isEmpty || name.length > 100) return ownerId;
    return name;
  }

  static const HostRequestException _offlineUnavailable = HostRequestException(
    Failure(FailureCode.unavailable, '离线时不能点赞或评论，联网后再试'),
  );

  /// 最近一次 feed 是否来自本机缓存（离线或瞬态失败回退）。
  bool get offline => _offline;

  /// 缓存写入时间（UTC）；从未成功缓存/同步时为 null。
  DateTime? get cachedAt => _cachedAt;

  /// 待同步发布 + 删除条数（含此前同步失败、等待下次重试的条目）。
  int get pendingCount => _queue.length;

  /// 标记为「同步失败」的队列条目数，供页面显示「N 条同步失败」。
  int get failedCount =>
      _queue.where((op) => op.failed || _cachedFailed(op.clientId)).length;

  bool _cachedFailed(String localId) =>
      _moments.any((row) => row.localId == localId && row.failed);

  /// 该 id 是否仍有未确认同步的本地操作（离线发布用 localId 作临时 id，
  /// 删除用服务端 id）。页面据此显示「待同步」小标签。
  bool isPending(String momentId) {
    for (final row in _moments) {
      if (row.localId == momentId && row.pending) return true;
    }
    for (final op in _queue) {
      if (op.op == _PendingOp.publish && op.clientId == momentId) return true;
      if (op.op == _PendingOp.delete && op.targetId == momentId) return true;
    }
    return false;
  }

  /// 读取信息流；回调 shape 与 [MomentsScreen] 的 `MomentsFeedLoader` 一致。
  Future<MomentFeed> loadFeed({int? afterSeq, int limit = 20, String? topic}) =>
      _serial(() => _loadFeed(afterSeq: afterSeq, limit: limit, topic: topic));

  Future<Moment> create({
    required String text,
    required MomentVisibility visibility,
    List<String> topics = const [],
  }) => _serial(
    () => _create(text: text, visibility: visibility, topics: topics),
  );

  Future<void> deleteMoment(String momentId) =>
      _serial(() => _delete(momentId));

  Future<MomentLikeState> like(String momentId) async {
    final api = _currentApi();
    if (api == null) throw _offlineUnavailable;
    return api.like(momentId);
  }

  Future<MomentLikeState> unlike(String momentId) async {
    final api = _currentApi();
    if (api == null) throw _offlineUnavailable;
    return api.unlike(momentId);
  }

  Future<List<MomentComment>> listComments(String momentId) async {
    final api = _currentApi();
    if (api == null) throw _offlineUnavailable;
    return api.listComments(momentId);
  }

  Future<MomentComment> addComment(String momentId, String text) async {
    final api = _currentApi();
    if (api == null) throw _offlineUnavailable;
    return api.addComment(momentId, text);
  }

  Future<void> deleteComment(String momentId, String commentId) async {
    final api = _currentApi();
    if (api == null) throw _offlineUnavailable;
    return api.deleteComment(momentId, commentId);
  }

  /// 联网后由 runtime 调用：按入队顺序幂等重放队列。
  ///
  /// 瞬态失败（unavailable/rateLimited/internal）停止并保留队列；永久失败
  /// 标记该行 `failed` 并继续；`notFound` 删除视为已达成目标。本地队列损坏
  /// 或响应用无法解析时抛 [FormatException]（runtime 记录日志，不把在线状态
  /// 打回离线）。
  Future<void> flush() => _serial(_flush);

  // ---- 内部实现 ----

  Future<T> _serial<T>(Future<T> Function() operation) {
    final next = _tail.then((_) => operation());
    _tail = next.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return next;
  }

  /// 在线工厂；`isOnline` 为 false（或未注入 api）时返回 null，永不在线。
  MomentsApi? _currentApi() {
    if (_api == null) return null;
    if (!_isOnline()) return null;
    return _api();
  }

  /// AC-12 生成配图字节：只在在线时读取宿主有界图片；离线/未连接诚实失败，
  /// 由朋友圈页面显示占位，不使用本地缓存伪造图片。
  Future<Uint8List> readAttachmentBytes(String momentId) async {
    final api = _currentApi();
    if (api == null) {
      throw const Failure(
        FailureCode.unavailable,
        'Moment image needs the host connection',
      );
    }
    return (await api.readAttachment(momentId)).bytes;
  }

  static bool _isTransient(FailureCode code) =>
      code == FailureCode.unavailable ||
      code == FailureCode.rateLimited ||
      code == FailureCode.internal;

  Future<void> _ensureLoaded() async {
    if (_loaded) return;
    Object? raw;
    try {
      raw = (await _storage.read())?[offlineMomentsSection];
    } on FormatException {
      // 快照本身无法解密：按空缓存容忍，下次写入会重建；不阻塞离线查看。
      raw = null;
    }
    var moments = <_CachedMoment>[];
    var queue = <_PendingOp>[];
    var queueCorrupt = false;
    Object? rawQueue;
    DateTime? cachedAt;
    final section = _asObject(raw);
    if (section != null && section['version'] == offlineMomentsVersion) {
      final rawMoments = section['moments'];
      if (rawMoments is List) {
        final seen = <String>{};
        for (final item in rawMoments) {
          final row = _CachedMoment.fromJson(item, ownerId: _ownerId);
          if (row == null || !seen.add(row.localId)) continue;
          moments.add(row);
        }
        moments = _trimCache(moments).toList();
      }
      final rawAt = section['cachedAt'];
      if (rawAt is String) cachedAt = DateTime.tryParse(rawAt)?.toUtc();

      rawQueue = section['queue'];
      final rawOps = rawQueue;
      if (rawOps == null) {
        queue = <_PendingOp>[];
      } else if (rawOps is! List) {
        queueCorrupt = true;
      } else {
        final seen = <String>{};
        for (final item in rawOps) {
          final op = _PendingOp.fromJson(item);
          if (op == null || !seen.add(op.clientId)) {
            queueCorrupt = true;
            break;
          }
          queue.add(op);
        }
        if (queue.length > offlineMomentsMaxPending) queueCorrupt = true;
        if (queueCorrupt) queue = <_PendingOp>[];
      }
    }
    _moments = List.unmodifiable(moments);
    _queue = List.unmodifiable(queue);
    _queueCorrupt = queueCorrupt;
    _rawQueue = rawQueue;
    _cachedAt = cachedAt;
    _loaded = true;
  }

  Future<MomentFeed> _loadFeed({
    required int? afterSeq,
    required int limit,
    required String? topic,
  }) async {
    if (limit < 1 || limit > MomentsApi.maxLimit) {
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
    await _ensureLoaded();
    final api = _currentApi();
    if (api != null) {
      try {
        final feed = await api.list(
          afterSeq: afterSeq,
          limit: limit,
          topic: cleanTopic,
        );
        // 只缓存本人行；缓存写失败不应挡住本次在线读取。
        await _cacheServerRows(feed.moments);
        _offline = false;
        return feed;
      } on HostRequestException catch (error) {
        if (!_isTransient(error.failure.code)) rethrow;
        // 瞬态失败回退本机缓存；鉴权/格式错误照旧抛出，不伪装成离线。
      }
    }
    return _cachedFeed(afterSeq: afterSeq, limit: limit, topic: cleanTopic);
  }

  MomentFeed _cachedFeed({
    required int? afterSeq,
    required int limit,
    required String? topic,
  }) {
    _offline = true;
    if (afterSeq != null) {
      return const MomentFeed(
        moments: <Moment>[],
        hasMore: false,
        nextAfterSeq: null,
      );
    }
    final pending = [
      for (final row in _moments)
        if (row.pending) row,
    ]..sort((a, b) => b.createdAt.compareTo(a.createdAt));
    final synced = [
      for (final row in _moments)
        if (!row.pending) row,
    ]..sort((a, b) => b.seq.compareTo(a.seq));
    var rows = <_CachedMoment>[...pending, ...synced];
    if (topic != null) {
      rows = [
        for (final row in rows)
          if (row.topics.contains(topic)) row,
      ];
    }
    if (rows.isEmpty) {
      return const MomentFeed(
        moments: <Moment>[],
        hasMore: false,
        nextAfterSeq: null,
      );
    }
    final page = rows.take(limit).toList(growable: false);
    final base = _localSeqBase();
    final moments = <Moment>[
      for (var index = 0; index < page.length; index++)
        page[index].toMoment(
          localSeq: page[index].pending ? base + index : page[index].seq,
        ),
    ];
    return MomentFeed(
      moments: List<Moment>.unmodifiable(moments),
      hasMore: false,
      nextAfterSeq: null,
    );
  }

  Future<void> _cacheServerRows(List<Moment> rows) async {
    final own = [
      for (final moment in rows)
        if (moment.authorId == _ownerId) moment,
    ];
    var next = <_CachedMoment>[..._moments];
    for (final moment in own) {
      final cached = _CachedMoment.fromMoment(moment, localId: moment.id);
      final existing = next.indexWhere(
        (row) => !row.pending && row.serverId == moment.id,
      );
      if (existing >= 0) {
        next[existing] = cached;
      } else {
        next.add(cached);
      }
    }
    next = _trimCache(next).toList(growable: false);
    _cachedAt = DateTime.now().toUtc();
    try {
      await _writeSnapshot(next, _queue);
    } on Exception {
      // 在线读取已经成功；本机缓存写失败只影响下次离线可见性。
    }
    _moments = List.unmodifiable(next);
  }

  Future<Moment> _create({
    required String text,
    required MomentVisibility visibility,
    required List<String> topics,
  }) async {
    if (text.trim().isEmpty || text.length > Moment.maxTextLength) {
      throw const FormatException('动态正文需为 1–2000 字');
    }
    final cleanTopics = _normalizeTopics(topics);
    await _ensureLoaded();
    final localId = _newLocalId();
    final api = _currentApi();
    if (api != null) {
      try {
        final moment = await api.create(
          text: text,
          visibility: visibility,
          topics: cleanTopics,
          clientMomentId: localId,
        );
        // 在线成功：缓存服务端行（仅本人），返回宿主回执。
        if (moment.authorId == _ownerId) {
          var next = <_CachedMoment>[..._moments];
          final existing = next.indexWhere((row) => row.serverId == moment.id);
          final cached = _CachedMoment.fromMoment(moment, localId: localId);
          if (existing >= 0) {
            next[existing] = cached;
          } else {
            next.add(cached);
          }
          next = _trimCache(next).toList(growable: false);
          _cachedAt = DateTime.now().toUtc();
          try {
            await _writeSnapshot(next, _queue);
          } on Exception {
            // 发布已经成功；缓存失败不把成功回执改成失败。
          }
          _moments = List.unmodifiable(next);
        }
        return moment;
      } on HostRequestException catch (error) {
        if (!_isTransient(error.failure.code)) rethrow;
        // 瞬态失败落到本机队列，联网后自动重放（同一 clientMomentId）。
      }
    }
    return _enqueuePublish(
      localId: localId,
      text: text,
      visibility: visibility,
      topics: cleanTopics,
    );
  }

  Future<Moment> _enqueuePublish({
    required String localId,
    required String text,
    required MomentVisibility visibility,
    required List<String> topics,
  }) async {
    _requireQueueWritable();
    final now = DateTime.now().toUtc();
    final row = _CachedMoment(
      localId: localId,
      serverId: null,
      authorId: _ownerId,
      authorName: _ownerDisplayName,
      visibility: visibility,
      text: text,
      topics: topics,
      seq: 0,
      createdAt: now,
      pending: true,
      failed: false,
    );
    final op = _PendingOp(
      clientId: localId,
      op: _PendingOp.publish,
      targetId: null,
      payload: <String, Object?>{
        'text': text,
        'visibility': visibility.wire,
        'topics': topics,
      },
      queuedAt: now,
      attempts: 0,
      failed: false,
    );
    final nextMoments = _trimCache(<_CachedMoment>[..._moments, row])
        .toList(growable: false);
    final nextQueue = <_PendingOp>[..._queue, op];
    // 队列落盘成功后才更新内存；失败则抛出，页面诚实显示未发布。
    await _writeSnapshot(nextMoments, nextQueue);
    _moments = List.unmodifiable(nextMoments);
    _queue = List.unmodifiable(nextQueue);
    return row.toMoment(localSeq: _localSeqBase());
  }

  Future<void> _delete(String momentId) async {
    if (!_offlineIdPattern.hasMatch(momentId)) {
      throw const FormatException('动态标识非法');
    }
    await _ensureLoaded();
    final rowIndex = _moments.indexWhere(
      (row) => row.localId == momentId || row.serverId == momentId,
    );
    final row = rowIndex >= 0 ? _moments[rowIndex] : null;
    if (row != null && row.pending) {
      // 未发出的本地发布：直接删缓存行 + 队列里同 clientId 的 publish。
      _requireQueueWritable();
      final nextMoments = [
        for (final item in _moments)
          if (!identical(item, row)) item,
      ];
      final nextQueue = [
        for (final op in _queue)
          if (!(op.op == _PendingOp.publish && op.clientId == row.localId)) op,
      ];
      await _writeSnapshot(nextMoments, nextQueue);
      _moments = List.unmodifiable(nextMoments);
      _queue = List.unmodifiable(nextQueue);
      return;
    }
    final serverId = row?.serverId ?? momentId;
    final api = _currentApi();
    if (api != null) {
      try {
        await api.delete(serverId);
      } on HostRequestException catch (error) {
        if (error.failure.code == FailureCode.notFound) {
          // 已不存在 = 目标已达成。
        } else if (_isTransient(error.failure.code)) {
          await _queueDelete(row, serverId);
          return;
        } else {
          rethrow;
        }
      }
      final nextMoments = [
        for (final item in _moments)
          if (!identical(item, row)) item,
      ];
      final nextQueue = _withoutDelete(serverId);
      await _writeSnapshot(nextMoments, nextQueue);
      _moments = List.unmodifiable(nextMoments);
      _queue = List.unmodifiable(nextQueue);
      return;
    }
    if (row == null) {
      // 离线且本机没有这条动态的缓存：无法安全排队目标 id，诚实失败。
      throw _offlineUnavailable;
    }
    await _queueDelete(row, serverId);
  }

  Future<void> _queueDelete(_CachedMoment? row, String serverId) async {
    _requireQueueWritable();
    final nextMoments = [
      for (final item in _moments)
        if (!identical(item, row)) item,
    ];
    final queue = _withoutDelete(serverId);
    if (queue.length >= offlineMomentsMaxPending) {
      throw const FormatException('待同步操作过多，请联网同步后再试');
    }
    final op = _PendingOp(
      clientId: _newLocalId(),
      op: _PendingOp.delete,
      targetId: serverId,
      payload: const <String, Object?>{},
      queuedAt: DateTime.now().toUtc(),
      attempts: 0,
      failed: false,
    );
    final nextQueue = <_PendingOp>[...queue, op];
    await _writeSnapshot(nextMoments, nextQueue);
    _moments = List.unmodifiable(nextMoments);
    _queue = List.unmodifiable(nextQueue);
  }

  List<_PendingOp> _withoutDelete(String serverId) => [
    for (final op in _queue)
      if (!(op.op == _PendingOp.delete && op.targetId == serverId)) op,
  ];

  Future<void> _flush() async {
    await _ensureLoaded();
    if (_queueCorrupt) {
      throw const FormatException('离线朋友圈待同步队列损坏，已停止同步以免覆盖');
    }
    final api = _currentApi();
    if (api == null || _queue.isEmpty) return;
    final queue = <_PendingOp>[..._queue];
    final moments = <_CachedMoment>[..._moments];
    var changed = false;
    var index = 0;
    Object? failure;
    StackTrace? failureTrace;
    try {
      while (index < queue.length) {
        final op = queue[index];
        try {
          if (op.op == _PendingOp.publish) {
            final payload = op.payload;
            final text = payload['text'];
            final visibilityRaw = payload['visibility'];
            final topicsRaw = payload['topics'];
            final visibility = visibilityRaw is String
                ? MomentVisibility.tryParse(visibilityRaw)
                : null;
            if (text is! String ||
                text.trim().isEmpty ||
                text.length > Moment.maxTextLength ||
                visibility == null ||
                topicsRaw is! List) {
              throw const FormatException('离线朋友圈待同步正文损坏');
            }
            final topics = <String>[];
            for (final topic in topicsRaw) {
              if (topic is! String) {
                throw const FormatException('离线朋友圈待同步话题损坏');
              }
              topics.add(topic);
            }
            final moment = await api.create(
              text: text,
              visibility: visibility,
              topics: topics,
              clientMomentId: op.clientId,
            );
            final receipt = moment.authorId == _ownerId
                ? _CachedMoment.fromMoment(moment, localId: op.clientId)
                : null;
            final at = moments.indexWhere(
              (row) => row.localId == op.clientId && row.pending,
            );
            if (receipt != null && at >= 0) moments[at] = receipt;
            queue.removeAt(index);
            _cachedAt = DateTime.now().toUtc();
            changed = true;
            continue;
          }
          // delete：404 视为目标已达成（已不存在 = 无需再删）。
          await api.delete(op.targetId!);
          queue.removeAt(index);
          changed = true;
        } on HostRequestException catch (error) {
          if (op.op == _PendingOp.delete &&
              error.failure.code == FailureCode.notFound) {
            // 删除时 404 = 目标已不存在，视为同步成功。
            queue.removeAt(index);
            changed = true;
            continue;
          }
          if (_isTransient(error.failure.code)) {
            // 瞬态：停止本次重放，保留队列等下次联网，不把在线状态打回离线。
            queue[index] = queue[index].copyWith(
              attempts: queue[index].attempts + 1,
            );
            changed = true;
            break;
          }
          // 永久失败：标记该行同步失败并继续处理后面的条目（不静默丢弃）。
          final failed = queue[index].copyWith(
            attempts: queue[index].attempts + 1,
            failed: true,
          );
          queue[index] = failed;
          if (failed.op == _PendingOp.publish) {
            final at = moments.indexWhere(
              (row) => row.localId == failed.clientId && row.pending,
            );
            if (at >= 0) moments[at] = moments[at].copyWith(failed: true);
          }
          changed = true;
          index++;
        }
      }
    } on FormatException catch (error, stackTrace) {
      // 本地/远端响应无法解析：保留队列，交给 runtime 记录日志。
      failure = error;
      failureTrace = stackTrace;
    }
    if (changed) {
      await _writeSnapshot(moments, queue);
      _moments = List.unmodifiable(moments);
      _queue = List.unmodifiable(queue);
    }
    if (failure != null) {
      Error.throwWithStackTrace(failure, failureTrace!);
    }
  }

  void _requireQueueWritable() {
    if (_queueCorrupt) {
      throw const FormatException('离线朋友圈待同步队列损坏，已停止写入以免覆盖');
    }
    if (_queue.length >= offlineMomentsMaxPending) {
      throw const FormatException('待同步动态过多，请联网同步后再试');
    }
  }

  Future<void> _writeSnapshot(
    List<_CachedMoment> moments,
    List<_PendingOp> queue,
  ) async {
    final value = <String, Object?>{
      'version': offlineMomentsVersion,
      'at': DateTime.now().toUtc().toIso8601String(),
      'cachedAt': _cachedAt?.toUtc().toIso8601String(),
      'moments': [for (final row in moments) row.toJson()],
      // 坏队列 fail-closed：原样保留原始字段，绝不覆盖成空队列。
      'queue': _queueCorrupt
          ? _rawQueue
          : [for (final op in queue) op.toJson()],
    };
    await writeClientSection(_storage, offlineMomentsSection, value);
  }

  List<_CachedMoment> _trimCache(List<_CachedMoment> rows) {
    final synced = [
      for (final row in rows)
        if (!row.pending) row,
    ]..sort((a, b) => a.seq.compareTo(b.seq));
    final overflow = synced.length - offlineMomentsMaxCached;
    if (overflow <= 0) return List.unmodifiable(rows);
    final dropped = <String>{
      for (var i = 0; i < overflow; i++) synced[i].localId,
    };
    return List.unmodifiable([
      for (final row in rows)
        if (!dropped.contains(row.localId)) row,
    ]);
  }

  int _localSeqBase() {
    var maxSeq = 0;
    for (final row in _moments) {
      if (!row.pending && row.seq > maxSeq) maxSeq = row.seq;
    }
    return maxSeq + 1;
  }

  String _newLocalId() {
    while (true) {
      final micros = DateTime.now().microsecondsSinceEpoch;
      final candidate = 'm$micros-${_localCounter++}';
      final used =
          _moments.any((row) => row.localId == candidate) ||
          _queue.any((op) => op.clientId == candidate);
      if (!used && _offlineIdPattern.hasMatch(candidate)) return candidate;
    }
  }

  static List<String> _normalizeTopics(List<String> raw) {
    final topics = <String>[];
    final seen = <String>{};
    for (final value in raw) {
      final topic = value.trim();
      if (topic.isEmpty || topic.length > Moment.maxTopicLength) {
        throw const FormatException('话题最多 5 个，每个 1–30 字');
      }
      if (!seen.add(topic)) throw const FormatException('话题不能重复');
      topics.add(topic);
    }
    if (topics.length > Moment.maxTopics) {
      throw const FormatException('话题最多 5 个，每个 1–30 字');
    }
    return List<String>.unmodifiable(topics);
  }
}

/// 解析 JSON 对象；非对象返回 null（坏缓存行按单行丢弃）。
Map<String, Object?>? _asObject(Object? raw) {
  if (raw is! Map) return null;
  return raw.cast<String, Object?>();
}

DateTime? _parseUtc(Object? raw) {
  if (raw is! String) return null;
  return DateTime.tryParse(raw)?.toUtc();
}

List<String>? _parseTopics(Object? raw) {
  if (raw is! List || raw.length > Moment.maxTopics) return null;
  final topics = <String>[];
  final seen = <String>{};
  for (final item in raw) {
    if (item is! String) return null;
    final topic = item.trim();
    if (topic.isEmpty || topic.length > Moment.maxTopicLength) return null;
    if (!seen.add(topic)) return null;
    topics.add(topic);
  }
  return List<String>.unmodifiable(topics);
}

/// 一条本机缓存动态（只允许本人作者，解码时过滤）。
class _CachedMoment {
  const _CachedMoment({
    required this.localId,
    required this.serverId,
    required this.authorId,
    required this.authorName,
    required this.visibility,
    required this.text,
    required this.topics,
    required this.seq,
    required this.createdAt,
    required this.pending,
    required this.failed,
  });

  final String localId;
  final String? serverId;
  final String authorId;
  final String authorName;
  final MomentVisibility visibility;
  final String text;
  final List<String> topics;
  final int seq;
  final DateTime createdAt;
  final bool pending;
  final bool failed;

  factory _CachedMoment.fromMoment(Moment moment, {required String localId}) =>
      _CachedMoment(
        localId: localId,
        serverId: moment.id,
        authorId: moment.authorId,
        authorName: moment.authorName,
        visibility: moment.visibility,
        text: moment.text,
        topics: moment.topics,
        seq: moment.seq,
        createdAt: moment.createdAt,
        pending: false,
        failed: false,
      );

  static _CachedMoment? fromJson(Object? raw, {required String ownerId}) {
    final map = _asObject(raw);
    if (map == null) return null;
    final localId = map['localId'];
    final serverId = map['serverId'];
    final authorId = map['authorId'];
    final authorName = map['authorName'];
    final visibilityRaw = map['visibility'];
    final visibility = visibilityRaw is String
        ? MomentVisibility.tryParse(visibilityRaw)
        : null;
    final text = map['text'];
    final topics = _parseTopics(map['topics']);
    final seq = map['seq'];
    final createdAt = _parseUtc(map['createdAt']);
    final pending = map['pending'];
    final failed = map['failed'];
    if (localId is! String || !_offlineIdPattern.hasMatch(localId)) return null;
    if (serverId != null &&
        (serverId is! String || !_offlineIdPattern.hasMatch(serverId))) {
      return null;
    }
    if (authorId is! String || authorId != ownerId) return null;
    if (authorName is! String ||
        authorName.trim().isEmpty ||
        authorName.length > 100) {
      return null;
    }
    if (visibility == null ||
        text is! String ||
        text.trim().isEmpty ||
        text.length > Moment.maxTextLength ||
        topics == null ||
        seq is! int ||
        seq < 0 ||
        createdAt == null ||
        pending is! bool ||
        (pending && serverId != null) ||
        (!pending && serverId == null) ||
        (failed != null && failed is! bool)) {
      return null;
    }
    return _CachedMoment(
      localId: localId,
      serverId: serverId as String?,
      authorId: authorId,
      authorName: authorName,
      visibility: visibility,
      text: text,
      topics: topics,
      seq: seq,
      createdAt: createdAt,
      pending: pending,
      failed: failed == true,
    );
  }

  _CachedMoment copyWith({bool? failed}) => _CachedMoment(
    localId: localId,
    serverId: serverId,
    authorId: authorId,
    authorName: authorName,
    visibility: visibility,
    text: text,
    topics: topics,
    seq: seq,
    createdAt: createdAt,
    pending: pending,
    failed: failed ?? this.failed,
  );

  Moment toMoment({required int localSeq}) => Moment(
    id: pending ? localId : serverId!,
    authorId: authorId,
    authorName: authorName.isEmpty ? authorId : authorName,
    visibility: visibility,
    text: text,
    topics: topics,
    seq: pending ? localSeq : seq,
    createdAt: createdAt,
    likeCount: 0,
    commentCount: 0,
    likedByMe: false,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'localId': localId,
    'serverId': serverId,
    'authorId': authorId,
    'authorName': authorName,
    'visibility': visibility.wire,
    'text': text,
    'topics': topics,
    'seq': seq,
    'createdAt': createdAt.toUtc().toIso8601String(),
    'pending': pending,
    'failed': failed,
  };
}

/// 一条待同步操作（publish/delete）。
class _PendingOp {
  const _PendingOp({
    required this.clientId,
    required this.op,
    required this.targetId,
    required this.payload,
    required this.queuedAt,
    required this.attempts,
    required this.failed,
  });

  static const String publish = 'publish';
  static const String delete = 'delete';

  final String clientId;
  final String op;
  final String? targetId;
  final Map<String, Object?> payload;
  final DateTime queuedAt;
  final int attempts;
  final bool failed;

  _PendingOp copyWith({int? attempts, bool? failed}) => _PendingOp(
    clientId: clientId,
    op: op,
    targetId: targetId,
    payload: payload,
    queuedAt: queuedAt,
    attempts: attempts ?? this.attempts,
    failed: failed ?? this.failed,
  );

  static _PendingOp? fromJson(Object? raw) {
    final map = _asObject(raw);
    if (map == null) return null;
    final clientId = map['clientId'];
    final op = map['op'];
    final targetId = map['targetId'];
    final payload = _asObject(map['payload']);
    final queuedAt = _parseUtc(map['queuedAt']);
    final attempts = map['attempts'];
    final failed = map['failed'];
    if (clientId is! String || !_offlineIdPattern.hasMatch(clientId)) {
      return null;
    }
    if (op is! String || (op != publish && op != delete)) return null;
    if (targetId != null &&
        (targetId is! String || !_offlineIdPattern.hasMatch(targetId))) {
      return null;
    }
    if (op == delete && targetId == null) return null;
    if (payload == null || queuedAt == null) return null;
    if (attempts is! int || attempts < 0) return null;
    if (failed != null && failed is! bool) return null;
    if (op == publish) {
      final text = payload['text'];
      final visibilityRaw = payload['visibility'];
      final visibility = visibilityRaw is String
          ? MomentVisibility.tryParse(visibilityRaw)
          : null;
      final topics = _parseTopics(payload['topics']);
      if (text is! String ||
          text.trim().isEmpty ||
          text.length > Moment.maxTextLength ||
          visibility == null ||
          topics == null) {
        return null;
      }
    }
    return _PendingOp(
      clientId: clientId,
      op: op,
      targetId: targetId as String?,
      payload: Map<String, Object?>.unmodifiable(payload),
      queuedAt: queuedAt,
      attempts: attempts,
      failed: failed == true,
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'clientId': clientId,
    'op': op,
    'targetId': targetId,
    'payload': payload,
    'queuedAt': queuedAt.toUtc().toIso8601String(),
    'attempts': attempts,
    if (failed) 'failed': true,
  };
}
