import 'dart:async';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/status_panel.dart';
import '../../net/host_connection.dart';
import '../../net/moments_api.dart';
import '../../ui/ui.dart';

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

enum _LoadFailure { denied, unavailable, malformed, failed }

class _MomentsScreenState extends State<MomentsScreen> {
  static const int _pageSize = 20;

  List<Moment>? _moments;
  bool _loading = false;
  bool _submitted = false;
  _LoadFailure? _failure;
  bool _hasMore = false;
  int? _nextAfterSeq;
  String? _notice;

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
      FailureCode.rateLimited ||
      FailureCode.internal => _LoadFailure.unavailable,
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

  Future<void> _load({MomentsFeedLoader? loader, int? afterSeq}) async {
    final load = loader ?? widget.loadFeed;
    if (load == null || _loading || !_sessionMatches) return;
    setState(() {
      _loading = true;
      _failure = null;
      _notice = null;
      if (afterSeq == null) {
        _moments = null;
        _submitted = false;
      }
    });
    try {
      final feed = await load(limit: _pageSize, afterSeq: afterSeq);
      if (!mounted || !_sessionMatches) return;
      setState(() {
        _moments = afterSeq == null
            ? List<Moment>.unmodifiable(feed.moments)
            : List<Moment>.unmodifiable([...?_moments, ...feed.moments]);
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
        _submitted = true;
      });
    }
  }

  Future<void> _toggleLike(Moment moment) async {
    final toggle = moment.likedByMe ? widget.unlike : widget.like;
    if (toggle == null || _likeBusy.contains(moment.id)) return;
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
    if (widget.loadComments == null) return;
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

  Future<void> _openCompose() async {
    final publisher = widget.publish;
    if (publisher == null) return;
    final moment = await showJySheet<Moment>(
      context: context,
      isScrollControlled: true,
      builder: (_) => JySessionDismiss(
        changes: _sessionChanges,
        active: () => _sessionMatches,
        child: _ComposeSheet(
          publisher: publisher,
          offline: widget.offline,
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
    });
  }

  Future<void> _deleteMoment(Moment moment) async {
    final deleter = widget.deleteMoment;
    if (deleter == null) return;
    final confirmed = await showJyDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        key: const Key('moments-delete-confirmation'),
        title: const Text('删除这条动态？'),
        content: const Text('删除后正文、话题、点赞和评论都会从宿主删除，无法恢复。'),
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
      });
    } catch (_) {
      _setNotice('删除失败，动态仍保留。');
    }
  }

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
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
    final bound = widget.loadFeed != null;
    return Scaffold(
      body: SafeArea(
        child: Padding(
          padding: EdgeInsets.symmetric(
            horizontal: MediaQuery.sizeOf(context).width < 720
                ? JySpace.pageNarrow
                : JySpace.pageWide,
          ),
          child: Column(
            children: [
              if (_syncBannerMessage case final String message)
                Padding(
                  padding: const EdgeInsets.only(top: JySpace.xs),
                  child: JyBanner(
                    key: const Key('moments-offline-banner'),
                    message: message,
                    kind: widget.failedCount > 0
                        ? JyBannerKind.error
                        : JyBannerKind.info,
                  ),
                ),
              Padding(
                padding: const EdgeInsets.symmetric(vertical: JySpace.sm),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        _loading
                            ? '正在读取宿主动态…'
                            : widget.offline
                            ? '离线：只展示本机加密缓存的本人动态；点赞与评论需联网。'
                            : '只读展示宿主返回的当前可见动态；发布、点赞与评论需宿主回执。',
                        style: text.bodySmall?.copyWith(color: palette.text3),
                      ),
                    ),
                    IconButton(
                      key: const Key('moments-refresh'),
                      tooltip: '刷新动态',
                      onPressed: _loading || !bound ? null : () => _load(),
                      icon: const Icon(Icons.refresh_rounded),
                    ),
                    if (widget.publish != null)
                      Padding(
                        padding: const EdgeInsets.only(left: JySpace.xs),
                        child: FilledButton.tonalIcon(
                          key: const Key('moments-open-compose'),
                          onPressed: _openCompose,
                          icon: const Icon(Icons.edit_outlined, size: 18),
                          label: const Text('发布'),
                        ),
                      ),
                  ],
                ),
              ),
              if (_notice case final String notice)
                Padding(
                  padding: const EdgeInsets.only(bottom: JySpace.sm),
                  child: JyBanner(
                    message: notice,
                    kind: notice.contains('失败')
                        ? JyBannerKind.error
                        : JyBannerKind.success,
                    onClose: () => setState(() => _notice = null),
                  ),
                ),
              Expanded(child: _body(context, bound)),
            ],
          ),
        ),
      ),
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
    if (failure != null) {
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
            title: switch (failure) {
              _LoadFailure.denied => '未认证或无权限',
              _LoadFailure.unavailable => '暂时无法读取动态',
              _LoadFailure.malformed => '动态响应无效或过大',
              _LoadFailure.failed => '读取失败或结果未知',
            },
            detail: switch (failure) {
              _LoadFailure.denied => '登录状态或账号权限已变化；请返回后重新打开动态。',
              _LoadFailure.unavailable => '宿主暂不可用；不会自动重试。',
              _LoadFailure.malformed => '未显示任何条目，避免把无效数据当真。',
              _LoadFailure.failed => '请稍后手动重试；不会自动重试。',
            },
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
                : (widget.publish == null
                      ? '当前没有可见动态。'
                      : '发布第一条动态，或等待好友分享。'),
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
    return RefreshIndicator(
      onRefresh: () => _load(),
      child: ListView.builder(
        key: const Key('moments-feed'),
        padding: const EdgeInsets.only(bottom: JySpace.xl),
        itemCount: moments.length + (_hasMore ? 1 : 0),
        itemBuilder: (context, index) {
          if (index >= moments.length) {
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
          final moment = moments[index];
          return Padding(
            padding: const EdgeInsets.only(bottom: JySpace.md),
            child: JyEntrance(
              index: index,
              child: _MomentCard(
                moment: moment,
                mine:
                    widget.myAccountId != null &&
                    moment.authorId == widget.myAccountId,
                pending: widget.isPending?.call(moment.id) ?? false,
                canLike:
                    !widget.offline &&
                    (widget.like != null || widget.unlike != null),
                canComment: !widget.offline && widget.loadComments != null,
                canDelete:
                    widget.deleteMoment != null &&
                    moment.authorId == widget.myAccountId,
                onLike: () => _toggleLike(moment),
                onComments: () => _openComments(moment),
                onDelete: () => _deleteMoment(moment),
              ),
            ),
          );
        },
      ),
    );
  }
}

class _MomentCard extends StatelessWidget {
  const _MomentCard({
    required this.moment,
    required this.mine,
    required this.pending,
    required this.canLike,
    required this.canComment,
    required this.canDelete,
    required this.onLike,
    required this.onComments,
    required this.onDelete,
  });

  final Moment moment;
  final bool mine;

  /// 本地未同步（离线发布/删除尚未被宿主确认）。
  final bool pending;
  final bool canLike;
  final bool canComment;
  final bool canDelete;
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
    final time = '${_time(moment)} UTC';
    return Container(
      key: ValueKey('moment-${moment.id}'),
      child: JySlab(
        padding: const EdgeInsets.all(JySpace.lg),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                JyAvatar(label: moment.authorName, size: 36),
                const SizedBox(width: JySpace.md),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        moment.authorName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: text.titleMedium?.copyWith(color: palette.text1),
                      ),
                      Text(
                        '$time · ${moment.visibility.label}${mine ? ' · 我发布的' : ''}',
                        style: text.labelSmall?.copyWith(
                          color: palette.text3,
                          fontFeatures: JyTypography.tabularFigures,
                        ),
                      ),
                    ],
                  ),
                ),
                if (pending)
                  Padding(
                    padding: const EdgeInsets.only(left: JySpace.xs),
                    child: DecoratedBox(
                      key: ValueKey('moments-pending-${moment.id}'),
                      decoration: ShapeDecoration(
                        color: palette.signalSoft,
                        shape: JyShapes.pill,
                      ),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: JySpace.sm,
                          vertical: 2,
                        ),
                        child: Text(
                          '待同步',
                          style: text.labelSmall?.copyWith(
                            color: palette.onSignalSoft,
                          ),
                        ),
                      ),
                    ),
                  ),
                if (canDelete)
                  IconButton(
                    key: ValueKey('moments-delete-${moment.id}'),
                    tooltip: '删除动态',
                    onPressed: onDelete,
                    icon: Icon(
                      Icons.delete_outline_rounded,
                      color: palette.text3,
                    ),
                  ),
              ],
            ),
            const SizedBox(height: JySpace.md),
            Text(
              moment.text,
              style: text.bodyLarge?.copyWith(color: palette.text1),
            ),
            if (moment.topics.isNotEmpty) ...[
              const SizedBox(height: JySpace.sm),
              Wrap(
                spacing: JySpace.sm,
                runSpacing: JySpace.xs,
                children: [
                  for (final topic in moment.topics)
                    DecoratedBox(
                      decoration: ShapeDecoration(
                        color: palette.signalSoft,
                        shape: JyShapes.pill,
                      ),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: JySpace.md,
                          vertical: JySpace.xs,
                        ),
                        child: Text(
                          '#$topic',
                          style: text.labelMedium?.copyWith(
                            color: palette.onSignalSoft,
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ],
            const SizedBox(height: JySpace.sm),
            Row(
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
                const SizedBox(width: JySpace.xs),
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
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _ComposeSheet extends StatefulWidget {
  const _ComposeSheet({required this.publisher, required this.offline});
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
    } on HostRequestException {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = '发布失败，未创建动态。';
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = '发布失败，未创建动态。';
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
            const SizedBox(height: JySpace.md),
            TextField(
              key: const Key('moments-compose-text'),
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
                    onSelected: _busy
                        ? null
                        : (_) => setState(() => _visibility = visibility),
                  ),
              ],
            ),
            const SizedBox(height: JySpace.md),
            TextField(
              key: const Key('moments-compose-topics'),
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
              child: Text(_busy ? '正在发布…' : '发布'),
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
    if (sender == null || _busy) return;
    final text = _text.text;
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
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _notice = '评论发送失败，未提交。';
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
                    decoration: const InputDecoration(
                      hintText: '说点什么…',
                      border: OutlineInputBorder(),
                    ),
                  ),
                ),
                const SizedBox(width: JySpace.sm),
                FilledButton(
                  key: const Key('moments-comment-send'),
                  onPressed: _busy ? null : _send,
                  child: const Text('发送'),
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
