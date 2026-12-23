/// R3/A3 引用缩略图预算缓存。
///
/// 预算与 GPT大人对齐口径一致：480 逻辑像素目标、最多 10 项、16 MiB 解码缓存、
/// 解码并发 2、输入字节上限 8 MiB（超限诚实拒绝）与解码总像素上限。
/// 缓存键为 `accountId|refId|revision|sizeBucket`，LRU 淘汰；账号切换、锁定、
/// 登出时调用方必须 [clear]（或 [switchAccount]）。取字节与解码由外部注入，
/// 单元测试不依赖真实图片编解码器。
library;

import 'dart:async';
import 'dart:collection';

import 'package:flutter/foundation.dart';

import 'content_ref_view.dart';

/// 读取一张已授权图片的编码字节；生产实现见 `content_ref_media.dart`。
typedef ContentRefThumbnailFetcher =
    Future<Uint8List> Function(ContentRefView ref);

/// 解码结果（只报告尺寸；像素字节由真实 codec 在渲染层持有）。
final class ContentRefThumbnailDimensions {
  const ContentRefThumbnailDimensions({
    required this.width,
    required this.height,
  });

  final int width;
  final int height;

  int get pixels => width * height;
}

/// 将编码字节解码/缩到目标尺寸档，返回解码后的真实尺寸。
typedef ContentRefThumbnailDecoder =
    Future<ContentRefThumbnailDimensions> Function(Uint8List input);

/// 缩略图加载失败类别（界面据此给出诚实文案与重试入口）。
enum ContentRefThumbnailFailure {
  none,
  oversizedInput,
  oversizedImage,
  invalid,
  denied,
  offline,
  unavailable,
  unsupported,
}

/// 取字节阶段的已知失败；未被包装的异常按 [ContentRefThumbnailFailure.unavailable] 处理。
final class ContentRefThumbnailFetchException implements Exception {
  const ContentRefThumbnailFetchException(this.failure, this.message);

  final ContentRefThumbnailFailure failure;
  final String message;

  @override
  String toString() => 'ContentRefThumbnailFetchException(${failure.name})';
}

enum ContentRefThumbnailPhase { idle, loading, ready, failed }

/// 一条缩略图的不可变状态。
final class ContentRefThumbnailEntry {
  const ContentRefThumbnailEntry._({
    required this.phase,
    this.bytes,
    this.width,
    this.height,
    this.failure = ContentRefThumbnailFailure.none,
    this.message = '',
  });

  static const ContentRefThumbnailEntry idle = ContentRefThumbnailEntry._(
    phase: ContentRefThumbnailPhase.idle,
  );
  static const ContentRefThumbnailEntry loadingEntry =
      ContentRefThumbnailEntry._(phase: ContentRefThumbnailPhase.loading);

  final ContentRefThumbnailPhase phase;

  /// 编码字节（解码缓存只保存解码尺寸；渲染层用 codec 按目标尺寸解码）。
  final Uint8List? bytes;
  final int? width;
  final int? height;
  final ContentRefThumbnailFailure failure;
  final String message;

  int get pixels => (width ?? 0) * (height ?? 0);

  /// 解码后按 RGBA8888 估算的占用字节。
  int get decodedBytes => pixels * 4;

  bool get isReady => phase == ContentRefThumbnailPhase.ready && bytes != null;
  bool get isLoading => phase == ContentRefThumbnailPhase.loading;
  bool get isFailed => phase == ContentRefThumbnailPhase.failed;
}

/// 有界 LRU 缩略图缓存与加载器。
class ContentRefThumbnailCache extends ChangeNotifier {
  ContentRefThumbnailCache({
    required this.accountId,
    required this.fetch,
    required this.decode,
    this.onEvicted,
  });

  /// 目标逻辑像素（最长边）。真实解码使用同一档位缩放到此盒内。
  static const int targetLogicalPx = 480;

  /// 同一账号最多保留的条目数。
  static const int maxEntries = 10;

  /// 解码后缓存字节上限（16 MiB）。
  static const int maxDecodedBytes = 16 * 1024 * 1024;

  /// 保留的编码字节上限（防止 10 × 8 MiB 输入撑爆内存）。
  static const int maxRetainedEncodedBytes = 16 * 1024 * 1024;

  /// 解码总像素上限（16 MiB / 4 字节每像素）。
  static const int maxDecodedPixels = maxDecodedBytes ~/ 4;

  /// 单张输入编码字节上限；超过即诚实拒绝，不尝试解码。
  static const int maxInputBytes = 8 * 1024 * 1024;

  /// 解码并发上限。
  static const int maxDecodeConcurrency = 2;

  /// 单张解码像素上限：480 盒内 4:1 长图（1920×480）仍可接受。
  static const int maxItemPixels = targetLogicalPx * targetLogicalPx * 4;

  static const String sizeBucket = '$targetLogicalPx';

  final ContentRefThumbnailFetcher fetch;
  final ContentRefThumbnailDecoder decode;

  /// 条目被淘汰/清空/替换时回调（渲染层可据此驱逐 Flutter 图片缓存）。
  final void Function(ContentRefThumbnailEntry entry)? onEvicted;

  String accountId;
  final LinkedHashMap<String, ContentRefThumbnailEntry> _entries =
      LinkedHashMap<String, ContentRefThumbnailEntry>();
  final Map<String, Object> _runTokens = <String, Object>{};
  final Map<String, Future<ContentRefThumbnailEntry>> _inFlight =
      <String, Future<ContentRefThumbnailEntry>>{};
  final Queue<Completer<void>> _waiters = Queue<Completer<void>>();
  int _active = 0;
  int _generation = 0;
  int _totalDecodedBytes = 0;
  int _totalEncodedBytes = 0;
  bool _disposed = false;

  int get length => _entries.length;
  int get totalDecodedBytes => _totalDecodedBytes;
  int get totalEncodedBytes => _totalEncodedBytes;

  /// 当前缓存键：`accountId|refId|revision|sizeBucket`。
  String keyFor(ContentRefView ref) =>
      '$accountId|${ref.refId}|${ref.revision}|$sizeBucket';

  /// 当前状态；不触发读取也不改变 LRU 顺序。
  ContentRefThumbnailEntry entryFor(ContentRefView ref) =>
      _entries[keyFor(ref)] ?? ContentRefThumbnailEntry.idle;

  /// 读取或复用一张缩略图。已就绪直接返回（刷新 LRU），失败保持失败直到
  /// [retry]；同一键的并发调用共享同一趟取字节+解码。并发上限 2。
  Future<ContentRefThumbnailEntry> load(ContentRefView ref) {
    if (_disposed) return Future.value(ContentRefThumbnailEntry.idle);
    final key = keyFor(ref);
    final existing = _entries[key];
    if (existing != null) {
      if (existing.phase == ContentRefThumbnailPhase.ready ||
          existing.phase == ContentRefThumbnailPhase.failed) {
        _touch(key);
        return Future.value(existing);
      }
      final pending = _inFlight[key];
      if (pending != null) return pending;
    }
    final token = Object();
    _runTokens[key] = token;
    _put(key, ContentRefThumbnailEntry.loadingEntry);
    _notify();
    final generation = _generation;
    final future = _run(ref, key, token, generation);
    _inFlight[key] = future;
    future.whenComplete(() {
      if (identical(_inFlight[key], future)) _inFlight.remove(key);
    }).ignore();
    return future;
  }

  /// 显式重试：丢弃失败条目后重新读取。
  Future<ContentRefThumbnailEntry> retry(ContentRefView ref) {
    if (_disposed) return Future.value(ContentRefThumbnailEntry.idle);
    final key = keyFor(ref);
    if (_entries[key]?.phase == ContentRefThumbnailPhase.failed ||
        _entries[key] == null) {
      _evict(key);
    }
    return load(ref);
  }

  /// 无效化某个引用的全部版本（撤销、版本变化或重新读取后调用）。
  void evictRef(String refId) {
    final victims = _entries.keys
        .where((key) => key.split('|').length == 4 && key.split('|')[1] == refId)
        .toList();
    if (victims.isEmpty) return;
    for (final key in victims) {
      _evict(key);
    }
    _notify();
  }

  /// 单个键失效（例如往返失败或主动清理）。
  void evictKey(String key) {
    if (!_entries.containsKey(key)) return;
    _evict(key);
    _notify();
  }

  /// 切换账号：只要账号变化就丢弃全部缓存（编码字节与解码预算）。
  void switchAccount(String accountId) {
    if (accountId == this.accountId) return;
    this.accountId = accountId;
    clear();
  }

  /// 锁定、登出或会话终止：丢弃全部缓存。保留当前账号绑定，供解锁后重建。
  void clear() {
    if (_entries.isEmpty) return;
    _generation++;
    final old = _entries.values.toList();
    _entries.clear();
    _runTokens.clear();
    _inFlight.clear();
    _totalDecodedBytes = 0;
    _totalEncodedBytes = 0;
    for (final entry in old) {
      if (entry.isReady) onEvicted?.call(entry);
    }
    _notify();
  }

  Future<ContentRefThumbnailEntry> _run(
    ContentRefView ref,
    String key,
    Object token,
    int generation,
  ) async {
    ContentRefThumbnailEntry outcome;
    await _acquire();
    try {
      if (_disposed ||
          generation != _generation ||
          !identical(_runTokens[key], token)) {
        return _entries[key] ?? ContentRefThumbnailEntry.idle;
      }
      Uint8List bytes;
      try {
        bytes = await fetch(ref);
      } on ContentRefThumbnailFetchException catch (error) {
        return _finishFailed(
          key,
          token,
          generation,
          error.failure,
          error.message,
        );
      } catch (_) {
        return _finishFailed(
          key,
          token,
          generation,
          ContentRefThumbnailFailure.unavailable,
          '图片暂不可用',
        );
      }
      if (!_stillCurrent(key, token, generation)) {
        return _entries[key] ?? ContentRefThumbnailEntry.idle;
      }
      if (bytes.isEmpty) {
        return _finishFailed(
          key,
          token,
          generation,
          ContentRefThumbnailFailure.invalid,
          '图片无法显示',
        );
      }
      if (bytes.length > maxInputBytes) {
        return _finishFailed(
          key,
          token,
          generation,
          ContentRefThumbnailFailure.oversizedInput,
          '图片超过 8 MiB，不生成缩略图',
        );
      }
      ContentRefThumbnailDimensions dimensions;
      try {
        dimensions = await decode(bytes);
      } catch (_) {
        return _finishFailed(
          key,
          token,
          generation,
          ContentRefThumbnailFailure.invalid,
          '图片无法解码，可能已损坏',
        );
      }
      if (!_stillCurrent(key, token, generation)) {
        return _entries[key] ?? ContentRefThumbnailEntry.idle;
      }
      if (dimensions.width < 1 ||
          dimensions.height < 1 ||
          dimensions.pixels > maxItemPixels ||
          dimensions.pixels > maxDecodedPixels) {
        return _finishFailed(
          key,
          token,
          generation,
          ContentRefThumbnailFailure.oversizedImage,
          '图片解码像素超过缩略图预算',
        );
      }
      outcome = ContentRefThumbnailEntry._(
        phase: ContentRefThumbnailPhase.ready,
        bytes: bytes,
        width: dimensions.width,
        height: dimensions.height,
      );
      _put(key, outcome);
      _trim();
      _notify();
      return outcome;
    } finally {
      _release();
    }
  }

  ContentRefThumbnailEntry _finishFailed(
    String key,
    Object token,
    int generation,
    ContentRefThumbnailFailure failure,
    String message,
  ) {
    if (_disposed ||
        generation != _generation ||
        !identical(_runTokens[key], token) ||
        _entries[key]?.phase != ContentRefThumbnailPhase.loading) {
      return _entries[key] ?? ContentRefThumbnailEntry.idle;
    }
    final failed = ContentRefThumbnailEntry._(
      phase: ContentRefThumbnailPhase.failed,
      failure: failure,
      message: message,
    );
    _put(key, failed);
    _notify();
    return failed;
  }

  bool _stillCurrent(String key, Object token, int generation) =>
      !_disposed &&
      generation == _generation &&
      identical(_runTokens[key], token);

  Future<void> _acquire() async {
    if (_active < maxDecodeConcurrency) {
      _active++;
      return;
    }
    final waiter = Completer<void>();
    _waiters.add(waiter);
    await waiter.future;
  }

  void _release() {
    if (_waiters.isNotEmpty) {
      _waiters.removeFirst().complete();
    } else if (_active > 0) {
      _active--;
    }
  }

  void _put(String key, ContentRefThumbnailEntry entry) {
    final old = _entries.remove(key);
    if (old != null) _unaccount(old);
    _entries[key] = entry;
    _account(entry);
  }

  void _touch(String key) {
    final entry = _entries.remove(key);
    if (entry == null) return;
    _entries[key] = entry;
  }

  void _evict(String key) {
    final old = _entries.remove(key);
    _runTokens.remove(key);
    _inFlight.remove(key);
    if (old == null) return;
    _unaccount(old);
    if (old.isReady) onEvicted?.call(old);
  }

  void _account(ContentRefThumbnailEntry entry) {
    if (!entry.isReady) return;
    _totalDecodedBytes += entry.decodedBytes;
    _totalEncodedBytes += entry.bytes!.length;
  }

  void _unaccount(ContentRefThumbnailEntry entry) {
    if (!entry.isReady) return;
    _totalDecodedBytes -= entry.decodedBytes;
    _totalEncodedBytes -= entry.bytes!.length;
  }

  /// LRU 淘汰：优先最久未用的已结束条目；仅当没有已结束条目时才丢弃在途项
  /// （其迟到结果因运行令牌失效而被忽略）。
  void _trim() {
    while (_entries.length > maxEntries ||
        _totalDecodedBytes > maxDecodedBytes ||
        _totalEncodedBytes > maxRetainedEncodedBytes) {
      String? victim;
      for (final key in _entries.keys) {
        if (_entries[key]?.phase != ContentRefThumbnailPhase.loading) {
          victim = key;
          break;
        }
      }
      victim ??= _entries.isEmpty ? null : _entries.keys.first;
      if (victim == null) return;
      _evict(victim);
    }
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _generation++;
    _entries.clear();
    _runTokens.clear();
    _inFlight.clear();
    _totalDecodedBytes = 0;
    _totalEncodedBytes = 0;
    super.dispose();
  }
}
