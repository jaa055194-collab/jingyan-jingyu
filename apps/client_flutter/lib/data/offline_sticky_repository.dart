/// CR-12 Android 便利贴的账号分区离线仓储。
///
/// 只缓存当前账号与自己 AI 的 canonical 私聊便利贴；快照写入既有的
/// `ClientPersistence` 分区（Android 上由 Keystore vault 加密）。目标板上限
/// 100、待同步 clear 队列上限 20。损坏快照/队列 fail-closed，绝不被当作
/// “空目标板”覆盖。离线清空只写持久队列并显示「清空待同步」，不会把缓存行
/// 伪装成宿主已 cleared；联网后按 expectedBoardRevision + clientOperationId
/// 幂等重放。批准/拒绝、修改到期、升级不在本仓储处理。
library;

import 'dart:async';
import 'dart:io';

import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:jingyu_core/jingyu_core.dart';

import '../net/host_connection.dart';
import '../net/sticky_api.dart';

/// 目标板的一次读取结果。
final class StickyBoard {
  const StickyBoard({
    required this.items,
    required this.boardRevision,
    required this.offline,
    required this.pendingClear,
    required this.pendingClearCount,
    this.cachedAt,
    this.cached = false,
    this.conflict = false,
    this.syncNotice,
  });

  final List<StickyNote> items;
  final int boardRevision;
  final bool offline;
  final bool cached;
  final bool pendingClear;
  final int pendingClearCount;
  final DateTime? cachedAt;
  final bool conflict;
  final String? syncNotice;
}

/// 账号+AI 分区的加密离线目标板。
final class OfflineStickyRepository {
  OfflineStickyRepository({
    required ClientPersistence storage,
    required String accountId,
    required String aiAccountId,
    StickyGateway Function()? api,
    required bool Function() isOnline,
    bool Function()? isAllowed,
    String Function()? newOperationId,
  }) : _storage = storage, // ignore: prefer_initializing_formals
       _accountId = accountId, // ignore: prefer_initializing_formals
       _aiAccountId = aiAccountId, // ignore: prefer_initializing_formals
       _api = api, // ignore: prefer_initializing_formals
       _isOnline = isOnline, // ignore: prefer_initializing_formals
       _isAllowed = isAllowed ?? _always,
       _newOperationId = newOperationId; // ignore: prefer_initializing_formals

  static const int version = 1;
  static const int maxBoardItems = 100;
  static const int maxClearQueue = 20;
  static const int maxNoticeLength = 200;

  static final RegExp _operationPattern = RegExp(r'^[A-Za-z0-9_-]{1,64}$');

  final ClientPersistence _storage;
  final String _accountId;
  final String _aiAccountId;
  final StickyGateway Function()? _api;
  final bool Function() _isOnline;
  final bool Function() _isAllowed;
  final String Function()? _newOperationId;
  final SerialOperations _operations = SerialOperations();

  _StickyCache? _cache;
  DateTime? _cachedAt;
  bool _offline = false;
  int _pendingClearCount = 0;
  bool _conflict = false;
  bool _lastPermanentFailure = false;
  String? _syncNotice;
  StickyClearResult? _lastClear;
  int _operationSequence = 0;

  static bool _always() => true;

  /// Stable persistence section: account and AI are both part of the key, so
  /// switching either can never read the previous partition.
  static String sectionFor(String accountId, String aiAccountId) {
    final accountPattern = RegExp(r'^[A-Za-z0-9_-]{1,64}$');
    if (!accountPattern.hasMatch(accountId) ||
        !accountPattern.hasMatch(aiAccountId)) {
      throw const FormatException('便利贴缓存分区无效');
    }
    return 'sticky.board.v1.$accountId.$aiAccountId';
  }

  String get _section => sectionFor(_accountId, _aiAccountId);

  bool get offline => _offline;
  DateTime? get cachedAt => _cachedAt;
  int get pendingClearCount => _pendingClearCount;
  bool get conflict => _conflict;
  bool get lastPermanentFailure => _lastPermanentFailure;
  String? get syncNotice => _syncNotice;
  StickyClearResult? get lastClear => _lastClear;

  Future<T> _serial<T>(Future<T> Function() operation) =>
      _operations.run(operation);

  /// Reads the host board when this session is online and allowed; otherwise
  /// returns the last successful encrypted cache, honestly marked offline.
  Future<StickyBoard> load() => _serial(_load);

  Future<StickyBoard> _load() async {
    _requireAllowed();
    final cache = await _readCache();
    if (_onlineApi() != null) {
      try {
        final host = await _api!.call().list(
          _aiAccountId,
          limit: maxBoardItems,
        );
        final items = _validHostItems(host);
        final next = cache.copy()
          ..boardRevision = host.boardRevision
          ..items = items;
        next.cachedAt = DateTime.now().toUtc();
        await _writeCache(next);
        _offline = false;
        return _board(next);
      } on HostRequestException catch (error) {
        if (error.failure.code != FailureCode.unavailable || !cache.exists) {
          rethrow;
        }
        return _offlineBoard(cache);
      } on SocketException {
        if (!cache.exists) rethrow;
        return _offlineBoard(cache);
      } on HttpException {
        if (!cache.exists) rethrow;
        return _offlineBoard(cache);
      } on TimeoutException {
        if (!cache.exists) rethrow;
        return _offlineBoard(cache);
      }
    }
    if (!cache.exists) {
      throw const HostRequestException(
        Failure(
          FailureCode.unavailable,
          '本机还没有便利贴缓存',
          details: {'offlineCacheEmpty': true},
        ),
      );
    }
    return _offlineBoard(cache);
  }

  /// Applies one host-confirmed note receipt to the encrypted board cache.
///
/// This is called only after a successful online set-due/ack/upgrade. A cache
/// write failure throws and leaves the previous in-memory cache untouched, so
/// the UI cannot present a stale local board as the confirmed receipt. Upgrade
/// removes the note because `upgraded` is no longer a board row.
Future<void> applyNote(
    StickyNote note, {
    required int boardRevision,
    bool removed = false,
  }) => _serial(
    () => _applyNote(note, boardRevision: boardRevision, removed: removed),
  );

  Future<void> _applyNote(
    StickyNote note, {
    required int boardRevision,
    required bool removed,
  }) async {
    _requireAllowed();
    final cache = await _readCache();
    if (!cache.exists) {
      throw const FormatException('本机便利贴缓存不可用，请联网刷新目标板');
    }
    if (boardRevision < cache.boardRevision ||
        note.boardRevision != boardRevision ||
        note.aiAccountId != _aiAccountId ||
        (removed
            ? note.status != StickyStatus.upgraded
            : note.status != StickyStatus.confirmed)) {
      throw const FormatException('便利贴回执与目标板缓存不一致');
    }
    final index = cache.items.indexWhere((row) => row.id == note.id);
    if (index < 0) {
      throw const FormatException('便利贴回执不在本机目标板缓存中');
    }
    final items = [...cache.items];
    if (removed) {
      items.removeAt(index);
    } else {
      items[index] = note;
    }
    if (items.length > maxBoardItems) {
      throw const FormatException('本机便利贴缓存超出上限');
    }
    final next = cache.copy()
      ..items = List<StickyNote>.unmodifiable(items)
      ..boardRevision = boardRevision
      ..cachedAt = DateTime.now().toUtc();
    await _writeCache(next);
  }

  StickyBoard _offlineBoard(_StickyCache cache) {
    _offline = true;
    return _board(cache);
  }

  StickyBoard _board(_StickyCache cache) {
    _pendingClearCount = cache.queue.length;
    _conflict = cache.conflict;
    _syncNotice = cache.notice;
    _lastPermanentFailure = cache.permanentFailure;
    _cachedAt = cache.cachedAt;
    final pending = cache.queue.isNotEmpty;
    return StickyBoard(
      items: List<StickyNote>.unmodifiable(cache.items),
      boardRevision: cache.boardRevision,
      offline: _offline,
      cached: _offline,
      pendingClear: pending,
      pendingClearCount: cache.queue.length,
      cachedAt: cache.cachedAt,
      conflict: cache.conflict,
      syncNotice: cache.notice,
    );
  }

  /// Queues one offline-safe CAS clear. Repeated taps coalesce to the pending
  /// operation instead of stacking conflicting revisions. When online the same
  /// durable record is immediately replayed, so a crash after the host commit
  /// still retries with the same idempotent client operation id.
  Future<StickyBoard> clearAll() => _serial(_clearAll);

  Future<StickyBoard> _clearAll() async {
    _requireAllowed();
    final cache = await _readCache();
    if (cache.queue.length >= maxClearQueue) {
      throw const FormatException('待同步清空过多，请联网同步后再试');
    }
    if (cache.queue.isNotEmpty) {
      return _board(cache);
    }
    final operation = _PendingClear(
      expectedBoardRevision: cache.boardRevision,
      clientOperationId: _nextOperationId(),
      queuedAt: DateTime.now().toUtc(),
      attempts: 0,
      failed: false,
    );
    final next = cache.copy()
      ..queue = [...cache.queue, operation]
      ..notice = null
      ..permanentFailure = false;
    await _writeCache(next);
    if (_onlineApi() != null) {
      final flushed = await _flushLocked();
      if (flushed != null) return flushed;
    }
    return _board(next);
  }

  /// Replays the durable clear queue once. Returns the current board, or null
  /// when there is nothing to replay / the session is offline. Transient
  /// failures keep the queue; conflicts mark and stop; permanent host refusals
  /// keep a visible failure instead of silently discarding the user's request.
  Future<StickyBoard?> flush() => _serial(_flushLocked);

  Future<StickyBoard?> _flushLocked() async {
    if (!_isAllowed()) return null;
    final api = _onlineApi();
    if (api == null) return null;
    final cache = await _readCache();
    if (cache.queue.isEmpty) {
      return _board(cache);
    }
    var working = cache.copy();
    for (final operation in [...working.queue]) {
      try {
        final result = await api.clear(
          _aiAccountId,
          expectedBoardRevision: operation.expectedBoardRevision,
          clientOperationId: operation.clientOperationId,
        );
        working = working.copy()
          ..queue = [
            for (final row in working.queue)
              if (row.clientOperationId != operation.clientOperationId) row,
          ]
          ..items = const <StickyNote>[]
          ..boardRevision = result.boardRevision
          ..notice = null
          ..conflict = false
          ..permanentFailure = false;
        _lastClear = result;
        await _writeCache(working);
      } on HostRequestException catch (error) {
        if (error.failure.code == FailureCode.conflict) {
          working = working.copy()
            ..queue = const <_PendingClear>[]
            ..conflict = true
            ..notice = '清空同步冲突：宿主已有其他设备的新内容，已拉取最新。';
          try {
            final latest = await api.list(
              _aiAccountId,
              limit: maxBoardItems,
            );
            working = working.copy()
              ..items = _validHostItems(latest)
              ..boardRevision = latest.boardRevision
              ..notice = '清空同步冲突：宿主已有其他设备的新内容，已拉取最新。'
              ..conflict = true;
          } on HostRequestException catch (readError) {
            if (_isTransient(readError)) {
              // Keep the conflict visible and the last cache; no forced retry.
            } else {
              working.notice = '清空同步冲突，且读取宿主最新失败。';
            }
          }
          await _writeCache(working);
          _offline = false;
          return _board(working);
        }
        if (_isTransient(error)) {
          working = _withAttempt(working, operation, failed: false);
          await _writeCache(working);
          break;
        }
        working = _withAttempt(working, operation, failed: true)
          ..notice = '清空同步失败：宿主拒绝；待同步记录保留。'
          ..permanentFailure = true;
        await _writeCache(working);
        break;
      } on FormatException {
        rethrow;
      } catch (_) {
        working = _withAttempt(working, operation, failed: false);
        await _writeCache(working);
        break;
      }
    }
    _offline = false;
    return _board(working);
  }

  _StickyCache _withAttempt(
    _StickyCache working,
    _PendingClear operation, {
    required bool failed,
  }) {
    final queue = [...working.queue];
    final index = queue.indexWhere(
      (row) => row.clientOperationId == operation.clientOperationId,
    );
    if (index >= 0) {
      queue[index] = operation.copyWith(
        attempts: operation.attempts + 1,
        failed: failed,
      );
    }
    return working.copy()..queue = List<_PendingClear>.unmodifiable(queue);
  }

  /// Only the current AI's confirmed rows may enter the encrypted cache. The
/// concrete [StickyApi] validates the same invariants, but the repository does
/// not trust an arbitrary gateway (or a future offline source) with another
/// account's private text.
List<StickyNote> _validHostItems(StickyBoardSnapshot board) {
    if (board.boardRevision < 0 || board.items.length > maxBoardItems) {
      throw const FormatException('宿主便利贴目标板无效');
    }
    final seen = <String>{};
    for (final note in board.items) {
      if (note.aiAccountId != _aiAccountId ||
          note.status != StickyStatus.confirmed ||
          !seen.add(note.id)) {
        throw const FormatException('宿主便利贴目标板归属无效');
      }
    }
    return List<StickyNote>.unmodifiable(board.items);
  }

  StickyGateway? _onlineApi() {
    final read = _api;
    if (read == null || !_isOnline()) return null;
    return read();
  }

  void _requireAllowed() {
    if (!_isAllowed()) {
      throw const FormatException('登录、锁定或账号已变化；便利贴已清除');
    }
  }

  String _nextOperationId() {
    final custom = _newOperationId;
    if (custom != null) {
      final id = custom();
      if (!_operationPattern.hasMatch(id)) {
        throw const FormatException('清空操作标识无效');
      }
      return id;
    }
    while (true) {
      final candidate =
          'sticky-${DateTime.now().microsecondsSinceEpoch}-${_operationSequence++}';
      if (_operationPattern.hasMatch(candidate)) return candidate;
    }
  }

  Future<_StickyCache> _readCache() async {
    final cached = _cache;
    if (cached != null) return cached;
    final parsed = await _parseCache();
    _cache = parsed;
    _cachedAt = parsed.cachedAt;
    _pendingClearCount = parsed.queue.length;
    _conflict = parsed.conflict;
    _syncNotice = parsed.notice;
    _lastPermanentFailure = parsed.permanentFailure;
    return parsed;
  }

  Future<_StickyCache> _parseCache() async {
    final snapshot = await _storage.read();
    final raw = snapshot?[_section];
    if (raw == null) {
      return _StickyCache(_accountId, _aiAccountId);
    }
    if (raw is! Map ||
        raw['version'] != version ||
        raw['accountId'] != _accountId ||
        raw['aiAccountId'] != _aiAccountId) {
      throw const FormatException('本机便利贴缓存无效');
    }
    final cachedAt = _parseUtc(raw['cachedAt']);
    final boardRevision = raw['boardRevision'];
    final rawItems = raw['items'];
    final rawQueue = raw['queue'];
    final notice = raw['notice'];
    final conflict = raw['conflict'];
    final permanent = raw['permanentFailure'];
    if (cachedAt == null ||
        boardRevision is! int ||
        boardRevision < 0 ||
        rawItems is! List ||
        rawItems.length > maxBoardItems ||
        rawQueue is! List ||
        rawQueue.length > maxClearQueue ||
        (notice != null &&
            (notice is! String || notice.length > maxNoticeLength)) ||
        (conflict != null && conflict is! bool) ||
        (permanent != null && permanent is! bool)) {
      throw const FormatException('本机便利贴缓存无效');
    }
    final items = <StickyNote>[];
    final seen = <String>{};
    for (final row in rawItems) {
      final note = StickyNote.fromJson(row);
      if (note.aiAccountId != _aiAccountId ||
          note.status != StickyStatus.confirmed ||
          !seen.add(note.id)) {
        throw const FormatException('本机便利贴缓存无效');
      }
      items.add(note);
    }
    final queue = <_PendingClear>[];
    final operations = <String>{};
    for (final row in rawQueue) {
      final operation = _PendingClear.fromJson(row);
      if (!operations.add(operation.clientOperationId)) {
        throw const FormatException('本机便利贴待同步队列无效');
      }
      queue.add(operation);
    }
    return _StickyCache(
      _accountId,
      _aiAccountId,
      exists: true,
      cachedAt: cachedAt,
      boardRevision: boardRevision,
      items: List<StickyNote>.unmodifiable(items),
      queue: List<_PendingClear>.unmodifiable(queue),
      notice: notice as String?,
      conflict: conflict == true,
      permanentFailure: permanent == true,
    );
  }

  Future<void> _writeCache(_StickyCache cache) async {
    final value = <String, Object?>{
      'version': version,
      'accountId': _accountId,
      'aiAccountId': _aiAccountId,
      'cachedAt': null,
      'boardRevision': cache.boardRevision,
      'items': [for (final note in cache.items) note.toJson()],
      'queue': [for (final operation in cache.queue) operation.toJson()],
      'notice': cache.notice,
      'conflict': cache.conflict,
      'permanentFailure': cache.permanentFailure,
    };
    final writtenAt = cache.cachedAt ?? DateTime.now().toUtc();
    cache.cachedAt = writtenAt;
    value['cachedAt'] = writtenAt.toIso8601String();
    await writeClientSection(_storage, _section, value);
    cache.exists = true;
    _cache = cache;
    _cachedAt = cache.cachedAt;
    _pendingClearCount = cache.queue.length;
    _conflict = cache.conflict;
    _syncNotice = cache.notice;
    _lastPermanentFailure = cache.permanentFailure;
  }

  static DateTime? _parseUtc(Object? raw) {
    if (raw is! String) return null;
    final parsed = DateTime.tryParse(raw);
    if (parsed == null || !parsed.isUtc) return null;
    return parsed;
  }

  static bool _isTransient(HostRequestException error) {
    return switch (error.failure.code) {
      FailureCode.unavailable ||
      FailureCode.rateLimited ||
      FailureCode.internal => true,
      _ => false,
    };
  }
}

final class _StickyCache {
  _StickyCache(
    this.accountId,
    this.aiAccountId, {
    this.exists = false,
    this.cachedAt,
    this.boardRevision = 0,
    this.items = const <StickyNote>[],
    this.queue = const <_PendingClear>[],
    this.notice,
    this.conflict = false,
    this.permanentFailure = false,
  });

  final String accountId;
  final String aiAccountId;
  bool exists;
  DateTime? cachedAt;
  int boardRevision;
  List<StickyNote> items;
  List<_PendingClear> queue;
  String? notice;
  bool conflict;
  bool permanentFailure;

  _StickyCache copy() => _StickyCache(
    accountId,
    aiAccountId,
    exists: exists,
    cachedAt: cachedAt,
    boardRevision: boardRevision,
    items: items,
    queue: queue,
    notice: notice,
    conflict: conflict,
    permanentFailure: permanentFailure,
  );
}

final class _PendingClear {
  const _PendingClear({
    required this.expectedBoardRevision,
    required this.clientOperationId,
    required this.queuedAt,
    required this.attempts,
    required this.failed,
  });

  final int expectedBoardRevision;
  final String clientOperationId;
  final DateTime queuedAt;
  final int attempts;
  final bool failed;

  _PendingClear copyWith({int? attempts, bool? failed}) => _PendingClear(
    expectedBoardRevision: expectedBoardRevision,
    clientOperationId: clientOperationId,
    queuedAt: queuedAt,
    attempts: attempts ?? this.attempts,
    failed: failed ?? this.failed,
  );

  static _PendingClear fromJson(Object? raw) {
    if (raw is! Map) throw const FormatException('本机便利贴待同步队列无效');
    final revision = raw['expectedBoardRevision'];
    final id = raw['clientOperationId'];
    final queuedAt = OfflineStickyRepository._parseUtc(raw['queuedAt']);
    final attempts = raw['attempts'];
    final failed = raw['failed'];
    if (revision is! int ||
        revision < 0 ||
        id is! String ||
        !OfflineStickyRepository._operationPattern.hasMatch(id) ||
        queuedAt == null ||
        attempts is! int ||
        attempts < 0 ||
        (failed != null && failed is! bool)) {
      throw const FormatException('本机便利贴待同步队列无效');
    }
    return _PendingClear(
      expectedBoardRevision: revision,
      clientOperationId: id,
      queuedAt: queuedAt,
      attempts: attempts,
      failed: failed == true,
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'expectedBoardRevision': expectedBoardRevision,
    'clientOperationId': clientOperationId,
    'queuedAt': queuedAt.toUtc().toIso8601String(),
    'attempts': attempts,
    if (failed) 'failed': true,
  };
}