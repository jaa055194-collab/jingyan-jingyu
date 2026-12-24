import 'dart:async';

import 'package:jingyu_core/jingyu_core.dart' show FailureCode;
import 'package:material_ui/material_ui.dart';

import '../../app/shell_view_model.dart';
import '../../net/host_connection.dart' show HostReadCancellation;
import '../../net/scheduled_messages_api.dart';
import '../../net/scheduled_messages_scope.dart';
import '../../ui/ui.dart';

/// The group-only scheduling surface. It acts on the exact captured
/// conversation scope and never reads or rewrites the chat composer draft.
Future<void> openScheduledMessages(
  BuildContext context, {
  required ShellViewModel model,
  required String conversationId,
  required ScheduledMessagesScope scope,
}) {
  if (!scope.isCurrent() || !scope.canContactHost()) return Future.value();
  return Navigator.of(context).push<void>(
    MaterialPageRoute<void>(
      builder: (_) => ScheduledMessagesScreen(
        model: model,
        scope: scope,
        conversationId: conversationId,
      ),
    ),
  );
}

/// R3/M3: two first-level pages — 待发送 / 历史. Each status keeps its own
/// list, cursor, loading and error state; history filters by terminal status.
enum _PageTab { pending, history }

enum _CancelUncertainty { checking, stillPending, unverified }

class _SchedulePageState {
  List<ScheduledMessage> items = const [];
  bool loaded = false;
  bool loading = false;
  bool loadingMore = false;
  bool failed = false;
  String? problem;
  bool hasMore = false;
  String? nextCursor;
  bool legacy = false;
  String? loadMoreError;
}

class ScheduledMessagesScreen extends StatefulWidget {
  const ScheduledMessagesScreen({
    super.key,
    required this.model,
    required this.scope,
    required this.conversationId,
  });
  final ShellViewModel model;
  final ScheduledMessagesScope scope;
  final String conversationId;

  @override
  State<ScheduledMessagesScreen> createState() =>
      _ScheduledMessagesScreenState();
}

class _ScheduledMessagesScreenState extends State<ScheduledMessagesScreen> {
  static const _legacyNotice = '当前宿主仅支持查看最近 50 条定时消息记录。更早的待发送消息可能未显示，请升级宿主后查看。';

  final _text = TextEditingController();
  final _date = TextEditingController();
  final _time = TextEditingController();
  late final _api = ScheduledMessagesApi(widget.scope.transport);

  /// One independent pager per status (pending / delivered / cancelled /
  /// expired). Switching tabs/filters keeps loaded rows and cursors.
  final Map<ScheduleStatus, _SchedulePageState> _pages = {
    for (final status in ScheduleStatus.values) status: _SchedulePageState(),
  };

  /// Old-host unfiltered snapshot (newest 50, no status filter, no cursor).
  final _legacyPage = _SchedulePageState()..legacy = true;
  bool _legacyHost = false;
  _PageTab _tab = _PageTab.pending;
  ScheduleStatus _historyStatus = ScheduleStatus.delivered;

  /// Bumped whenever in-flight page requests must be discarded (tab/filter
  /// switch, cancel confirmation, terminal readback, refresh).
  int _pageEpoch = 0;
  HostReadCancellation? _read;

  bool _creating = false;
  bool _cancelling = false;
  bool _checking = false;
  String? _unknownCancelId;
  _CancelUncertainty? _cancelUncertainty;
  bool _unknownCreate = false;

  String? _notice;
  String _noticeKey = 'schedule-notice';
  bool _noticeError = false;

  ({String text, DateTime at})? _review;
  String? _choiceError;
  bool _composing = false;
  bool _retired = false;

  bool get _current =>
      mounted &&
      !_retired &&
      widget.model.authenticated &&
      !widget.model.locked &&
      widget.model.selectedConversationId == widget.conversationId &&
      widget.scope.isCurrent() &&
      widget.scope.canContactHost();

  bool get _busyForWrite =>
      _visiblePage.loading || _creating || _cancelling || _checking;

  bool get _tabsEnabled => _current && !_creating && !_cancelling && !_checking;

  bool get _canRefresh =>
      _current &&
      !_creating &&
      !_cancelling &&
      !_checking &&
      !_visiblePage.loading &&
      !_visiblePage.loadingMore;

  ScheduleStatus get _visibleStatus =>
      _tab == _PageTab.pending ? ScheduleStatus.pending : _historyStatus;

  _SchedulePageState get _visiblePage =>
      _legacyHost ? _legacyPage : _pages[_visibleStatus]!;

  List<ScheduledMessage> get _visibleItems {
    final page = _visiblePage;
    if (!_legacyHost) return page.items;
    final status = _visibleStatus;
    return [
      for (final row in page.items)
        if (row.status == status) row,
    ];
  }

  static String _historyLabel(ScheduleStatus status) => switch (status) {
    ScheduleStatus.delivered => '已发送',
    ScheduleStatus.cancelled => '已取消/未发送',
    ScheduleStatus.expired => '已过期',
    ScheduleStatus.pending => '待发送',
  };

  @override
  void initState() {
    super.initState();
    widget.model.addListener(_onModelChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_ensureVisibleLoaded());
    });
  }

  @override
  void dispose() {
    widget.model.removeListener(_onModelChanged);
    _read?.cancel();
    _text.dispose();
    _date.dispose();
    _time.dispose();
    super.dispose();
  }

  void _onModelChanged() {
    if (mounted) setState(() {});
  }

  bool get _draftValid {
    final text = _text.text.trim();
    return text.isNotEmpty &&
        _text.text.length <= 8000 &&
        _instant(_date.text.trim(), _time.text.trim()) != null;
  }

  bool _sameScope(ScheduledMessagesScope scope) => widget.scope == scope;

  /// Discards any in-flight page request and clears its transient busy flags.
  /// Loaded rows, cursors and errors stay on each page for when the user
  /// returns to it.
  void _retirePageRequests() {
    _pageEpoch++;
    _read = null;
    for (final page in [..._pages.values, _legacyPage]) {
      page.loading = false;
      page.loadingMore = false;
    }
  }

  Future<void> _ensureVisibleLoaded() async {
    if (!_current) return;
    final page = _visiblePage;
    if (page.loaded || page.loading) return;
    await _reloadVisible();
  }

  /// Loads (or refreshes) the first page of the currently visible status.
  Future<void> _reloadVisible() async {
    if (!_current || _creating || _cancelling || _checking) return;
    final page = _visiblePage;
    if (page.loading) return;
    final scope = widget.scope;
    final token = HostReadCancellation();
    final epoch = ++_pageEpoch;
    final tab = _tab;
    final status = _visibleStatus;
    final legacyMode = _legacyHost;
    setState(() {
      _read = token;
      page.loading = true;
      page.loadingMore = false;
      page.failed = false;
      page.problem = null;
      page.loadMoreError = null;
      page.items = const [];
      page.hasMore = false;
      page.nextCursor = null;
      page.loaded = false;
    });
    final result = legacyMode
        ? await _api.read(widget.conversationId)
        : await _api.read(
            widget.conversationId,
            status: status,
            limit: ScheduledMessagesApi.pageSize,
          );
    if (!mounted || !identical(_read, token) || epoch != _pageEpoch) return;
    setState(() {
      _read = null;
      page.loading = false;
      if (!_current || !_sameScope(scope) || _tab != tab) return;
      if (result is ScheduleLoaded) {
        if (legacyMode || result.legacy) {
          // Old host: one unfiltered snapshot, filtered locally by tab/status.
          _legacyHost = true;
          _legacyPage
            ..items = result.items
            ..hasMore = result.hasMore
            ..nextCursor = null
            ..legacy = true
            ..loaded = true
            ..failed = false
            ..problem = null
            ..loadMoreError = null;
          if (!identical(page, _legacyPage)) page.loaded = false;
        } else {
          page
            ..items = result.items
            ..hasMore = result.hasMore
            ..nextCursor = result.nextCursor
            ..legacy = false
            ..loaded = true
            ..failed = false
            ..problem = null
            ..loadMoreError = null;
        }
      } else {
        final failure = result as ScheduleFailure;
        page.failed = true;
        page.loaded = false;
        page.problem = failure.problem == ScheduleProblem.refused
            ? '宿主未提供此群的定时消息，或当前无权访问。'
            : '无法验证定时消息；不会显示为已取消或已创建。';
      }
    });
  }

  /// Continues the current status page from its own cursor.
  Future<void> _loadMore() async {
    if (!_current || _legacyHost) return;
    final page = _visiblePage;
    final cursor = page.nextCursor;
    final status = _visibleStatus;
    if (!page.loaded ||
        !page.hasMore ||
        cursor == null ||
        page.loadingMore ||
        page.loading ||
        _creating ||
        _cancelling ||
        _checking) {
      return;
    }
    final scope = widget.scope;
    final token = HostReadCancellation();
    final epoch = _pageEpoch;
    setState(() {
      _read = token;
      page.loadingMore = true;
      page.loadMoreError = null;
    });
    final result = await _api.read(
      widget.conversationId,
      status: status,
      cursor: cursor,
      limit: ScheduledMessagesApi.pageSize,
    );
    if (!mounted || !identical(_read, token) || epoch != _pageEpoch) return;
    setState(() {
      _read = null;
      page.loadingMore = false;
      if (!_current || !_sameScope(scope)) return;
      if (result is ScheduleLoaded && !result.legacy) {
        final known = page.items.map((item) => item.id).toSet();
        final duplicate = result.items.any((item) => known.contains(item.id));
        final repeated = result.hasMore && result.nextCursor == cursor;
        if (duplicate || repeated) {
          page.loadMoreError = '加载异常：宿主返回了重复的续页内容，已保留已加载记录。';
          return;
        }
        page
          ..items = [...page.items, ...result.items]
          ..hasMore = result.hasMore
          ..nextCursor = result.nextCursor
          ..loadMoreError = null;
      } else if (result is ScheduleLoaded) {
        page.loadMoreError = '加载异常：宿主未返回可分页的新版结果，已保留已加载记录。';
      } else {
        page.loadMoreError = '加载更多失败，已保留已加载记录；可重试。';
      }
    });
  }

  void _selectTab(_PageTab tab) {
    if (!_current || _tab == tab) return;
    setState(() {
      _retirePageRequests();
      _tab = tab;
    });
    if (!_legacyHost) unawaited(_ensureVisibleLoaded());
  }

  void _selectHistoryStatus(ScheduleStatus status) {
    if (!_current || _tab != _PageTab.history || _historyStatus == status) {
      return;
    }
    setState(() {
      _retirePageRequests();
      _historyStatus = status;
    });
    if (!_legacyHost) unawaited(_ensureVisibleLoaded());
  }

  static int? _minute(String raw) {
    final match = RegExp(r'^(\d{2}):(\d{2})$').firstMatch(raw);
    if (match == null) return null;
    final hour = int.parse(match[1]!);
    final minute = int.parse(match[2]!);
    return hour < 24 && minute < 60 ? hour * 60 + minute : null;
  }

  /// Strict local date components + exact round-trip. This rejects values Dart
  /// would otherwise normalize (for example a DST-gap wall time), and never
  /// derives a timezone from the device or claims local recurrence.
  static DateTime? _instant(String date, String time) {
    final d = RegExp(r'^(\d{4})-(\d{2})-(\d{2})$').firstMatch(date);
    final minute = _minute(time);
    if (d == null || minute == null) return null;
    final year = int.parse(d[1]!);
    final month = int.parse(d[2]!);
    final day = int.parse(d[3]!);
    if (year < 1970 || year > 9998) return null;
    final local = DateTime(year, month, day, minute ~/ 60, minute % 60);
    if (local.year != year ||
        local.month != month ||
        local.day != day ||
        local.hour != minute ~/ 60 ||
        local.minute != minute % 60) {
      return null;
    }
    final instant = local.toUtc();
    if (!instant.isAfter(DateTime.now().toUtc())) return null;
    return instant;
  }

  String _formatLocal(DateTime at) {
    final local = at.toLocal();
    String two(int n) => n.toString().padLeft(2, '0');
    final offset = local.timeZoneOffset;
    final sign = offset.isNegative ? '-' : '+';
    final absolute = offset.abs();
    return '${local.year.toString().padLeft(4, '0')}-${two(local.month)}-${two(local.day)} '
        '${two(local.hour)}:${two(local.minute)} '
        '(UTC$sign${two(absolute.inHours)}:${two(absolute.inMinutes % 60)})';
  }

  ({String text, DateTime at})? _parseDraft() {
    final text = _text.text.trim();
    final at = _instant(_date.text.trim(), _time.text.trim());
    if (text.isEmpty) {
      _choiceError = '请输入要发送的普通文字。';
      return null;
    }
    if (_text.text.length > 8000) {
      _choiceError = '文字过长，请缩短后再安排。';
      return null;
    }
    if (at == null) {
      _choiceError = '请输入实际存在且晚于当前时刻的日期和时间（YYYY-MM-DD、HH:MM）。';
      return null;
    }
    _choiceError = null;
    return (text: text, at: at);
  }

  void _reviewDraft() {
    if (!_current || _busyForWrite) return;
    final draft = _parseDraft();
    if (draft == null) {
      setState(() {});
      return;
    }
    setState(() {
      _review = draft;
      _notice = null;
      _noticeError = false;
      _choiceError = null;
    });
  }

  void _setNotice(String key, String text, {required bool error}) {
    _noticeKey = key;
    _notice = text;
    _noticeError = error;
  }

  Future<void> _create() async {
    final draft = _review;
    if (!_current || _busyForWrite || draft == null) return;
    final scope = widget.scope;
    setState(() {
      _creating = true;
      _notice = null;
      _noticeKey = 'schedule-notice';
      _noticeError = false;
      _unknownCreate = false;
    });
    final result = await _api.create(
      widget.conversationId,
      text: draft.text,
      at: draft.at,
    );
    if (!mounted) return;
    var reload = false;
    setState(() {
      _creating = false;
      if (!_current || !_sameScope(scope)) return;
      _review = null;
      if (result is ScheduleCreated &&
          result.item.at == draft.at &&
          result.item.conversationId == widget.conversationId) {
        _unknownCreate = false;
        _noticeKey = 'schedule-created';
        _notice = '宿主已确认创建，状态为待发送（ID：${result.item.id}）。';
        _noticeError = false;
        _text.clear();
        _date.clear();
        _time.clear();
        _composing = false;
        // Re-read the pending page from the host so ordering, cursor and
        // hasMore stay authoritative after a new row is inserted.
        _retirePageRequests();
        _tab = _PageTab.pending;
        reload = true;
      } else if (result is ScheduleFailure &&
          result.problem == ScheduleProblem.unknown) {
        _unknownCreate = true;
        _noticeKey = 'schedule-create-unknown';
        _notice = '提交结果未知，可能已创建。宿主没有返回可核对 ID；不会重试，也不能凭列表猜测。';
        _noticeError = true;
      } else if (result is ScheduleFailure &&
          result.problem == ScheduleProblem.refused) {
        _noticeKey = 'schedule-notice';
        _notice = '宿主拒绝创建。请确认当前群聊发送权限，未确认创建。';
        _noticeError = true;
      } else {
        _noticeKey = 'schedule-notice';
        _notice = '无法确认创建。请刷新已知状态后再操作，不会自动重试。';
        _noticeError = true;
      }
    });
    if (reload && _current) await _reloadVisible();
  }

  void _chooseCancel(ScheduledMessage item) {
    if (!_current ||
        _busyForWrite ||
        _unknownCancelId != null ||
        item.status != ScheduleStatus.pending) {
      return;
    }
    showDialog<void>(
      context: context,
      builder: (dialog) => AlertDialog(
        key: const Key('schedule-cancel-dialog'),
        title: const Text('取消这条定时消息？'),
        content: const Text('仅取消本人待发送的消息。宿主确认前不会从列表移除。'),
        actions: [
          TextButton(
            key: const Key('schedule-cancel-dismiss'),
            onPressed: () => Navigator.pop(dialog),
            child: const Text('保留'),
          ),
          FilledButton(
            key: const Key('schedule-confirm-cancel'),
            onPressed: () {
              Navigator.pop(dialog);
              unawaited(_cancel(item));
            },
            child: const Text('确认取消'),
          ),
        ],
      ),
    );
  }

  /// Updates local caches after an item is known to be terminal. Returns true
  /// when the currently displayed history page was invalidated and must be
  /// reloaded from the host.
  bool _applyTerminalLocal(
    String id,
    ScheduleStatus status, {
    ScheduledMessage? replacement,
  }) {
    _retirePageRequests();
    final pendingPage = _pages[ScheduleStatus.pending]!;
    if (pendingPage.items.any((row) => row.id == id)) {
      pendingPage.items = [
        for (final row in pendingPage.items)
          if (row.id != id) row,
      ];
    }
    if (_legacyHost && _legacyPage.items.any((row) => row.id == id)) {
      _legacyPage.items = [
        for (final row in _legacyPage.items)
          if (row.id == id)
            replacement ??
                ScheduledMessage(
                  id: row.id,
                  conversationId: row.conversationId,
                  at: row.at,
                  status: status,
                )
          else
            row,
      ];
      return false;
    }
    if (!_legacyHost) {
      final target = _pages[status]!;
      final showingTarget =
          _tab == _PageTab.history && _historyStatus == status;
      target
        ..loaded = false
        ..items = const []
        ..hasMore = false
        ..nextCursor = null
        ..failed = false
        ..problem = null
        ..loadMoreError = null
        ..loading = false
        ..loadingMore = false;
      return showingTarget;
    }
    return false;
  }

  bool _applyKnownPending(ScheduledMessage known) {
    var changed = false;
    final pendingPage = _pages[ScheduleStatus.pending]!;
    if (pendingPage.items.any((row) => row.id == known.id)) {
      pendingPage.items = [
        for (final row in pendingPage.items)
          if (row.id == known.id) known else row,
      ];
      changed = true;
    }
    if (_legacyHost && _legacyPage.items.any((row) => row.id == known.id)) {
      _legacyPage.items = [
        for (final row in _legacyPage.items)
          if (row.id == known.id) known else row,
      ];
      changed = true;
    }
    return changed;
  }

  Future<void> _cancel(ScheduledMessage item) async {
    if (!_current ||
        _busyForWrite ||
        !_sameScope(widget.scope) ||
        item.status != ScheduleStatus.pending ||
        _unknownCancelId != null) {
      return;
    }
    final scope = widget.scope;
    setState(() {
      _cancelling = true;
      _notice = null;
      _noticeKey = 'schedule-notice';
      _noticeError = false;
    });
    final result = await _api.cancel(widget.conversationId, item: item);
    if (!mounted) return;
    if (!_current || !_sameScope(scope)) {
      setState(() {
        _cancelling = false;
      });
      return;
    }
    if (result is ScheduleCancelled) {
      var reload = false;
      setState(() {
        _cancelling = false;
        reload = _applyTerminalLocal(item.id, ScheduleStatus.cancelled);
        _setNotice('schedule-cancelled', '宿主已确认取消。', error: false);
      });
      if (reload) unawaited(_reloadVisible());
      return;
    }
    if (result is ScheduleFailure) {
      final code = result.code;
      if (result.problem == ScheduleProblem.refused &&
          (code == FailureCode.invalidArgument ||
              code == FailureCode.conflict)) {
        // 400 state conflict / 409: the row may have been delivered (or
        // otherwise changed) before this cancel reached the host. Read the
        // exact ID once and present the actual state.
        setState(() {
          _cancelling = false;
        });
        await _checkKnown(item.id, fromConflict: true);
        return;
      }
      if (result.problem == ScheduleProblem.refused) {
        setState(() {
          _cancelling = false;
          _setNotice('schedule-notice', switch (code) {
            FailureCode.unauthenticated => '登录状态已变化，取消未确认；请重新登录后再试。',
            FailureCode.forbidden => '无权取消该定时消息（仅发送者可取消）；列表未改动。',
            FailureCode.notFound => '该定时消息已不存在或不可见；请刷新列表。',
            _ => '宿主拒绝取消；列表未改动。',
          }, error: true);
        });
        return;
      }
      // Timeout, offline or an abnormal receipt: the write may or may not have
      // applied. Never retry the DELETE; read the exact ID once to verify.
      setState(() {
        _cancelling = false;
        _unknownCancelId = item.id;
        _cancelUncertainty = _CancelUncertainty.checking;
      });
      await _checkKnown(item.id);
      return;
    }
    setState(() {
      _cancelling = false;
      _setNotice('schedule-notice', '无法确认取消结果；列表未改动。', error: true);
    });
  }

  /// Single-ID readback on its own channel. It never pages and never retries
  /// the cancel write.
  Future<void> _checkKnown(String id, {bool fromConflict = false}) async {
    if (!_current || _checking || _creating || _cancelling) return;
    final scope = widget.scope;
    setState(() {
      _checking = true;
      _noticeKey = 'schedule-cancel-unknown';
      _notice = '正在核对发送状态…';
      _noticeError = false;
      if (_unknownCancelId == id) {
        _cancelUncertainty = _CancelUncertainty.checking;
      }
    });
    final result = await _api.read(widget.conversationId, knownId: id);
    if (!mounted) return;
    if (!_current || !_sameScope(scope)) {
      setState(() {
        _checking = false;
      });
      return;
    }
    if (result is ScheduleLoaded && result.items.length == 1) {
      final known = result.items.single;
      var reload = false;
      setState(() {
        _checking = false;
        if (known.status == ScheduleStatus.pending) {
          _applyKnownPending(known);
          if (fromConflict) {
            // 回读仍为 pending 时按定稿统一显示「取消结果待确认」，并说明宿主
            // 拒绝了本次取消请求；该行仍可再次发起取消。
            _setNotice(
              'schedule-notice',
              '当前仍为待发送，取消结果待确认：宿主拒绝了本次取消请求。',
              error: true,
            );
          } else {
            _unknownCancelId = id;
            _cancelUncertainty = _CancelUncertainty.stillPending;
            _setNotice(
              'schedule-cancel-unknown',
              '当前仍为待发送，取消结果待确认；不会自动重试取消，可继续核对。',
              error: true,
            );
          }
        } else {
          reload = _applyTerminalLocal(id, known.status, replacement: known);
          if (_unknownCancelId == id) {
            _unknownCancelId = null;
            _cancelUncertainty = null;
          }
          _setNotice('schedule-cancel-terminal', switch (known.status) {
            ScheduleStatus.delivered =>
              fromConflict
                  ? '已经发出：取消未生效，宿主显示该定时消息已发送。'
                  : '已经发出：宿主显示该定时消息已发送（原取消回执未确认，已按 ID 核对）。',
            ScheduleStatus.cancelled =>
              fromConflict
                  ? '已核对：该定时消息当前为已取消/未发送。'
                  : '已核对：该定时消息当前为已取消/未发送（原取消回执未确认）。',
            ScheduleStatus.expired => '已核对：该定时消息已过期，不会发送。',
            ScheduleStatus.pending => '当前仍为待发送。',
          }, error: false);
        }
      });
      if (reload) unawaited(_reloadVisible());
      return;
    }
    setState(() {
      _checking = false;
      if (fromConflict) {
        _setNotice(
          'schedule-notice',
          '宿主拒绝取消；暂时无法读取该记录的最新状态。列表未改动。',
          error: true,
        );
      } else {
        _unknownCancelId = id;
        _cancelUncertainty = _CancelUncertainty.unverified;
        _setNotice(
          'schedule-cancel-unknown',
          '正在核对发送状态：暂时无法确认取消结果；不会自动重试取消，可重新查询。',
          error: true,
        );
      }
    });
  }

  Future<void> _refreshKnown() async {
    final id = _unknownCancelId;
    if (id == null) return;
    await _checkKnown(id);
  }

  @override
  Widget build(BuildContext context) {
    if (!_current) _retired = true;
    final page = _visiblePage;
    final items = _visibleItems;
    final busy = _busyForWrite;
    final showBusy = busy || page.loadingMore;
    final canWrite = _current && !busy && !page.failed && !page.loading;
    final title =
        widget.model.conversations
            .where((row) => row.id == widget.conversationId)
            .map((row) => row.title)
            .firstOrNull ??
        '当前群聊';
    final showUnknownRefresh =
        _unknownCancelId != null && !_checking && !_cancelling && !_creating;
    final showLoadMore =
        !_legacyHost && page.hasMore && page.nextCursor != null;
    return Scaffold(
      appBar: AppBar(title: const Text('定时消息')),
      body: !_current
          ? const Padding(
              padding: EdgeInsets.all(16),
              child: Text(
                '会话、账号或连接已变化。请返回聊天后重新打开。',
                key: Key('schedule-retired'),
              ),
            )
          : Column(
              children: [
                if (showBusy)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                    child: JyBusyIndicator(
                      key: const Key('schedule-loading'),
                      label: _checking
                          ? '正在核对定时消息'
                          : (_creating || _cancelling)
                          ? '正在提交'
                          : '正在读取定时消息',
                      linear: true,
                    ),
                  ),
                if (_notice != null || showUnknownRefresh)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (_notice != null)
                          Text(
                            _notice!,
                            key: Key(_noticeKey),
                            style: _noticeError
                                ? TextStyle(
                                    color: Theme.of(context).colorScheme.error,
                                  )
                                : null,
                          ),
                        if (showUnknownRefresh)
                          TextButton.icon(
                            key: const Key('schedule-refresh'),
                            onPressed: _current && !busy ? _refreshKnown : null,
                            icon: const Icon(Icons.refresh),
                            label: const Text('重新查询'),
                          ),
                      ],
                    ),
                  ),
                if (_legacyHost)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                    child: Text(
                      _legacyNotice,
                      key: const Key('schedule-legacy-scope'),
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.error,
                      ),
                    ),
                  ),
                Expanded(
                  child: ListView(
                    key: const Key('schedule-list'),
                    padding: const EdgeInsets.all(16),
                    children: [
                      Text('目标群聊：$title', key: const Key('schedule-target')),
                      const Text('仅用于当前群聊的普通文字；一次定时发送。桌面端入口不会发送手机通知、附件或触发 AI。'),
                      const SizedBox(height: 8),
                      if (page.problem != null)
                        Text(
                          page.problem!,
                          key: const Key('schedule-read-unavailable'),
                          style: TextStyle(
                            color: Theme.of(context).colorScheme.error,
                          ),
                        ),
                      if (!page.loading && page.failed && items.isEmpty)
                        TextButton.icon(
                          key: const Key('schedule-read-refresh'),
                          onPressed: _current && !busy ? _reloadVisible : null,
                          icon: const Icon(Icons.refresh),
                          label: const Text('重新读取'),
                        ),
                      const SizedBox(height: 8),
                      Row(
                        children: [
                          Expanded(
                            child: ChoiceChip(
                              key: const Key('schedule-tab-pending'),
                              label: const Text('待发送'),
                              selected: _tab == _PageTab.pending,
                              showCheckmark: false,
                              onSelected: _tabsEnabled
                                  ? (_) => _selectTab(_PageTab.pending)
                                  : null,
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: ChoiceChip(
                              key: const Key('schedule-tab-history'),
                              label: const Text('历史'),
                              selected: _tab == _PageTab.history,
                              showCheckmark: false,
                              onSelected: _tabsEnabled
                                  ? (_) => _selectTab(_PageTab.history)
                                  : null,
                            ),
                          ),
                        ],
                      ),
                      if (_tab == _PageTab.history) ...[
                        const SizedBox(height: 8),
                        Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          children: [
                            for (final status in const [
                              ScheduleStatus.delivered,
                              ScheduleStatus.cancelled,
                              ScheduleStatus.expired,
                            ])
                              ChoiceChip(
                                key: Key(switch (status) {
                                  ScheduleStatus.delivered =>
                                    'schedule-history-delivered',
                                  ScheduleStatus.cancelled =>
                                    'schedule-history-cancelled',
                                  ScheduleStatus.expired =>
                                    'schedule-history-expired',
                                  ScheduleStatus.pending =>
                                    'schedule-history-pending',
                                }),
                                label: Text(_historyLabel(status)),
                                selected: _historyStatus == status,
                                showCheckmark: false,
                                onSelected: _tabsEnabled
                                    ? (_) => _selectHistoryStatus(status)
                                    : null,
                              ),
                          ],
                        ),
                      ],
                      const SizedBox(height: 8),
                      if (canWrite && !_composing && !_unknownCreate)
                        FilledButton.icon(
                          key: const Key('schedule-compose'),
                          onPressed: () {
                            setState(() {
                              _choiceError = null;
                              _notice = null;
                              _composing = true;
                              if (_date.text.isEmpty) {
                                _date.text = _defaultDate();
                              }
                            });
                          },
                          icon: const Icon(Icons.add_alarm_outlined),
                          label: const Text('安排一条文字'),
                        ),
                      if (_review != null) ...[
                        const Divider(),
                        Text(
                          '确认安排',
                          style: Theme.of(context).textTheme.titleMedium,
                        ),
                        Text(
                          '发送到：$title',
                          key: const Key('schedule-review-target'),
                        ),
                        Text(
                          _review!.text,
                          key: const Key('schedule-review-text'),
                        ),
                        Text('发送时刻：${_formatLocal(_review!.at)}'),
                        Text('UTC：${_review!.at.toIso8601String()}'),
                        const Text('仅发送一次绝对时刻；不承诺本地重复、通知或送达。'),
                        // Large text on a phone must not overflow the review
                        // actions: they wrap to a second line instead.
                        Wrap(
                          spacing: JySpace.xs,
                          runSpacing: JySpace.xs,
                          children: [
                            TextButton(
                              key: const Key('schedule-review-cancel'),
                              onPressed: canWrite
                                  ? () => setState(() => _review = null)
                                  : null,
                              child: const Text('返回修改'),
                            ),
                            TextButton(
                              key: const Key('schedule-review-abandon'),
                              onPressed: canWrite
                                  ? () {
                                      setState(() {
                                        _review = null;
                                        _composing = false;
                                        _text.clear();
                                        _date.clear();
                                        _time.clear();
                                      });
                                    }
                                  : null,
                              child: const Text('收起'),
                            ),
                            FilledButton(
                              key: const Key('schedule-confirm'),
                              onPressed: canWrite ? _create : null,
                              child: const Text('确认安排'),
                            ),
                          ],
                        ),
                      ],
                      if (_choiceError != null)
                        Text(
                          _choiceError!,
                          key: const Key('schedule-choice-error'),
                          style: TextStyle(
                            color: Theme.of(context).colorScheme.error,
                          ),
                        ),
                      if (_review == null && canWrite && _composing) ...[
                        TextField(
                          key: const Key('schedule-text'),
                          controller: _text,
                          maxLines: 3,
                          minLines: 1,
                          maxLength: 8000,
                          onChanged: (_) => setState(() {
                            _choiceError = null;
                          }),
                          decoration: const InputDecoration(labelText: '普通文字'),
                        ),
                        Row(
                          children: [
                            Expanded(
                              child: TextField(
                                key: const Key('schedule-date'),
                                controller: _date,
                                onChanged: (_) => setState(() {
                                  _choiceError = null;
                                }),
                                decoration: const InputDecoration(
                                  labelText: '日期',
                                  hintText: 'YYYY-MM-DD',
                                ),
                              ),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: TextField(
                                key: const Key('schedule-time'),
                                controller: _time,
                                onChanged: (_) => setState(() {
                                  _choiceError = null;
                                }),
                                decoration: const InputDecoration(
                                  labelText: '本地时间',
                                  hintText: 'HH:MM',
                                ),
                              ),
                            ),
                          ],
                        ),
                        const Text(
                          '日期与时间是本机当前显示的本地时刻；确认页同时显示该绝对时刻的 UTC。设备时区是固定偏移，不推断夏令时。',
                        ),
                        if (_date.text.isNotEmpty &&
                            _instant(_date.text.trim(), _time.text.trim()) ==
                                null)
                          Text(
                            '请输入实际存在且晚于当前时刻的时间。',
                            key: const Key('schedule-time-error'),
                            style: TextStyle(
                              color: Theme.of(context).colorScheme.error,
                            ),
                          ),
                        Wrap(
                          spacing: 8,
                          children: [
                            TextButton(
                              key: const Key('schedule-compose-cancel'),
                              onPressed: () {
                                setState(() {
                                  _composing = false;
                                  _choiceError = null;
                                  _review = null;
                                });
                              },
                              child: const Text('取消编辑'),
                            ),
                            FilledButton(
                              key: const Key('schedule-review'),
                              onPressed: _draftValid ? _reviewDraft : null,
                              child: const Text('查看确认'),
                            ),
                          ],
                        ),
                      ],
                      const Divider(),
                      Row(
                        children: [
                          // Large text wraps the title instead of pushing the
                          // refresh action out of the dialog.
                          Expanded(
                            child: Text(
                              _tab == _PageTab.pending
                                  ? '本人待发送'
                                  : '历史 · ${_historyLabel(_historyStatus)}',
                              style: Theme.of(context).textTheme.titleMedium,
                            ),
                          ),
                          IconButton(
                            key: const Key('schedule-list-refresh'),
                            tooltip: '重新读取',
                            onPressed: _canRefresh ? _reloadVisible : null,
                            icon: const Icon(Icons.refresh),
                          ),
                        ],
                      ),
                      if (page.loading && items.isEmpty) const Text('正在读取…'),
                      if (!page.loading &&
                          items.isEmpty &&
                          page.problem == null)
                        Text(_emptyLabel, key: const Key('schedule-empty')),
                      const Text(
                        '状态说明：待发送；已发送（已追加消息）；已取消/未发送（取消成功，或到期时权限/可见性已变化而终止）；已过期（超过 24 小时未投递，不补发）。',
                        key: Key('schedule-status-legend'),
                      ),
                      for (final item in items)
                        JySlab(
                          padding: EdgeInsets.zero,
                          key: Key('schedule-row-${item.id}'),
                          child: ListTile(
                            title: Text(_formatLocal(item.at)),
                            subtitle: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  '${_statusLabel(item.status)} · ${item.at.toIso8601String()}',
                                ),
                                // R3/T3：逐 ID 展示各自的下次计划与跳过原因；宿主没给时
                                // 不显示推断值。
                                if (item.nextDueLocal != null)
                                  Text(
                                    '下次计划（本地）：${item.nextDueLocal}',
                                    key: Key('schedule-next-${item.id}'),
                                  ),
                                if (item.catchUpUntilUtc != null)
                                  Text(
                                    '补发截止：${item.catchUpUntilUtc!.toIso8601String()}（UTC）',
                                    key: Key('schedule-catch-up-${item.id}'),
                                  ),
                                if (item.pendingState != null)
                                  Text(
                                    '待处理状态：${_pendingLabel(item.pendingState!)}',
                                    key: Key('schedule-pending-${item.id}'),
                                  ),
                                if (item.lastSkipReason != null ||
                                    item.lastSkipDetail != null)
                                  Text(
                                    '上次跳过：${item.lastSkipReason == null ? '宿主未给原因码' : _skipLabel(item.lastSkipReason!)}'
                                    '${item.lastSkipDetail == null ? '' : '（宿主明细：${item.lastSkipDetail}）'}',
                                    key: Key('schedule-skip-${item.id}'),
                                  ),
                              ],
                            ),
                            trailing:
                                item.id == _unknownCancelId &&
                                    item.status == ScheduleStatus.pending
                                ? Padding(
                                    padding: const EdgeInsets.symmetric(
                                      vertical: 12,
                                    ),
                                    child: Text(
                                      _cancelUncertainty ==
                                              _CancelUncertainty.stillPending
                                          ? '取消结果待确认'
                                          : '正在核对发送状态',
                                      key: const Key(
                                        'schedule-cancel-unknown-row',
                                      ),
                                    ),
                                  )
                                : item.status == ScheduleStatus.pending
                                ? TextButton(
                                    key: Key('schedule-cancel-${item.id}'),
                                    onPressed:
                                        canWrite && _unknownCancelId == null
                                        ? () => _chooseCancel(item)
                                        : null,
                                    child: const Text('取消发送'),
                                  )
                                : null,
                          ),
                        ),
                      if (showLoadMore) ...[
                        if (page.loadMoreError != null)
                          Text(
                            page.loadMoreError!,
                            key: const Key('schedule-load-more-error'),
                            style: TextStyle(
                              color: Theme.of(context).colorScheme.error,
                            ),
                          ),
                        OutlinedButton.icon(
                          key: const Key('schedule-load-more'),
                          onPressed: busy || page.loadingMore
                              ? null
                              : _loadMore,
                          icon: const Icon(Icons.expand_more),
                          label: Text(
                            page.loadingMore
                                ? '加载中…'
                                : page.loadMoreError != null
                                ? '重试加载更多'
                                : '加载更多',
                          ),
                        ),
                      ],
                      if (_unknownCancelId != null && !_checking)
                        TextButton(
                          key: const Key('schedule-cancel-refresh'),
                          onPressed: _current && !busy ? _refreshKnown : null,
                          child: const Text('重新查询'),
                        ),
                    ],
                  ),
                ),
              ],
            ),
    );
  }

  String get _emptyLabel {
    if (_legacyHost && _legacyPage.items.isEmpty) {
      return '没有本人待发送或历史定时消息。';
    }
    return switch (_visibleStatus) {
      ScheduleStatus.pending => '没有本人待发送的定时消息。',
      ScheduleStatus.delivered => '没有已发送的定时消息。',
      ScheduleStatus.cancelled => '没有已取消/未发送的定时消息。',
      ScheduleStatus.expired => '没有已过期的定时消息。',
    };
  }

  static String _statusLabel(ScheduleStatus status) => switch (status) {
    ScheduleStatus.pending => '待发送',
    ScheduleStatus.delivered => '已发送',
    ScheduleStatus.cancelled => '已取消/未发送',
    ScheduleStatus.expired => '已过期',
  };

  static String _pendingLabel(ScheduledPendingState state) => switch (state) {
    ScheduledPendingState.scheduled => '已排程',
    ScheduledPendingState.due => '已到期，等待投递检查',
    ScheduledPendingState.delivered => '已投递',
    ScheduledPendingState.cancelled => '已取消',
    ScheduledPendingState.expired => '已过期',
  };

  static String _skipLabel(ScheduledSkipReason reason) => switch (reason) {
    ScheduledSkipReason.expired => '超过有效期未投递，不补发',
    ScheduledSkipReason.cancelled => '已取消',
  };

  static String _defaultDate() {
    final now = DateTime.now();
    final next = now.add(const Duration(days: 1));
    String two(int n) => n.toString().padLeft(2, '0');
    return '${next.year.toString().padLeft(4, '0')}-${two(next.month)}-${two(next.day)}';
  }
}
