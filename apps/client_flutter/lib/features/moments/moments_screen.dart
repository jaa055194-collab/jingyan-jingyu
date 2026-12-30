import 'dart:async';
import 'dart:typed_data';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/status_panel.dart';
import '../../net/host_connection.dart';
import '../../net/moments_api.dart';
import '../../ui/ui.dart';
import '../space/space_screen.dart';
import 'generated_image_view.dart';

typedef MomentsFeedLoader = Future<MomentFeed> Function({
  int? afterSeq,
  int limit,
  String? topic,
});
typedef MomentPublisher = Future<Moment> Function({
  required String text,
  required MomentVisibility visibility,
  required List<String> topics,
});
typedef MomentDeleter = Future<void> Function(String momentId);
typedef MomentLikeToggle = Future<MomentLikeState> Function(String momentId);
typedef MomentCommentsLoader = Future<List<MomentComment>> Function(
  String momentId,
);
typedef MomentCommentSender = Future<MomentComment> Function(
  String momentId,
  String text,
);
typedef MomentCommentDeleter = Future<void> Function(
  String momentId,
  String commentId,
);
typedef MomentAttachmentLoader = Future<Uint8List> Function(String momentId);

/// FR-26/FR-27 动态流（朋友圈在线首片）。
///
/// 只展示宿主返回的、当前账号可见的动态：可见性、点赞/评论权限全部在服务端
/// 判定，本页不推断也不本地伪造。读用显式拉取/刷新；发布、点赞、评论、删除
/// 只在用户显式操作后发起，且只有收到宿主回执才更新界面。未连接宿主、空态、
/// 离线、拒绝与响应无效都是分开的诚实状态。
class MomentsScreen extends StatefulWidget {
  const MomentsScreen({
    super.key,
    this.loadFeed,
    this.publish,
    this.deleteMoment,
    this.like,
    this.unlike,
    this.loadComments,
    this.addComment,
    this.deleteComment,
    this.loadAttachment,
    this.myAccountId,
    this.sessionContext,
    this.sessionChanges,
    this.offline = false,
    this.cachedAt,
    this.isPending,
    this.pendingCount = 0,
    this.failedCount = 0,
  });

  /// 宿主信息流读取。Null 表示当前没有可用连接，页面显示诚实的未连接态。
  final MomentsFeedLoader? loadFeed;

  /// 发布动态。Null 表示不可发布（例如未连接宿主）。
  final MomentPublisher? publish;
  final MomentDeleter? deleteMoment;
  final MomentLikeToggle? like;
  final MomentLikeToggle? unlike;
  final MomentCommentsLoader? loadComments;
  final MomentCommentSender? addComment;
  final MomentCommentDeleter? deleteComment;
  final MomentAttachmentLoader? loadAttachment;

  /// 当前登录账号；只有作者本人看到删除入口。
  final String? myAccountId;

  /// 非空的当前会话身份；变化后清除已加载内容。同账号解锁后旧回执也不再生效。
  final Object? Function()? sessionContext;
  final Listenable? sessionChanges;

  /// 最近一次读取来自本机加密缓存（离线或宿主瞬态不可用）。离线时页面显示
  /// 顶部 banner、发布/删除先存本机，点赞与评论按钮禁用并说明需要联网。
  final bool offline;

  /// 缓存写入时间（UTC），用于 banner 的「上次同步」时间。
  final DateTime? cachedAt;

  /// 该 id 是否有未同步的本地操作（离线发布用本地临时 id）。
  final bool Function(String id)? isPending;

  /// 待同步发布 + 删除条数。
  final int pendingCount;

  /// 同步永久失败、等待下次重试的条数。
  final int failedCount;

  @override
  State<MomentsScreen> createState() => _MomentsScreenState();
}

enum _LoadFailure { denied, unavailable, malformed, internal, failed }

class _MomentsScreenState extends State<MomentsScreen> {
  static const int _pageSize = 20;

  List<Moment>? _moments;
  bool _loading = false;
  bool _submitted = false;
  _LoadFailure? _failure;
  bool _hasMore = false;
  int? _nextAfterSeq;
  String? _notice;

  /// The non-focal entry whose detail is open. The newest entry is the page's
  /// focal subject and is always open; only one older entry expands at a time,
  /// so opening the next one collapses the previous one.
  String? _expandedId;

  /// Reading column cap on wide layouts; the page keeps one open list.
  static const double _contentMaxWidth = 760;

  /// Horizontal page padding: 16 on phone layouts, 24 on wide ones.
  double _pagePad(BuildContext context) =>
      MediaQuery.sizeOf(context).width < 720
      ? JySpace.pageNarrow
      : JySpace.pageWide;

  /// Moment ids with an in-flight like/unlike write. A second tap on the same
  /// row is ignored until the host acknowledges the first one, so a double-tap
  /// cannot dispatch like+unlike back to back and flip the row twice.
  final Set<String> _likeBusy = <String>{};

  late final Object? _openingContext;
  late final Listenable? _sessionChanges;
  bool _sessionInvalid = false;
  bool _sessionMatchedOnInit = true;

  bool get _sessionMatches =>
      !_sessionInvalid &&
      (widget.sessionContext == null
          ? _sessionChanges == null
          : _sessionMatchedOnInit &&
                widget.sessionContext!() == _openingContext);

  @override
  void initState() {
    super.initState();
    _openingContext = widget.sessionContext?.call();
    _sessionMatchedOnInit =
        widget.sessionContext == null || _openingContext != null;
    _sessionChanges = widget.sessionChanges;
    _sessionChanges?.addListener(_onSessionChanged);
    unawaited(_load());
  }

  @override
  void didUpdateWidget(MomentsScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.sessionChanges, widget.sessionChanges) ||
        !_sessionMatches) {
      _invalidateSession();
    }
  }

  @override
  void dispose() {
    _sessionChanges?.removeListener(_onSessionChanged);
    super.dispose();
  }

  void _onSessionChanged() {
    if (mounted && !_sessionMatches) _invalidateSession();
  }

  void _invalidateSession() {
    if (_sessionInvalid) return;
    setState(() {
      _sessionInvalid = true;
      _moments = null;
      _loading = false;
      _submitted = false;
      _failure = null;
      _hasMore = false;
      _nextAfterSeq = null;
      _notice = null;
    });
  }

  void _setNotice(String message) {
    if (mounted) setState(() => _notice = message);
  }

  _LoadFailure _classify(Object error) {
    if (error is! HostRequestException) return _LoadFailure.malformed;
    return switch (error.failure.code) {
      FailureCode.unauthenticated ||
      FailureCode.forbidden => _LoadFailure.denied,
      FailureCode.unavailable ||
      FailureCode.rateLimited => _LoadFailure.unavailable,
      FailureCode.internal => _LoadFailure.internal,
      _ => _LoadFailure.failed,
    };
  }

  /// 顶部同步 banner 文案：离线缓存说明 + 待同步/失败计数（在线且无待同步
  /// 内容时为 null，不占空间）。
  String? get _syncBannerMessage {
    final parts = <String>[];
    if (widget.offline) {
      final cachedAt = widget.cachedAt;
      parts.add(
        '离线：显示本机加密缓存'
        '（${cachedAt == null ? '上次同步时间未知' : '上次同步 ${_syncTime(cachedAt)}'}）。'
        '发布与删除会先存本机，联网后自动同步；点赞与评论需联网。',
      );
    }
    if (widget.pendingCount > 0) {
      parts.add('${widget.pendingCount} 条动态待联网同步。');
    }
    if (widget.failedCount > 0) {
      parts.add('${widget.failedCount} 条同步失败，联网后重试。');
    }
    return parts.isEmpty ? null : parts.join(' ');
  }

  static String _syncTime(DateTime value) {
    final utc = value.toUtc();
    String two(int number) => number.toString().padLeft(2, '0');
    return '${two(utc.month)}-${two(utc.day)} ${two(utc.hour)}:${two(utc.minute)} UTC';
  }

  static const List<String> _weekdays = ['一', '二', '三', '四', '五', '六', '日'];

  /// Absolute UTC day of a feed row, so the list is grouped by the same clock
  /// the row timestamps use. No relative "today" label is invented.
  static String _dayLabel(DateTime value) {
    final utc = value.toUtc();
    String two(int number) => number.toString().padLeft(2, '0');
    return '${utc.year}-${two(utc.month)}-${two(utc.day)} · 周'
        '${_weekdays[utc.weekday - 1]}';
  }

  static String _failureTitle(_LoadFailure failure) => switch (failure) {
    _LoadFailure.denied => '未认证或无权限',
    _LoadFailure.unavailable => '暂时无法读取动态',
    _LoadFailure.malformed => '动态响应无效或过大',
    _LoadFailure.internal => '宿主内部错误，请稍后重试',
    _LoadFailure.failed => '读取失败或结果未知',
  };

  static String _failureDetail(_LoadFailure failure) => switch (failure) {
    _LoadFailure.denied => '登录状态或账号权限已变化；请返回后重新打开动态。',
    _LoadFailure.unavailable => '宿主暂不可用；不会自动重试。',
    _LoadFailure.malformed => '未显示任何条目，避免把无效数据当真。',
    _LoadFailure.internal => '宿主返回了内部错误；不会自动重试，请稍后手动刷新。',
    _LoadFailure.failed => '请稍后手动重试；不会自动重试。',
  };

  /// Flattens the feed into date headings and entries, keeping the host's
  /// newest-first order. The heading text is the row's own UTC date.
  List<_FeedRow> _feedRows(List<Moment> moments) {
    final rows = <_FeedRow>[];
    String? day;
    for (var index = 0; index < moments.length; index++) {
      final moment = moments[index];
      final label = _dayLabel(moment.createdAt);
      if (label != day) {
        rows.add(_FeedRowDate(label));
        day = label;
      }
      rows.add(_FeedRowMoment(moment, index));
    }
    return rows;
  }

  Future<void> _load({MomentsFeedLoader? loader, int? afterSeq}) async {
    final load = loader ?? widget.loadFeed;
    if (load == null || _loading || !_sessionMatches) return;
    setState(() {
      _loading = true;
      _failure = null;
      _notice = null;
      // A refresh keeps the rows already on screen while the read runs, so the
      // surface does not jump to a spinner and lose the reader's place. Only a
      // first load or a retry after a failed first load resets the content.
      if (afterSeq == null && _moments == null) {
        _submitted = false;
      }
    });
    try {
      final feed = await load(limit: _pageSize, afterSeq: afterSeq);
      if (!mounted || !_sessionMatches) return;
      final next = afterSeq == null
          ? List<Moment>.unmodifiable(feed.moments)
          : List<Moment>.unmodifiable([...?_moments, ...feed.moments]);
      setState(() {
        _moments = next;
        // An open older entry that the host no longer returns is closed, so
        // the expansion never points at content this page is not showing.
        if (_expandedId != null && !next.any((row) => row.id == _expandedId)) {
          _expandedId = null;
        }
        _hasMore = feed.hasMore;
        _nextAfterSeq = feed.nextAfterSeq;
        _loading = false;
        _submitted = true;
      });
    } catch (error) {
      if (!mounted || !_sessionMatches) return;
      setState(() {
        _loading = false;
        _failure = _classify(error);
        // A denial revokes the old rows too. A transient outage may retain
        // a previously authorised page, with an explicit stale-data banner.
        if (_failure == _LoadFailure.denied) {
          _moments = null;
          _hasMore = false;
          _nextAfterSeq = null;
          _expandedId = null;
        }
        _submitted = true;
      });
    }
  }

  Future<void> _toggleLike(Moment moment) async {
    final toggle = moment.likedByMe ? widget.unlike : widget.like;
    if (toggle == null ||
        _likeBusy.contains(moment.id) ||
        !_sessionMatches ||
        widget.offline ||
        (widget.isPending?.call(moment.id) ?? false)) {
      return;
    }
    _likeBusy.add(moment.id);
    setState(() => _notice = null);
    try {
      final state = await toggle(moment.id);
      if (!mounted || !_sessionMatches) return;
      setState(() {
        final current = _moments;
        if (current == null) return;
        _moments = List<Moment>.unmodifiable([
          for (final row in current)
            row.id == moment.id
                ? row.copyWith(
                    likeCount: state.likeCount,
                    likedByMe: state.liked,
                  )
                : row,
        ]);
      });
    } catch (_) {
      // No optimistic flip: a failed write leaves the previous host state.
      _setNotice('点赞失败，状态未改变。');
    } finally {
      _likeBusy.remove(moment.id);
    }
  }

  Future<void> _openComments(Moment moment) async {
    if (widget.loadComments == null ||
        !_sessionMatches ||
        widget.offline ||
        (widget.isPending?.call(moment.id) ?? false)) {
      return;
    }
    final myAccountId = widget.myAccountId;
    await showJySheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (_) => JySessionDismiss(
        changes: _sessionChanges,
        active: () => _sessionMatches,
        child: _CommentsSheet(
          moment: moment,
          loadComments: widget.loadComments!,
          addComment: widget.addComment,
          deleteComment: widget.deleteComment,
          myAccountId: myAccountId,
          onCountChanged: (count) {
            if (!mounted) return;
            setState(() {
              final current = _moments;
              if (current == null) return;
              _moments = List<Moment>.unmodifiable([
                for (final row in current)
                  row.id == moment.id ? row.copyWith(commentCount: count) : row,
              ]);
            });
          },
        ),
      ),
    );
  }

  Future<_PublicationCheck> _checkPublication(
    String text,
    MomentVisibility visibility,
  ) async {
    if (_loading ||
        !_sessionMatches ||
        widget.loadFeed == null ||
        widget.offline) {
      return _PublicationCheck.unavailable;
    }
    final previous = _moments?.map((row) => row.id).toSet() ?? <String>{};
    await _load();
    if (!mounted ||
        !_sessionMatches ||
        _failure != null ||
        widget.offline ||
        _moments == null) {
      return _PublicationCheck.unavailable;
    }
    final possibleMatch = _moments!.any(
      (row) =>
          !previous.contains(row.id) &&
          row.authorId == widget.myAccountId &&
          row.text.trim() == text.trim() &&
          row.visibility == visibility,
    );
    return possibleMatch ? _PublicationCheck.similar : _PublicationCheck.absent;
  }

  Future<void> _openCompose() async {
    final publisher = widget.publish;
    if (publisher == null || !_sessionMatches) return;
    final moment = await showJySheet<Moment>(
      context: context,
      isScrollControlled: true,
      builder: (_) => JySessionDismiss(
        changes: _sessionChanges,
        active: () => _sessionMatches,
        child: _ComposeSheet(
          publisher: publisher,
          offline: widget.offline,
          authorId: widget.myAccountId,
          checkPublication: _checkPublication,
        ),
      ),
    );
    if (!mounted || !_sessionMatches || moment == null) return;
    final current = _moments ?? const <Moment>[];
    final queued =
        widget.offline || (widget.isPending?.call(moment.id) ?? false);
    setState(() {
      _failure = null;
      _notice = queued ? '已保存到本机，联网后自动同步。' : '已发布到动态。';
      _moments = List<Moment>.unmodifiable([
        moment,
        for (final row in current)
          if (row.id != moment.id) row,
      ]);
      _submitted = true;
      // The just-published moment is the new focal entry and is open.
      _expandedId = null;
    });
  }

  Future<void> _deleteMoment(Moment moment) async {
    final deleter = widget.deleteMoment;
    if (deleter == null || !_sessionMatches) return;
    final confirmed = await showJyDialog<bool>(
      context: context,
      builder: (dialogContext) => JySessionDismiss(
        changes: _sessionChanges,
        active: () => mounted && _sessionMatches,
        child: AlertDialog(
          key: const Key('moments-delete-confirmation'),
          title: const Text('删除这条动态？'),
          content: Text(
            (widget.isPending?.call(moment.id) ?? false)
                ? '这条动态还在待同步队列里。删除会取消本机待发布内容，无法恢复。'
                : widget.offline
                ? '本机会先隐藏这条动态。联网同步后，正文、话题、点赞和评论将被删除，无法恢复。'
                : '删除后正文、话题、点赞和评论都会从宿主删除，无法恢复。',
          ),
          actions: [
            TextButton(
              key: const Key('moments-delete-cancel'),
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              key: const Key('moments-delete-confirm'),
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Text('删除'),
            ),
          ],
        ),
      ),
    );
    if (confirmed != true || !mounted || !_sessionMatches) return;
    try {
      await deleter(moment.id);
      if (!mounted || !_sessionMatches) return;
      final current = _moments ?? const <Moment>[];
      setState(() {
        _notice = null;
        _moments = List<Moment>.unmodifiable([
          for (final row in current)
            if (row.id != moment.id) row,
        ]);
        if (_expandedId == moment.id) _expandedId = null;
      });
    } catch (_) {
      _setNotice('删除失败，动态仍保留。');
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!_sessionMatches) {
      return Scaffold(
        body: SafeArea(
          child: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(JySpace.xl),
              child: StatusPanel(
                key: const Key('moments-session-invalid'),
                icon: Icons.lock_outline_rounded,
                title: '动态已清除',
                detail: '登录、锁定或账号已变化；请重新打开动态。',
              ),
            ),
          ),
        ),
      );
    }
    final space = SpaceScreen.maybeOf(context);
    final bound = widget.loadFeed != null;
    final double pagePad = _pagePad(context);
    final String? syncMessage = _syncBannerMessage;
    final failure = _failure;
    final String? notice = _notice;
    return Scaffold(
      appBar: space == null && Navigator.canPop(context)
          ? AppBar(title: const Text('动态'))
          : null,
      body: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: EdgeInsetsDirectional.fromSTEB(
                pagePad,
                JySpace.sm,
                pagePad,
                0,
              ),
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: _contentMaxWidth),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (space != null) _toolbar(context, bound),
                      if (syncMessage != null)
                        Padding(
                          padding: const EdgeInsets.only(bottom: JySpace.sm),
                          child: JyBanner(
                            key: const Key('moments-offline-banner'),
                            message: syncMessage,
                            kind: widget.failedCount > 0
                                ? JyBannerKind.error
                                : JyBannerKind.info,
                          ),
                        ),
                      if (space == null) _toolbar(context, bound),
                      // A failed refresh keeps the rows already read and puts
                      // the error next to them; the full failure panel is only
                      // for a first read that produced nothing.
                      if (failure != null && _moments != null)
                        Padding(
                          padding: const EdgeInsets.only(top: JySpace.sm),
                          child: JyBanner(
                            key: const Key('moments-refresh-error'),
                            message:
                                '${_failureTitle(failure)}；页面上的内容来自上次读取，请手动重试。',
                            kind: JyBannerKind.error,
                          ),
                        ),
                      if (notice != null)
                        Padding(
                          padding: const EdgeInsets.only(top: JySpace.sm),
                          child: JyBanner(
                            message: notice,
                            kind: notice.contains('失败')
                                ? JyBannerKind.error
                                : JyBannerKind.success,
                            onClose: () => setState(() => _notice = null),
                          ),
                        ),
                      const SizedBox(height: JySpace.sm),
                    ],
                  ),
                ),
              ),
            ),
            Expanded(
              child: Padding(
                padding: EdgeInsets.symmetric(horizontal: pagePad),
                child: _body(context, bound),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// The page's honest one-line status plus its two real actions. 发布 is the
  /// single strongest action; refresh is a quiet 48dp icon. At 200% text the
  /// status and the actions take separate rows instead of squeezing the status.
  Widget _toolbar(BuildContext context, bool bound) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    final status = !bound
        ? '尚未连接宿主'
        : _failure != null && _moments == null
        ? '读取失败。'
        : _loading
        ? '正在读取动态…'
        : widget.offline
        ? '离线：只展示本机加密缓存。'
        : '只展示宿主返回的可见动态。';
    final space = SpaceScreen.maybeOf(context);
    final actions = <Widget>[
      IconButton(
        key: const Key('moments-refresh'),
        tooltip: '刷新动态',
        onPressed: _loading || !bound ? null : () => _load(),
        icon: _loading
            ? const SizedBox.square(
                dimension: JySpace.xl,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : const Icon(Icons.refresh_rounded),
      ),
      if (widget.publish != null)
        Padding(
          padding: const EdgeInsetsDirectional.only(start: JySpace.xs),
          child: FilledButton.icon(
            key: const Key('moments-open-compose'),
            onPressed: _openCompose,
            style: FilledButton.styleFrom(
              shape: JyShapes.pill,
              minimumSize: const Size(72, JySpace.touchTarget),
              padding: const EdgeInsets.symmetric(horizontal: JySpace.lg),
            ),
            icon: const Icon(Icons.add_rounded, size: 20),
            label: const Text('发布'),
          ),
        ),
    ];
    if (space != null) return space.toolbar(context, actions);
    final actionRow = Row(mainAxisSize: MainAxisSize.min, children: actions);
    final statusText = Text(
      status,
      style: text.bodySmall?.copyWith(color: palette.text3),
    );
    final bool stacked = MediaQuery.textScalerOf(context).scale(1) >= 1.5;
    if (stacked) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          statusText,
          Padding(
            padding: const EdgeInsets.only(top: JySpace.xs),
            child: Align(
              alignment: AlignmentDirectional.centerEnd,
              child: actionRow,
            ),
          ),
        ],
      );
    }
    return Row(
      children: [
        Expanded(child: statusText),
        actionRow,
      ],
    );
  }

  Widget _body(BuildContext context, bool bound) {
    final palette = JyPalette.of(context);
    final failure = _failure;
    if (!bound) {
      return Center(
        key: const ValueKey('moments-unbound-state'),
        child: const SingleChildScrollView(
          padding: EdgeInsets.all(JySpace.xl),
          child: StatusPanel(
            key: Key('moments-unbound'),
            tone: StatusTone.offline,
            icon: Icons.link_off_rounded,
            title: '当前未连接宿主',
            detail: '连接宿主后才能读取和发布动态。',
          ),
        ),
      );
    }
    if (failure != null && _moments == null) {
      return Center(
        key: const ValueKey('moments-failed-state'),
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(JySpace.xl),
          child: StatusPanel(
            key: Key('moments-${failure.name}'),
            tone: failure == _LoadFailure.unavailable
                ? StatusTone.offline
                : StatusTone.error,
            icon: failure == _LoadFailure.unavailable
                ? Icons.cloud_off_rounded
                : Icons.error_outline_rounded,
            title: _failureTitle(failure),
            detail: _failureDetail(failure),
            action: FilledButton.tonal(
              key: const Key('moments-retry'),
              style: FilledButton.styleFrom(
                backgroundColor: palette.signalSoft,
                foregroundColor: palette.onSignalSoft,
              ),
              onPressed: _loading ? null : () => _load(),
              child: const Text('手动重试'),
            ),
          ),
        ),
      );
    }
    if (_moments == null && !_submitted) {
      return Center(
        key: const ValueKey('moments-loading'),
        child: const Padding(
          padding: EdgeInsets.all(JySpace.xl),
          child: JyBusyIndicator(label: '正在读取动态'),
        ),
      );
    }
    final moments = _moments ?? const <Moment>[];
    if (moments.isEmpty) {
      return Center(
        key: const ValueKey('moments-empty-state'),
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(JySpace.xl),
          child: StatusPanel(
            key: const Key('moments-empty'),
            icon: Icons.dynamic_feed_outlined,
            title: widget.offline ? '本机还没有缓存动态' : '还没有动态',
            detail: widget.offline
                ? (widget.publish == null
                      ? '离线时只显示本人缓存动态；联网后会自动更新。'
                      : '离线时可以发布，内容先存本机，联网后自动同步。')
                : (widget.publish == null ? '当前没有可见动态。' : '发布第一条动态，或等待好友分享。'),
            action: widget.publish == null
                ? null
                : FilledButton(
                    key: const Key('moments-empty-compose'),
                    onPressed: _openCompose,
                    child: const Text('发布动态'),
                  ),
          ),
        ),
      );
    }
    final inSpace = SpaceScreen.maybeOf(context) != null;
    final rows = inSpace
        ? <_FeedRow>[
            for (int i = 0; i < moments.length; i++)
              _FeedRowMoment(moments[i], i),
          ]
        : _feedRows(moments);
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: _contentMaxWidth),
        child: RefreshIndicator(
          onRefresh: () => _load(),
          color: palette.signal,
          child: ListView.builder(
            key: const Key('moments-feed'),
            physics: const AlwaysScrollableScrollPhysics(),
            padding: const EdgeInsets.only(
              top: JySpace.sm,
              // Clear the floating dock so the last entry can scroll above it.
              bottom: JySpace.x5 + JySpace.xxl,
            ),
            itemCount: rows.length + (_hasMore ? 1 : 0),
            itemBuilder: (context, index) {
              if (index >= rows.length) {
                return Padding(
                  padding: const EdgeInsets.symmetric(vertical: JySpace.md),
                  child: Center(
                    child: TextButton(
                      key: const Key('moments-load-more'),
                      onPressed: _loading || _nextAfterSeq == null
                          ? null
                          : () => _load(afterSeq: _nextAfterSeq),
                      child: const Text('加载更早的动态'),
                    ),
                  ),
                );
              }
              final row = rows[index];
              final child = switch (row) {
                _FeedRowDate(:final day) => _MomentDateHeader(day: day),
                _FeedRowMoment(:final moment, :final position) => _momentEntry(
                  context,
                  moment,
                  position,
                ),
              };
              if (inSpace) {
                return Padding(
                  padding: const EdgeInsets.only(bottom: JySpace.md),
                  child: child,
                );
              }
              final bool separated =
                  index > 0 &&
                  row is _FeedRowMoment &&
                  rows[index - 1] is _FeedRowMoment;
              if (!separated) return child;
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Divider(height: 1, thickness: 1, color: palette.hairline),
                  child,
                ],
              );
            },
          ),
        ),
      ),
    );
  }

  void _previewImage(Uint8List bytes) {
    if (!_sessionMatches) return;
    showJyDialog<void>(
      context: context,
      builder: (dialogContext) => JySessionDismiss(
        changes: _sessionChanges,
        active: () => mounted && _sessionMatches,
        child: Dialog.fullscreen(
          backgroundColor: Colors.black,
          child: SafeArea(
            child: Stack(
              fit: StackFit.expand,
              children: [
                InteractiveViewer(
                  child: Image.memory(
                    bytes,
                    fit: BoxFit.contain,
                    semanticLabel: '动态配图大图',
                    errorBuilder: (_, _, _) => const Center(
                      child: Text(
                        '图片暂时无法显示。',
                        style: TextStyle(color: Colors.white),
                      ),
                    ),
                  ),
                ),
                Align(
                  alignment: AlignmentDirectional.topEnd,
                  child: IconButton.filled(
                    tooltip: '关闭大图',
                    onPressed: () => Navigator.pop(dialogContext),
                    icon: const Icon(Icons.close_rounded),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  void _openDetails(Moment moment) {
    if (!_sessionMatches) return;
    showJyDialog<void>(
      context: context,
      builder: (dialogContext) => JySessionDismiss(
        changes: _sessionChanges,
        active: () => mounted && _sessionMatches,
        child: AlertDialog(
          title: const Text('动态详情'),
          content: Text(
            '作者 ID ${moment.authorId} · 序号 ${moment.seq}',
            key: ValueKey('moments-meta-${moment.id}'),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: const Text('关闭'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _momentEntry(BuildContext context, Moment moment, int position) {
    final bool focal = position == 0;
    final inSpace = SpaceScreen.maybeOf(context) != null;
    final pending = widget.isPending?.call(moment.id) ?? false;
    final canInteract = !widget.offline && !pending;
    return JyEntrance(
      // 图片异步到达时不再重跑位移动画，避免阅读位置与图像内容闪动。
      index: moment.attachmentId == null ? position : -1,
      child: _MomentEntry(
        key: ValueKey('moment-${moment.id}'),
        moment: moment,
        focal: focal,
        inSpace: inSpace,
        expanded: inSpace || focal || _expandedId == moment.id,
        pending: pending,
        canLike:
            canInteract &&
            (moment.likedByMe ? widget.unlike : widget.like) != null,
        canComment: canInteract && widget.loadComments != null,
        onOpenImage: (bytes) => _previewImage(bytes),
        onInfo: () => _openDetails(moment),
        canDelete:
            widget.deleteMoment != null &&
            moment.authorId == widget.myAccountId,
        loadAttachment: widget.loadAttachment,
        onExpand: () => setState(() => _expandedId = moment.id),
        onCollapse: () => setState(() => _expandedId = null),
        onLike: () => _toggleLike(moment),
        onComments: () => _openComments(moment),
        onDelete: () => _deleteMoment(moment),
      ),
    );
  }
}

/// One row of the flattened feed: either a UTC date heading or an entry.
sealed class _FeedRow {
  const _FeedRow();
}

class _FeedRowDate extends _FeedRow {
  const _FeedRowDate(this.day);
  final String day;
}

class _FeedRowMoment extends _FeedRow {
  const _FeedRowMoment(this.moment, this.position);
  final Moment moment;

  /// Position in the host-ordered feed; 0 is the focal, newest entry.
  final int position;
}

/// The UTC date heading that keeps the list organised by time.
class _MomentDateHeader extends StatelessWidget {
  const _MomentDateHeader({required this.day});

  final String day;

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    return Padding(
      padding: const EdgeInsetsDirectional.only(
        top: JySpace.lg,
        bottom: JySpace.xs,
      ),
      child: Semantics(
        header: true,
        child: Text(
          day,
          style: text.bodySmall?.copyWith(
            color: palette.text3,
            fontFeatures: JyTypography.tabularFigures,
          ),
        ),
      ),
    );
  }
}

/// One moment in the open, time-ordered list.
///
/// The newest entry is the page's focal subject: it is one type step above the
/// rest and stays open. Every other entry is a compact preview that expands
/// into its detail on tap (one at a time). Nothing here is invented: author,
/// time, visibility, topics, counts and the technical line all come from the
/// [Moment] the host returned.
class _MomentEntry extends StatelessWidget {
  const _MomentEntry({
    super.key,
    required this.moment,
    required this.focal,
    required this.inSpace,
    required this.onOpenImage,
    required this.onInfo,
    required this.expanded,
    required this.pending,
    required this.canLike,
    required this.canComment,
    required this.canDelete,
    required this.loadAttachment,
    required this.onExpand,
    required this.onCollapse,
    required this.onLike,
    required this.onComments,
    required this.onDelete,
  });

  final Moment moment;
  final bool focal;
  final bool inSpace;
  final ValueChanged<Uint8List> onOpenImage;
  final VoidCallback onInfo;
  final bool expanded;

  /// 本地未同步（离线发布/删除尚未被宿主确认）。
  final bool pending;
  final bool canLike;
  final bool canComment;
  final bool canDelete;
  final MomentAttachmentLoader? loadAttachment;
  final VoidCallback onExpand;
  final VoidCallback onCollapse;
  final VoidCallback onLike;
  final VoidCallback onComments;
  final VoidCallback onDelete;

  static String _time(Moment moment) => moment.createdAt
      .toIso8601String()
      .substring(0, 16)
      .replaceFirst('T', ' ');

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    final local = moment.createdAt.toLocal();
    final String meta = inSpace
        ? '${local.toIso8601String().substring(0, 16).replaceFirst('T', ' ')} · ${moment.visibility.label}'
        : '${focal ? '最新 · ' : ''}${_time(moment)} UTC · ${moment.visibility.label}';
    final Widget header = Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 2),
          child: JyAvatar(
            label: moment.authorName,
            size: inSpace || focal ? 40 : 36,
          ),
        ),
        const SizedBox(width: JySpace.md),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Wrap(
                spacing: JySpace.sm,
                runSpacing: JySpace.xs,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(
                    moment.authorName,
                    style:
                        (focal && !inSpace ? text.titleLarge : text.titleMedium)
                            ?.copyWith(color: palette.text1),
                  ),
                  if (pending)
                    _MomentPill(
                      key: ValueKey('moments-pending-${moment.id}'),
                      label: '待同步',
                      background: palette.signalSoft,
                      foreground: palette.onSignalSoft,
                    ),
                  if (moment.generated && moment.generatedLabel != null)
                    _MomentPill(
                      key: ValueKey('moments-generated-${moment.id}'),
                      label: moment.generatedLabel!,
                      background: palette.emberSoft,
                      foreground: palette.onEmberSoft,
                    ),
                ],
              ),
              const SizedBox(height: 2),
              Text(
                meta,
                style: text.bodySmall?.copyWith(
                  color: palette.text3,
                  fontFeatures: JyTypography.tabularFigures,
                ),
              ),
            ],
          ),
        ),
        if (inSpace)
          IconButton(
            key: ValueKey('moments-info-${moment.id}'),
            tooltip: '动态详情',
            onPressed: onInfo,
            icon: Icon(
              Icons.info_outline_rounded,
              size: 19,
              color: palette.text2,
            ),
          ),
        if (expanded && canDelete)
          IconButton(
            key: ValueKey('moments-delete-${moment.id}'),
            tooltip: '删除动态',
            onPressed: onDelete,
            icon: Icon(Icons.delete_outline_rounded, color: palette.text3),
          )
        else if (!expanded)
          Padding(
            padding: const EdgeInsets.only(top: JySpace.sm, left: JySpace.xs),
            child: ExcludeSemantics(
              child: Icon(Icons.expand_more, color: palette.text2),
            ),
          ),
      ],
    );
    final Widget body = expanded
        ? _detail(context, text, palette)
        : _preview(context, text, palette);
    if (inSpace) {
      return Material(
        color: palette.slab,
        shape: JyShapes.slab,
        clipBehavior: Clip.antiAlias,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (moment.attachmentId != null) _image(context),
            Padding(
              padding: const EdgeInsets.fromLTRB(
                JySpace.lg,
                JySpace.md,
                JySpace.md,
                JySpace.xs,
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  header,
                  const SizedBox(height: JySpace.sm),
                  body,
                ],
              ),
            ),
          ],
        ),
      );
    }
    final Widget row = Padding(
      padding: EdgeInsets.only(
        top: focal ? JySpace.md : JySpace.lg,
        bottom: JySpace.lg,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          header,
          const SizedBox(height: JySpace.sm),
          body,
        ],
      ),
    );
    if (expanded) return row;
    return Semantics(
      button: true,
      hint: '展开动态',
      child: InkWell(
        borderRadius: BorderRadius.circular(JyRadius.md),
        onTap: onExpand,
        child: row,
      ),
    );
  }

  /// Compact preview of an older entry: two lines plus its real topics, as in
  /// a Telegram channel list. Expanding is the explicit path to the full text
  /// and the write actions.
  Widget _preview(BuildContext context, TextTheme text, JyPalette palette) {
    final attachmentId = moment.attachmentId;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          moment.text,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: text.bodyMedium?.copyWith(color: palette.text1),
        ),
        if (attachmentId != null) ...[
          const SizedBox(height: JySpace.sm),
          _image(context),
        ],
        if (moment.topics.isNotEmpty) ...[
          const SizedBox(height: JySpace.sm),
          _topicChips(text, palette),
        ],
      ],
    );
  }

  /// The full entry: body first, then the actions that need a host receipt,
  /// and the technical line kept quiet at the bottom.
  Widget _detail(BuildContext context, TextTheme text, JyPalette palette) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          moment.text,
          style: text.bodyLarge?.copyWith(color: palette.text1),
        ),
        if (!inSpace && moment.attachmentId != null) ...[
          const SizedBox(height: JySpace.sm),
          _image(context),
        ],
        if (moment.topics.isNotEmpty) ...[
          const SizedBox(height: JySpace.sm),
          _topicChips(text, palette),
        ],
        const SizedBox(height: JySpace.xs),
        Wrap(
          spacing: JySpace.xs,
          runSpacing: JySpace.xs,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            TextButton.icon(
              key: ValueKey('moments-like-${moment.id}'),
              onPressed: canLike ? onLike : null,
              icon: Icon(
                moment.likedByMe
                    ? Icons.favorite_rounded
                    : Icons.favorite_border_rounded,
                size: 18,
                color: moment.likedByMe ? palette.danger : palette.text2,
              ),
              label: Text(
                moment.likedByMe
                    ? '已赞 ${moment.likeCount}'
                    : '赞 ${moment.likeCount}',
              ),
            ),
            TextButton.icon(
              key: ValueKey('moments-comments-${moment.id}'),
              onPressed: canComment ? onComments : null,
              icon: Icon(
                Icons.mode_comment_outlined,
                size: 18,
                color: palette.text2,
              ),
              label: Text('评论 ${moment.commentCount}'),
            ),
            if (!inSpace && !focal)
              TextButton(
                key: ValueKey('moments-collapse-${moment.id}'),
                onPressed: onCollapse,
                child: const Text('收起'),
              ),
          ],
        ),
        if (!inSpace) ...[
          const SizedBox(height: JySpace.xs),
          Text(
            '作者 ID ${moment.authorId} · 序号 ${moment.seq}',
            key: ValueKey('moments-meta-${moment.id}'),
            style: text.bodySmall?.copyWith(
              color: palette.text3,
              fontFeatures: JyTypography.tabularFigures,
            ),
          ),
        ],
      ],
    );
  }

  Widget _image(BuildContext context) {
    final loader = loadAttachment;
    if (loader == null) {
      return Container(
        key: ValueKey('moments-image-box-${moment.id}'),
        height: inSpace ? 200 : 240,
        decoration: BoxDecoration(
          color: JyPalette.of(context).raised,
          borderRadius: BorderRadius.circular(JyRadius.md),
        ),
        child: Center(
          child: Text(moment.generated ? '生成图片需要连接宿主读取。' : '配图需要连接宿主读取。'),
        ),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Ac12GeneratedImage(
          fullBleed: inSpace,
          onOpen: onOpenImage,
          generated: moment.generated,
          semanticLabel: moment.generated ? '宿主生成插画' : '动态配图',
          boxKey: ValueKey('moments-image-box-${moment.id}'),
          loadingKey: ValueKey('moments-image-loading-${moment.id}'),
          imageKey: ValueKey('moments-image-${moment.id}'),
          errorKey: ValueKey('moments-image-error-${moment.id}'),
          identity: '${moment.id}/${moment.attachmentId}',
          load: () => loader(moment.id),
        ),
        if (moment.generated)
          Padding(
            padding: EdgeInsetsDirectional.only(
              start: inSpace ? JySpace.lg : 0,
              top: JySpace.xs,
            ),
            child: Text(
              '宿主生成插画，非真实照片。',
              style: Theme.of(context).textTheme.bodySmall
                  ?.copyWith(color: JyPalette.of(context).text3),
            ),
          ),
      ],
    );
  }

  /// Topics read as plain signal-coloured hashtags inside the entry, like a
  /// Telegram channel post, instead of another row of tinted pills.
  Widget _topicChips(TextTheme text, JyPalette palette) {
    return Wrap(
      spacing: JySpace.md,
      runSpacing: JySpace.xs,
      children: [
        for (final topic in moment.topics)
          Text(
            '#$topic',
            style: text.bodyMedium?.copyWith(color: palette.signal),
          ),
      ],
    );
  }
}

/// A short status or topic pill. It never carries meaning by colour alone: the
/// label says what it is.
class _MomentPill extends StatelessWidget {
  const _MomentPill({
    super.key,
    required this.label,
    required this.background,
    required this.foreground,
  });

  final String label;
  final Color background;
  final Color foreground;

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: ShapeDecoration(color: background, shape: JyShapes.pill),
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: JySpace.sm,
          vertical: JySpace.xs,
        ),
        child: Text(
          label,
          style: Theme.of(context).textTheme.labelMedium
              ?.copyWith(color: foreground),
        ),
      ),
    );
  }
}

enum _PublicationCheck { unavailable, similar, absent }

class _ComposeSheet extends StatefulWidget {
  const _ComposeSheet({
    required this.publisher,
    required this.offline,
    required this.authorId,
    required this.checkPublication,
  });
  final String? authorId;
  final Future<_PublicationCheck> Function(String, MomentVisibility)
  checkPublication;
  final MomentPublisher publisher;

  /// 离线发布只会先写入本机加密队列；文案必须诚实说明稍后自动同步。
  final bool offline;

  @override
  State<_ComposeSheet> createState() => _ComposeSheetState();
}

class _ComposeSheetState extends State<_ComposeSheet> {
  final _text = TextEditingController();
  final _topics = TextEditingController();
  MomentVisibility _visibility = MomentVisibility.friends;
  bool _needsCheck = false;
  bool _similarFound = false;
  String? _error;
  bool _busy = false;

  @override
  void dispose() {
    _text.dispose();
    _topics.dispose();
    super.dispose();
  }

  static List<String>? _parseTopics(String raw) {
    final parts = <String>[];
    final seen = <String>{};
    for (final part in raw.split(RegExp(r'[\s,，、]+'))) {
      final topic = part.trim();
      if (topic.isEmpty) continue;
      if (topic.length > Moment.maxTopicLength || !seen.add(topic)) {
        return null;
      }
      parts.add(topic);
    }
    return parts.length > Moment.maxTopics ? null : parts;
  }

  String? _validate() {
    final text = _text.text;
    if (text.trim().isEmpty) return '请填写动态正文。';
    if (text.length > Moment.maxTextLength) return '正文不能超过 2000 字。';
    if (_parseTopics(_topics.text) == null) {
      return '话题最多 5 个，每个不超过 30 字；用空格或逗号分隔。';
    }
    return null;
  }

  Future<void> _submit() async {
    if (_busy) return;
    if (_similarFound) {
      Navigator.of(context).pop();
      return;
    }
    if (_needsCheck) {
      setState(() => _busy = true);
      final result = await widget.checkPublication(_text.text, _visibility);
      if (!mounted) return;
      setState(() {
        _busy = false;
        _needsCheck = result != _PublicationCheck.absent;
        _similarFound = result == _PublicationCheck.similar;
        _error = switch (result) {
          _PublicationCheck.similar => '时间线中有相同内容，请返回查看，避免重复发布。',
          _PublicationCheck.absent => '最新动态中未找到相同内容。核对后可手动重新发布。',
          _PublicationCheck.unavailable => '暂时无法核对。请联网后重新读取时间线。',
        };
      });
      return;
    }
    final error = _validate();
    if (error != null) {
      setState(() => _error = error);
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final moment = await widget.publisher(
        text: _text.text,
        visibility: _visibility,
        topics: _parseTopics(_topics.text)!,
      );
      if (!mounted) return;
      Navigator.of(context).pop(moment);
    } catch (error) {
      if (!mounted) return;
      final uncertain =
          error is! HostRequestException ||
          error.failure.code == FailureCode.unavailable ||
          error.failure.code == FailureCode.internal;
      setState(() {
        _busy = false;
        _needsCheck = uncertain;
        _error = uncertain ? '发布失败或结果未知。请先核对时间线，避免重复发布。' : '发布失败，宿主未接受这条动态。';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    return Container(
      key: const Key('moments-compose-sheet'),
      padding: EdgeInsets.only(
        left: JySpace.xl,
        right: JySpace.xl,
        top: JySpace.sm,
        bottom: MediaQuery.viewInsetsOf(context).bottom + JySpace.xl,
      ),
      child: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              '发布动态',
              style: text.titleMedium?.copyWith(color: palette.text1),
            ),
            if (widget.authorId case final String authorId)
              Text(
                '以本人身份发布 · $authorId',
                key: const Key('moments-compose-author'),
                style: text.bodySmall?.copyWith(color: palette.text2),
              ),
            const SizedBox(height: JySpace.md),
            TextField(
              key: const Key('moments-compose-text'),
              readOnly: _busy || _needsCheck,
              controller: _text,
              minLines: 3,
              maxLines: 6,
              onChanged: (_) => setState(() {}),
              decoration: const InputDecoration(
                hintText: '说点什么…',
                border: OutlineInputBorder(),
              ),
            ),
            Align(
              alignment: AlignmentDirectional.centerEnd,
              child: Text(
                '${_text.text.length}/2000',
                key: const Key('moments-compose-count'),
                style: text.labelSmall?.copyWith(color: palette.text3),
              ),
            ),
            Text(
              '谁可以看到',
              style: text.labelLarge?.copyWith(color: palette.text2),
            ),
            const SizedBox(height: JySpace.xs),
            Wrap(
              spacing: JySpace.sm,
              children: [
                for (final visibility in MomentVisibility.values)
                  ChoiceChip(
                    key: Key('moments-compose-${visibility.wire}'),
                    label: Text(visibility.label),
                    selected: _visibility == visibility,
                    onSelected: _busy || _needsCheck
                        ? null
                        : (_) => setState(() => _visibility = visibility),
                  ),
              ],
            ),
            const SizedBox(height: JySpace.md),
            TextField(
              key: const Key('moments-compose-topics'),
              readOnly: _busy || _needsCheck,
              controller: _topics,
              decoration: const InputDecoration(
                labelText: '话题（可选）',
                helperText: '最多 5 个，每个不超过 30 字；用空格或逗号分隔。',
                border: OutlineInputBorder(),
              ),
            ),
            if (_error case final String error) ...[
              const SizedBox(height: JySpace.sm),
              Text(
                error,
                key: const Key('moments-compose-error'),
                style: text.bodySmall?.copyWith(color: palette.danger),
              ),
            ],
            const SizedBox(height: JySpace.md),
            FilledButton(
              key: const Key('moments-compose-submit'),
              onPressed: _busy ? null : _submit,
              child: Text(
                _similarFound
                    ? '返回查看'
                    : _needsCheck
                    ? (_busy ? '正在核对…' : '核对时间线')
                    : (_busy ? '正在发布…' : '发布'),
              ),
            ),
            const SizedBox(height: JySpace.xs),
            Text(
              widget.offline
                  ? '离线：发布会先存本机加密缓存，联网后自动同步。'
                  : '发布只在宿主接受后生效；本页不会自动重试失败的发布。',
              style: text.labelSmall?.copyWith(color: palette.text3),
            ),
          ],
        ),
      ),
    );
  }
}

class _CommentsSheet extends StatefulWidget {
  const _CommentsSheet({
    required this.moment,
    required this.loadComments,
    required this.addComment,
    required this.deleteComment,
    required this.myAccountId,
    required this.onCountChanged,
  });

  final Moment moment;
  final MomentCommentsLoader loadComments;
  final MomentCommentSender? addComment;
  final MomentCommentDeleter? deleteComment;
  final String? myAccountId;
  final ValueChanged<int> onCountChanged;

  @override
  State<_CommentsSheet> createState() => _CommentsSheetState();
}

class _CommentsSheetState extends State<_CommentsSheet> {
  Set<String>? _beforeUncertainWrite;

  final _text = TextEditingController();
  List<MomentComment>? _comments;
  bool _loading = false;
  bool _failed = false;
  bool _busy = false;
  String? _notice;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    if (_loading) return;
    setState(() {
      _loading = true;
      _failed = false;
      _notice = null;
    });
    try {
      final comments = await widget.loadComments(widget.moment.id);
      if (!mounted) return;
      setState(() {
        _comments = List<MomentComment>.unmodifiable(comments);
        _loading = false;
      });
      widget.onCountChanged(comments.length);
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _failed = true;
      });
    }
  }

  String _time(MomentComment comment) => comment.createdAt
      .toIso8601String()
      .substring(0, 16)
      .replaceFirst('T', ' ');

  Future<void> _send() async {
    final sender = widget.addComment;
    if (sender == null || _busy || _loading) return;
    final text = _text.text;
    final previousIds = _beforeUncertainWrite;
    if (previousIds != null) {
      await _load();
      if (!mounted) return;
      if (_failed) {
        setState(() => _notice = '暂时无法核对评论，请联网后重试。');
        return;
      }
      final similar =
          _comments?.any(
            (row) =>
                !previousIds.contains(row.id) &&
                row.authorId == widget.myAccountId &&
                row.text.trim() == text.trim(),
          ) ??
          false;
      setState(() {
        _beforeUncertainWrite = null;
        if (similar) _text.clear();
        _notice = similar ? '已读到本人发布的相同评论，请查看列表。' : '未读到相同评论，请核对后再发送。';
      });
      return;
    }
    if (text.trim().isEmpty || text.length > MomentComment.maxTextLength) {
      setState(() => _notice = '评论需为 1–500 字。');
      return;
    }
    setState(() {
      _busy = true;
      _notice = null;
    });
    try {
      final comment = await sender(widget.moment.id, text);
      if (!mounted) return;
      final current = _comments ?? const <MomentComment>[];
      setState(() {
        _busy = false;
        _comments = List<MomentComment>.unmodifiable([
          ...current,
          if (!current.any((row) => row.id == comment.id)) comment,
        ]);
      });
      _text.clear();
      widget.onCountChanged(_comments?.length ?? 0);
    } catch (error) {
      if (!mounted) return;
      final uncertain =
          error is! HostRequestException ||
          error.failure.code == FailureCode.unavailable ||
          error.failure.code == FailureCode.internal;
      setState(() {
        _busy = false;
        if (uncertain) {
          _beforeUncertainWrite =
              _comments?.map((row) => row.id).toSet() ?? <String>{};
        }
        _notice = uncertain ? '评论结果未知，请先核对评论列表。' : '评论发送失败，宿主未接受这条评论。';
      });
    }
  }

  Future<void> _delete(MomentComment comment) async {
    final deleter = widget.deleteComment;
    if (deleter == null || _busy) return;
    final confirmed = await showJyDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        key: const Key('moments-comment-delete-confirmation'),
        title: const Text('删除这条评论？'),
        content: const Text('删除后无法恢复。'),
        actions: [
          TextButton(
            key: const Key('moments-comment-delete-cancel'),
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const Key('moments-comment-delete-confirm'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() {
      _busy = true;
      _notice = null;
    });
    try {
      await deleter(widget.moment.id, comment.id);
      if (!mounted) return;
      final current = _comments ?? const <MomentComment>[];
      setState(() {
        _busy = false;
        _comments = List<MomentComment>.unmodifiable([
          for (final row in current)
            if (row.id != comment.id) row,
        ]);
      });
      widget.onCountChanged(_comments?.length ?? 0);
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _notice = '删除评论失败，评论仍保留。';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    final comments = _comments;
    final myAccountId = widget.myAccountId;
    return Container(
      key: const Key('moments-comments-sheet'),
      padding: EdgeInsets.only(
        left: JySpace.xl,
        right: JySpace.xl,
        top: JySpace.sm,
        bottom: MediaQuery.viewInsetsOf(context).bottom + JySpace.xl,
      ),
      constraints: BoxConstraints(
        maxHeight: MediaQuery.sizeOf(context).height * 0.72,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text('评论', style: text.titleMedium?.copyWith(color: palette.text1)),
          const SizedBox(height: JySpace.sm),
          if (_notice case final String notice)
            Padding(
              padding: const EdgeInsets.only(bottom: JySpace.sm),
              child: JyBanner(message: notice, kind: JyBannerKind.error),
            ),
          Flexible(child: _list(context, comments, myAccountId, text, palette)),
          if (widget.addComment != null) ...[
            const SizedBox(height: JySpace.sm),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    key: const Key('moments-comment-input'),
                    controller: _text,
                    readOnly: _busy || _beforeUncertainWrite != null,
                    decoration: const InputDecoration(
                      hintText: '说点什么…',
                      border: OutlineInputBorder(),
                    ),
                  ),
                ),
                const SizedBox(width: JySpace.sm),
                FilledButton(
                  key: const Key('moments-comment-send'),
                  onPressed: _busy || _loading ? null : _send,
                  child: Text(_beforeUncertainWrite == null ? '发送' : '核对'),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  Widget _list(
    BuildContext context,
    List<MomentComment>? comments,
    String? myAccountId,
    TextTheme text,
    JyPalette palette,
  ) {
    if (_loading && comments == null) {
      return const Padding(
        key: ValueKey('moments-comments-loading'),
        padding: EdgeInsets.all(JySpace.xl),
        child: Center(child: JyBusyIndicator(label: '正在读取评论')),
      );
    }
    if (_failed && comments == null) {
      return Padding(
        key: const ValueKey('moments-comments-failed'),
        padding: const EdgeInsets.all(JySpace.lg),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              '评论读取失败；不会自动重试。',
              key: const Key('moments-comments-error'),
              style: text.bodyMedium?.copyWith(color: palette.text2),
            ),
            const SizedBox(height: JySpace.sm),
            TextButton(
              key: const Key('moments-comments-retry'),
              onPressed: _loading ? null : _load,
              child: const Text('手动重试'),
            ),
          ],
        ),
      );
    }
    final rows = comments ?? const <MomentComment>[];
    if (rows.isEmpty) {
      return Padding(
        padding: const EdgeInsets.all(JySpace.xl),
        child: Center(
          child: Text(
            '还没有评论。',
            key: const Key('moments-comments-empty'),
            style: text.bodyMedium?.copyWith(color: palette.text3),
          ),
        ),
      );
    }
    return ListView.separated(
      shrinkWrap: true,
      itemCount: rows.length,
      separatorBuilder: (_, _) => Divider(color: palette.hairline),
      itemBuilder: (context, index) {
        final comment = rows[index];
        final mine = myAccountId != null && comment.authorId == myAccountId;
        return ListTile(
          key: ValueKey('moments-comment-${comment.id}'),
          contentPadding: EdgeInsets.zero,
          minTileHeight: JySpace.rowMinHeight,
          title: Text(
            comment.authorName,
            style: text.labelLarge?.copyWith(color: palette.text2),
          ),
          subtitle: Text(
            comment.text,
            style: text.bodyMedium?.copyWith(color: palette.text1),
          ),
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                _time(comment),
                style: text.labelSmall?.copyWith(
                  color: palette.text3,
                  fontFeatures: JyTypography.tabularFigures,
                ),
              ),
              if (mine && widget.deleteComment != null)
                IconButton(
                  key: ValueKey('moments-comment-delete-${comment.id}'),
                  tooltip: '删除评论',
                  onPressed: _busy ? null : () => _delete(comment),
                  icon: Icon(
                    Icons.delete_outline_rounded,
                    size: 18,
                    color: palette.text3,
                  ),
                ),
            ],
          ),
        );
      },
    );
  }
}
