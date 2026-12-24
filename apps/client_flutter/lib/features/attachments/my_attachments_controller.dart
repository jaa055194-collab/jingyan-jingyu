/// R3/A3 「我的附件」列表状态机：分页、筛选、隐藏/撤销（409 刷新）、预览读取。
///
/// 与界面解耦，所有宿主/文件能力由 [MyAttachmentsControllerDeps] 注入，便于
/// 单元与组件测试；生产装配见 `my_attachments_screen.dart`。
library;

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:jingyu_core/jingyu_core.dart';

import '../../attachments/content_downloader.dart';
import '../../attachments/content_ref_media.dart';
import '../../attachments/content_ref_thumbnail_cache.dart';
import '../../attachments/content_ref_view.dart';
import '../../net/host_connection.dart';
import '../../net/my_attachments_api.dart';
import 'content_ref_file_actions.dart';

/// 当前会话是否允许读取「我的附件」。
enum ContentRefAccess { ready, locked, signedOut, offline, unbound }

enum MyAttachmentsFailure { none, offline, denied, invalid, unavailable }

/// 从列表跳转来源消息的结果。
enum ContentRefOpenOutcome {
  /// 已打开来源会话并复用 M4 定位到具体消息。
  located,

  /// 已打开来源会话，但目标消息不在已加载窗口，未定位到具体消息。
  openedOnly,

  /// 当前无法打开（未加入/会话不存在/会话不可用）。
  unavailable,
}

typedef ContentRefPageLoader = Future<MyAttachmentsPage> Function({
  required int limit,
  String? cursor,
  ContentRefSourceKind? sourceKind,
  String? conversationId,
});
typedef ContentRefHideAction = Future<void> Function(
  String refId, {
  required bool hidden,
});
typedef ContentRefRevokeAction = Future<MyAttachmentRevokeResult> Function(
  String refId, {
  required int expectedRevision,
});
typedef ContentRefSourceOpener = Future<ContentRefOpenOutcome> Function(
  ContentRefView view,
);
typedef ContentRefImageReader = Future<Uint8List> Function(ContentRefView view);
typedef ContentRefAudioReader = Future<ContentRefAudioPayload> Function(
  ContentRefView view,
);

/// 控制器依赖。空能力表示对应入口未绑定（诚实显示不可用）。
final class MyAttachmentsControllerDeps {
  const MyAttachmentsControllerDeps({
    required this.readAccess,
    this.loadPage,
    this.hide,
    this.revoke,
    this.openSource,
    this.thumbnails,
    this.downloader,
    this.verify,
    this.save,
    this.share,
    this.readImage,
    this.readAudio,
    this.pageSize = 50,
  });

  final ContentRefAccess Function() readAccess;
  final ContentRefPageLoader? loadPage;
  final ContentRefHideAction? hide;
  final ContentRefRevokeAction? revoke;
  final ContentRefSourceOpener? openSource;
  final ContentRefThumbnailCache? thumbnails;

  /// 惰性读取当前会话下载器（运行时可能在锁定/登出后重建）。
  final ContentDownloader? Function()? downloader;
  final ContentRefFileVerifier? verify;
  final ContentRefFileSaver? save;
  final ContentRefFileSharer? share;
  final ContentRefImageReader? readImage;
  final ContentRefAudioReader? readAudio;
  final int pageSize;
}

/// 最近一次隐藏的撤销信息。
final class MyAttachmentsUndo {
  const MyAttachmentsUndo({required this.view, required this.index});
  final ContentRefView view;
  final int index;
}

class MyAttachmentsController extends ChangeNotifier {
  MyAttachmentsController({required MyAttachmentsControllerDeps deps})
    : _deps = deps,
      _access = deps.readAccess();

  final MyAttachmentsControllerDeps _deps;

  ContentRefAccess _access;
  final List<ContentRefView> _items = <ContentRefView>[];
  ContentRefSourceKind? _sourceKind;
  String? _conversationId;
  String? _conversationError;
  String? _nextCursor;
  bool _loading = false;
  bool _loadingMore = false;
  bool _loadedOnce = false;
  MyAttachmentsFailure _failure = MyAttachmentsFailure.none;
  String? _errorMessage;
  String? _notice;
  bool _noticeIsError = false;
  bool _noticeAtLoadMore = false;
  MyAttachmentsUndo? _undo;
  bool _undoing = false;
  final Set<String> _busy = <String>{};
  int _epoch = 0;
  bool _disposed = false;

  ContentRefAccess get access => _access;
  List<ContentRefView> get items => List<ContentRefView>.unmodifiable(_items);
  ContentRefSourceKind? get sourceKind => _sourceKind;
  String? get conversationId => _conversationId;
  String? get conversationError => _conversationError;
  String? get nextCursor => _nextCursor;
  bool get loading => _loading;
  bool get loadingMore => _loadingMore;
  bool get loadedOnce => _loadedOnce;
  bool get hasMore => _nextCursor != null;
  MyAttachmentsFailure get failure => _failure;
  String? get errorMessage => _errorMessage;
  String? get notice => _notice;
  bool get noticeIsError => _noticeIsError;
  bool get noticeAtLoadMore => _noticeAtLoadMore;
  MyAttachmentsUndo? get undo => _undo;
  bool get undoing => _undoing;
  bool get hasActiveFilters => _sourceKind != null || _conversationId != null;

  ContentRefThumbnailCache? get thumbnails => _deps.thumbnails;
  ContentDownloader? get downloader => _deps.downloader?.call();
  ContentRefFileVerifier? get verify => _deps.verify;
  ContentRefFileSaver? get save => _deps.save;
  ContentRefFileSharer? get share => _deps.share;

  bool isBusy(String refId) => _busy.contains(refId);

  ContentRefView? viewFor(String refId) {
    for (final view in _items) {
      if (view.refId == refId) return view;
    }
    return null;
  }

  /// 进入页面时调用：缓存当前会话状态并在允许时读取第一页。
  void start() {
    _access = _deps.readAccess();
    if (_access == ContentRefAccess.ready) {
      unawaited(load());
    } else {
      notifyListeners();
    }
  }

  /// 会话状态变化（锁定/登出/离线/恢复在线）。离开 ready 时立刻丢弃列表与
  /// 缩略图缓存（不跨会话保留明文元数据/图片）；回到 ready 时重新读取。
  void refreshAccess() {
    if (_disposed) return;
    final next = _deps.readAccess();
    if (next == _access) return;
    final previous = _access;
    _access = next;
    if (next != ContentRefAccess.ready) {
      _epoch++;
      _items.clear();
      _nextCursor = null;
      _loadedOnce = false;
      _loading = false;
      _loadingMore = false;
      _failure = MyAttachmentsFailure.none;
      _errorMessage = null;
      _notice = null;
      _undo = null;
      _undoing = false;
      _busy.clear();
      _deps.thumbnails?.clear();
      notifyListeners();
      return;
    }
    notifyListeners();
    if (previous != ContentRefAccess.ready &&
        _loadedOnce == false &&
        !_loading) {
      unawaited(load());
    }
  }

  /// 重新读取第一页（刷新/重试）。
  Future<void> load() async {
    if (_disposed) return;
    _access = _deps.readAccess();
    final loadPage = _deps.loadPage;
    if (_access != ContentRefAccess.ready || loadPage == null) {
      if (_access == ContentRefAccess.ready) _access = ContentRefAccess.unbound;
      _items.clear();
      _nextCursor = null;
      _loadedOnce = false;
      _failure = MyAttachmentsFailure.none;
      _errorMessage = null;
      _loading = false;
      _loadingMore = false;
      notifyListeners();
      return;
    }
    if (_loading) return;
    final epoch = ++_epoch;
    _loading = true;
    _loadingMore = false;
    _failure = MyAttachmentsFailure.none;
    _errorMessage = null;
    _notice = null;
    _noticeIsError = false;
    _noticeAtLoadMore = false;
    _undo = null;
    _nextCursor = null;
    _items.clear();
    notifyListeners();
    try {
      final page = await loadPage(
        limit: _deps.pageSize,
        sourceKind: _sourceKind,
        conversationId: _conversationId,
      );
      if (_disposed || epoch != _epoch) return;
      _items.addAll(page.items.map(ContentRefView.fromItem));
      _nextCursor = page.nextCursor;
      _loadedOnce = true;
    } on HostRequestException catch (error) {
      if (_disposed || epoch != _epoch) return;
      _applyHostFailure(error.failure, loadingMore: false);
    } on FormatException {
      if (_disposed || epoch != _epoch) return;
      _failure = MyAttachmentsFailure.invalid;
      _errorMessage = '列表响应无效，已拒绝显示（不会猜测内容）；不会自动重试。';
    } catch (_) {
      if (_disposed || epoch != _epoch) return;
      _failure = MyAttachmentsFailure.offline;
      _errorMessage = '读取失败或结果未确认；不会自动重试。';
    } finally {
      if (!_disposed && epoch == _epoch) {
        _loading = false;
        notifyListeners();
      }
    }
  }

  /// 按 keyset 游标续页；游标原样传回，不本地拼接/猜测。
  Future<void> loadMore() async {
    if (_disposed || _loading || _loadingMore) return;
    final cursor = _nextCursor;
    final loadPage = _deps.loadPage;
    _access = _deps.readAccess();
    if (cursor == null || loadPage == null) return;
    if (_access != ContentRefAccess.ready) {
      refreshAccess();
      return;
    }
    final epoch = _epoch;
    _loadingMore = true;
    _notice = null;
    _noticeIsError = false;
    _noticeAtLoadMore = false;
    notifyListeners();
    try {
      final page = await loadPage(
        limit: _deps.pageSize,
        cursor: cursor,
        sourceKind: _sourceKind,
        conversationId: _conversationId,
      );
      if (_disposed || epoch != _epoch) return;
      final seen = _items.map((view) => view.refId).toSet();
      for (final item in page.items) {
        if (seen.add(item.refId)) _items.add(ContentRefView.fromItem(item));
      }
      // A cursor that does not advance is treated as the end rather than looping.
      _nextCursor = page.nextCursor == cursor ? null : page.nextCursor;
      _loadedOnce = true;
    } on HostRequestException catch (error) {
      if (_disposed || epoch != _epoch) return;
      _notice = '加载更多失败：${_hostMessage(error.failure)}';
      _noticeIsError = true;
      _noticeAtLoadMore = true;
    } on FormatException {
      if (_disposed || epoch != _epoch) return;
      _notice = '加载更多失败：分页响应无效；不会猜测后续内容。';
      _noticeIsError = true;
      _noticeAtLoadMore = true;
    } catch (_) {
      if (_disposed || epoch != _epoch) return;
      _notice = '加载更多失败：读取失败或结果未确认。';
      _noticeIsError = true;
      _noticeAtLoadMore = true;
    } finally {
      if (!_disposed && epoch == _epoch) {
        _loadingMore = false;
        notifyListeners();
      }
    }
  }

  void setSourceKind(ContentRefSourceKind? kind) {
    if (_disposed || kind == _sourceKind) return;
    _sourceKind = kind;
    _conversationError = null;
    _reloadForFilters();
  }

  /// 清空全部筛选（来源 + 会话）并重新读取第一页。
  void clearFilters() {
    if (_disposed) return;
    if (_sourceKind == null && _conversationId == null) {
      _conversationError = null;
      notifyListeners();
      return;
    }
    _sourceKind = null;
    _conversationId = null;
    _conversationError = null;
    _reloadForFilters();
  }

  /// 筛选变化时取代在途读取：旧响应因纪元不匹配被丢弃，新筛选立即生效。
  void _reloadForFilters() {
    _epoch++;
    _loading = false;
    _loadingMore = false;
    unawaited(load());
  }

  /// 应用可选的会话筛选（`scopeId == conversationId`）。非法标识不发请求。
  void applyConversationFilter(String raw) {
    if (_disposed) return;
    final trimmed = raw.trim();
    _conversationError = null;
    if (trimmed.isEmpty) {
      if (_conversationId == null) {
        notifyListeners();
        return;
      }
      _conversationId = null;
      _reloadForFilters();
      return;
    }
    final String valid;
    try {
      valid = validateId(trimmed, kind: 'conversation');
    } on FormatException {
      _conversationError = '会话标识无效：只允许 1–64 位字母、数字、下划线与连字符（未发送请求）';
      notifyListeners();
      return;
    }
    if (_conversationId == valid) {
      notifyListeners();
      return;
    }
    _conversationId = valid;
    _reloadForFilters();
  }

  void clearConversationFilter() {
    if (_disposed) return;
    _conversationError = null;
    if (_conversationId == null) {
      notifyListeners();
      return;
    }
    _conversationId = null;
    _reloadForFilters();
  }

  /// 隐藏一条引用：只影响本人列表。成功后从列表移除并提供撤销入口；
  /// 失败时保留该行并诚实提示（不伪造成已隐藏）。
  Future<bool> hide(ContentRefView view) async {
    final action = _deps.hide;
    if (_disposed || action == null || _busy.contains(view.refId)) return false;
    if (_deps.readAccess() != ContentRefAccess.ready) {
      refreshAccess();
      return false;
    }
    _busy.add(view.refId);
    notifyListeners();
    try {
      await action(view.refId, hidden: true);
      if (_disposed) return false;
      final index = _items.indexWhere((row) => row.refId == view.refId);
      if (index >= 0) _items.removeAt(index);
      if (_undo?.view.refId == view.refId) _undo = null;
      _undo = MyAttachmentsUndo(view: view, index: index < 0 ? 0 : index);
      _notice = '已从「我的附件」隐藏。仅影响你的列表，不改来源、他人可见性、存储或配额。';
      _noticeIsError = false;
      _noticeAtLoadMore = false;
      _deps.thumbnails?.evictRef(view.refId);
      return true;
    } on HostRequestException catch (error) {
      if (_disposed) return false;
      _notice = '隐藏失败：${_hostMessage(error.failure)}';
      _noticeIsError = true;
      _noticeAtLoadMore = false;
      return false;
    } on FormatException {
      if (_disposed) return false;
      _notice = '隐藏响应无效，未确认已隐藏；请刷新后重试。';
      _noticeIsError = true;
      _noticeAtLoadMore = false;
      return false;
    } catch (_) {
      if (_disposed) return false;
      _notice = '隐藏失败或结果未确认；不会猜测已隐藏。';
      _noticeIsError = true;
      _noticeAtLoadMore = false;
      return false;
    } finally {
      _busy.remove(view.refId);
      if (!_disposed) notifyListeners();
    }
  }

  /// 撤销上一次隐藏（`hidden:false`），随后重新读取列表恢复服务端顺序。
  Future<void> undoHide() async {
    final undo = _undo;
    final action = _deps.hide;
    if (_disposed || undo == null || _undoing) return;
    if (action == null || _deps.readAccess() != ContentRefAccess.ready) {
      _notice = '当前会话不可恢复隐藏项，请稍后重试';
      _noticeIsError = true;
      _noticeAtLoadMore = false;
      notifyListeners();
      return;
    }
    _undoing = true;
    notifyListeners();
    try {
      await action(undo.view.refId, hidden: false);
      if (_disposed) return;
      _undo = null;
      await load();
      if (_disposed) return;
      _notice = '已恢复显示：${undo.view.title}';
      _noticeIsError = false;
      _noticeAtLoadMore = false;
    } on HostRequestException catch (error) {
      if (_disposed) return;
      _undo = null;
      await load();
      if (_disposed) return;
      _notice = '恢复失败：${_hostMessage(error.failure)}；已重新读取列表核对。';
      _noticeIsError = true;
      _noticeAtLoadMore = false;
    } catch (_) {
      if (_disposed) return;
      _undo = null;
      await load();
      if (_disposed) return;
      _notice = '恢复结果未确认；已重新读取列表核对。';
      _noticeIsError = true;
      _noticeAtLoadMore = false;
    } finally {
      _undoing = false;
      if (!_disposed) notifyListeners();
    }
  }

  /// 单引用撤销：携带 `expectedRevision`。409 版本冲突时绝不盲目重试，
  /// 而是重新读取列表并诚实提示；结果未确认（超时/5xx/坏响应）同样刷新核对。
  Future<bool> revoke(ContentRefView view) async {
    final action = _deps.revoke;
    if (_disposed || action == null || _busy.contains(view.refId)) return false;
    if (_deps.readAccess() != ContentRefAccess.ready) {
      refreshAccess();
      return false;
    }
    _busy.add(view.refId);
    _notice = null;
    notifyListeners();
    try {
      final result = await action(view.refId, expectedRevision: view.revision);
      if (_disposed) return false;
      _items.removeWhere((row) => row.refId == view.refId);
      if (_undo?.view.refId == view.refId) _undo = null;
      _deps.thumbnails?.evictRef(view.refId);
      downloader?.cancel(view.refId);
      _notice = result.state == 'deleted'
          ? '已删除该来源条目；仅此引用失效，其他合法引用与文件字节不受影响。'
          : '已撤销该引用；仅此引用失效，其他合法引用不受影响。';
      _noticeIsError = false;
      _noticeAtLoadMore = false;
      return true;
    } on HostRequestException catch (error) {
      if (_disposed) return false;
      final code = error.failure.code;
      if (code == FailureCode.conflict) {
        await _refreshWithNotice(
          '来源已变化（版本冲突，409）：未执行撤销；列表已刷新，请确认最新状态后重试。',
          error: true,
        );
      } else if (code == FailureCode.notFound ||
          code == FailureCode.forbidden ||
          code == FailureCode.unauthenticated) {
        _deps.thumbnails?.evictRef(view.refId);
        await _refreshWithNotice('无权撤销或该引用已不可用；已清理对应缓存并重新读取列表核对。', error: true);
      } else {
        await _refreshWithNotice(
          '撤销结果未确认（${_hostMessage(error.failure)}）；已重新读取列表核对，请以列表为准。',
          error: true,
        );
      }
      return false;
    } on FormatException {
      if (_disposed) return false;
      await _refreshWithNotice('撤销响应无效，结果未确认；已重新读取列表核对，请以列表为准。', error: true);
      return false;
    } catch (_) {
      if (_disposed) return false;
      await _refreshWithNotice('撤销结果未确认；已重新读取列表核对，请以列表为准。', error: true);
      return false;
    } finally {
      _busy.remove(view.refId);
      if (!_disposed) notifyListeners();
    }
  }

  /// 下载/预览/保存/分享发现宿主已回收字节或撤权：清掉对应缩略图与在途下载，
  /// 再重新读取列表核对（不保留旧图或旧元数据当成功）。
  Future<void> handleUnavailable(ContentRefView view) async {
    if (_disposed) return;
    _deps.thumbnails?.evictRef(view.refId);
    downloader?.cancel(view.refId);
    await _refreshWithNotice('附件已不可用（可能已撤销或清理）；已清理对应缓存并重新读取列表核对。', error: true);
  }

  Future<void> _refreshWithNotice(String message, {required bool error}) async {
    await load();
    if (_disposed) return;
    _notice = message;
    _noticeIsError = error;
    _noticeAtLoadMore = false;
    notifyListeners();
  }

  /// 跳转到来源消息（仅消息类引用）。结果由调用方以提示呈现。
  Future<ContentRefOpenOutcome> openSource(ContentRefView view) async {
    final opener = _deps.openSource;
    if (opener == null || view.sourceKind != ContentRefSourceKind.message) {
      return ContentRefOpenOutcome.unavailable;
    }
    if (_deps.readAccess() != ContentRefAccess.ready) {
      refreshAccess();
      return ContentRefOpenOutcome.unavailable;
    }
    try {
      return await opener(view);
    } catch (_) {
      return ContentRefOpenOutcome.unavailable;
    }
  }

  /// 在界面提示区展示一条来源跳转结果。
  void showNotice(String message, {bool error = false}) {
    if (_disposed) return;
    _notice = message;
    _noticeIsError = error;
    _noticeAtLoadMore = false;
    notifyListeners();
  }

  void dismissNotice() {
    if (_disposed || _notice == null) return;
    _notice = null;
    _noticeIsError = false;
    _noticeAtLoadMore = false;
    notifyListeners();
  }

  /// 读取图片预览字节（受当前会话门控）。
  Future<Uint8List> readImagePreview(ContentRefView view) async {
    final reader = _deps.readImage;
    if (_disposed ||
        reader == null ||
        _deps.readAccess() != ContentRefAccess.ready) {
      throw const ContentRefThumbnailFetchException(
        ContentRefThumbnailFailure.unavailable,
        '当前会话不可预览，请先登录、解锁并保持在线',
      );
    }
    return reader(view);
  }

  /// 读取语音预览载荷（受当前会话门控）。
  Future<ContentRefAudioPayload> readAudioPreview(ContentRefView view) async {
    final reader = _deps.readAudio;
    if (_disposed ||
        reader == null ||
        _deps.readAccess() != ContentRefAccess.ready) {
      throw const ContentRefPreviewUnsupported('当前会话不可预览语音，请先登录、解锁并保持在线');
    }
    return reader(view);
  }

  void _applyHostFailure(Failure failure, {required bool loadingMore}) {
    switch (failure.code) {
      case FailureCode.invalidArgument:
        _failure = MyAttachmentsFailure.invalid;
        _errorMessage = loadingMore
            ? '加载更多失败：分页或筛选参数无效；请刷新后重试。'
            : '筛选或分页参数无效（游标可能过期）；不会猜测内容，请刷新后重试。';
      case FailureCode.unauthenticated:
      case FailureCode.forbidden:
        _failure = MyAttachmentsFailure.denied;
        _errorMessage = '无权限查看附件列表；不会推测结果，也不会自动重试。';
      case FailureCode.unavailable:
      case FailureCode.rateLimited:
      case FailureCode.internal:
        _failure = MyAttachmentsFailure.offline;
        _errorMessage = '当前离线或宿主暂不可用；读取失败，不会自动重试。';
      default:
        _failure = MyAttachmentsFailure.unavailable;
        _errorMessage = '读取失败或结果未确认（${_hostMessage(failure)}）；不会自动重试。';
    }
  }

  static String _hostMessage(Failure failure) => switch (failure.code) {
    FailureCode.invalidArgument => '参数无效',
    FailureCode.unauthenticated => '未登录或会话已过期',
    FailureCode.forbidden => '无权限',
    FailureCode.notFound => '不存在或不可见',
    FailureCode.conflict => '版本冲突',
    FailureCode.rateLimited => '请求过于频繁',
    FailureCode.unavailable || FailureCode.internal => '宿主暂不可用',
    _ => '宿主拒绝了请求',
  };

  @override
  void dispose() {
    _disposed = true;
    _epoch++;
    super.dispose();
  }
}
