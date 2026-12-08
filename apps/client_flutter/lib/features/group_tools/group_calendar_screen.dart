import 'dart:async';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/runtime.dart';
import '../../app/shell_view_model.dart';
import '../../app/status_panel.dart';
import '../../net/companion_api.dart';
import '../../net/group_calendar_api.dart';
import '../../net/host_connection.dart';
import '../../ui/ui.dart';
import 'group_open_list.dart';

/// 读取一个时间窗内的群日历事件。
typedef GroupCalendarLoader = Future<List<GroupCalendarEvent>> Function({
  required DateTime from,
  required DateTime to,
});

/// 创建一条群日历事件；只有宿主回执成功后界面才更新。
typedef GroupCalendarCreator = Future<GroupCalendarEvent> Function(
  GroupCalendarDraft draft,
);

/// 删除一条群日历事件（创建者或群主）。
typedef GroupCalendarDeleter = Future<void> Function(String eventId);

/// 读取本人 AI 已确认的约定（供「从我的约定导入」）。
typedef GroupCommitmentLoader = Future<List<GroupCommitmentCandidate>> Function();

/// 一条可导入的本人已确认约定。只带创建群日历事件所需的字段。
class GroupCommitmentCandidate {
  const GroupCommitmentCandidate({
    required this.id,
    required this.title,
    required this.startsAt,
    required this.utcOffsetMinutes,
    this.note,
    this.endsAt,
  });

  final String id;
  final String title;
  final String? note;
  final DateTime startsAt;
  final DateTime? endsAt;
  final int utcOffsetMinutes;
}

/// 创建群日历事件的输入（时区偏移由对话框按本机或导入约定填入）。
class GroupCalendarDraft {
  const GroupCalendarDraft({
    required this.title,
    required this.startsAt,
    required this.utcOffsetMinutes,
    this.note,
    this.endsAt,
    this.sourceCommitmentId,
  });

  final String title;
  final String? note;
  final DateTime startsAt;
  final DateTime? endsAt;
  final int utcOffsetMinutes;
  final String? sourceCommitmentId;
}

enum _CalendarFailure {
  denied,
  offline,
  rateLimited,
  budgetExhausted,
  internal,
  malformed,
}

/// 群日历（FR-24，联动 FR-53 约定）。
///
/// * 列表按月分组，默认只读取本机「今天 ±90 天」的窗口；宿主仍是时间与
///   成员权限的唯一判定方。
/// * 创建事件：标题/备注/开始/结束/时区偏移（本机）必填；可选「从我的约定
///   导入」把本人 AI 已确认的约定带 `sourceCommitmentId` 一起创建。
/// * 删除只对创建者或群主显示，宿主确认后移除。
/// * 离线/无权/响应无效/空态是分开的诚实状态；锁屏或连接变化后不再发布
///   任何已解密内容。
class GroupCalendarScreen extends StatefulWidget {
  const GroupCalendarScreen({
    super.key,
    required this.conversationId,
    this.myAccountId,
    this.canModerate = false,
    this.loadEvents,
    this.createEvent,
    this.deleteEvent,
    this.loadCommitments,
    this.sessionContext,
    this.sessionChanges,
  });

  final String conversationId;
  final String? myAccountId;
  final bool canModerate;
  final GroupCalendarLoader? loadEvents;
  final GroupCalendarCreator? createEvent;
  final GroupCalendarDeleter? deleteEvent;

  /// 非空时创建对话框显示「从我的约定导入」。
  final GroupCommitmentLoader? loadCommitments;
  final Object? Function()? sessionContext;
  final Listenable? sessionChanges;

  @override
  State<GroupCalendarScreen> createState() => _GroupCalendarScreenState();
}

class _GroupCalendarScreenState extends State<GroupCalendarScreen> {
  /// 列表默认窗口：本机今天 ±90 天（< 宿主 400 天上限）。
  static const int _windowDays = 90;

  List<GroupCalendarEvent>? _events;
  bool _loading = false;
  _CalendarFailure? _failure;
  String? _notice;
  bool _creating = false;
  final Set<String> _deleting = <String>{};

  late final DateTime _from;
  late final DateTime _to;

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

  bool get _canLoad =>
      widget.loadEvents != null && _sessionMatches && !_loading;

  bool get _canCreate =>
      widget.createEvent != null && _sessionMatches && !_creating && !_loading;

  bool _canDelete(GroupCalendarEvent event) =>
      widget.deleteEvent != null &&
      _sessionMatches &&
      !_deleting.contains(event.id) &&
      ((widget.myAccountId != null && event.creatorId == widget.myAccountId) ||
          widget.canModerate);

  @override
  void initState() {
    super.initState();
    final now = DateTime.now();
    final startOfToday = DateTime(now.year, now.month, now.day);
    _from = startOfToday.subtract(const Duration(days: _windowDays));
    _to = startOfToday.add(const Duration(days: _windowDays + 1));
    _openingContext = widget.sessionContext?.call();
    _sessionMatchedOnInit =
        widget.sessionContext == null || _openingContext != null;
    _sessionChanges = widget.sessionChanges;
    _sessionChanges?.addListener(_onSessionChanged);
    unawaited(_load());
  }

  @override
  void didUpdateWidget(GroupCalendarScreen oldWidget) {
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
      _events = null;
      _loading = false;
      _failure = null;
      _notice = null;
      _creating = false;
      _deleting.clear();
    });
  }

  _CalendarFailure _classify(Object error) {
    if (error is! HostRequestException) return _CalendarFailure.malformed;
    return switch (error.failure.code) {
      FailureCode.unauthenticated ||
      FailureCode.forbidden ||
      FailureCode.notFound => _CalendarFailure.denied,
      FailureCode.unavailable ||
      FailureCode.modelUnavailable => _CalendarFailure.offline,
      FailureCode.rateLimited => _CalendarFailure.rateLimited,
      FailureCode.budgetExhausted => _CalendarFailure.budgetExhausted,
      FailureCode.internal => _CalendarFailure.internal,
      _ => _CalendarFailure.malformed,
    };
  }

  Future<void> _load() async {
    final loader = widget.loadEvents;
    if (loader == null || !_sessionMatches || _loading) return;
    setState(() {
      _loading = true;
      _failure = null;
    });
    try {
      final events = await loader(from: _from, to: _to);
      if (!mounted || !_sessionMatches) return;
      setState(() {
        _events = events;
        _loading = false;
      });
    } on HostRequestException catch (error) {
      if (!mounted || !_sessionMatches) return;
      setState(() {
        _loading = false;
        _failure = _classify(error);
      });
    } catch (_) {
      if (!mounted || !_sessionMatches) return;
      setState(() {
        _loading = false;
        _failure = _CalendarFailure.malformed;
      });
    }
  }

  Future<void> _create() async {
    final creator = widget.createEvent;
    if (creator == null || !_canCreate) return;
    setState(() => _creating = true);
    try {
      final created = await showJyDialog<GroupCalendarEvent>(
        context: context,
        barrierDismissible: false,
        builder: (_) => _CalendarCreateDialog(
          creator: creator,
          loadCommitments: widget.loadCommitments,
          sessionIsCurrent: () => _sessionMatches,
        ),
      );
      if (created == null || !mounted || !_sessionMatches) return;
      setState(() {
        _events = <GroupCalendarEvent>[
          ...?_events,
          created,
        ]..sort((a, b) => a.startsAt.compareTo(b.startsAt));
        _notice = '事件已创建';
      });
    } finally {
      if (mounted) setState(() => _creating = false);
    }
  }

  Future<void> _delete(GroupCalendarEvent event) async {
    final deleter = widget.deleteEvent;
    if (deleter == null || !_canDelete(event)) return;
    final confirmed = await showJyDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('删除这个事件？'),
        content: const Text('将从群日历中移除该事件，此操作不可撤销。'),
        actions: <Widget>[
          TextButton(
            key: const Key('calendar-delete-cancel'),
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const Key('calendar-delete-confirm'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted || !_sessionMatches) return;
    setState(() => _deleting.add(event.id));
    try {
      await deleter(event.id);
      if (!mounted || !_sessionMatches) return;
      setState(() {
        _events = <GroupCalendarEvent>[
          ...?_events?.where((row) => row.id != event.id),
        ];
        _notice = '事件已删除';
      });
    } on HostRequestException catch (error) {
      if (!mounted || !_sessionMatches) return;
      setState(() => _notice = _writeFailureMessage(error));
    } catch (_) {
      if (!mounted || !_sessionMatches) return;
      setState(() => _notice = '删除失败：宿主响应无效');
    } finally {
      if (mounted) setState(() => _deleting.remove(event.id));
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('群日历'),
        actions: <Widget>[
          IconButton(
            key: const Key('calendar-refresh'),
            tooltip: '刷新',
            onPressed: _canLoad ? _load : null,
            icon: const Icon(Icons.refresh_rounded),
          ),
        ],
      ),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 720),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                if (_notice case final String message)
                  Padding(
                    padding: const EdgeInsetsDirectional.fromSTEB(
                      JySpace.lg,
                      JySpace.sm,
                      JySpace.lg,
                      0,
                    ),
                    child: JyBanner(
                      key: const Key('calendar-notice'),
                      message: message,
                      kind: JyBannerKind.info,
                      onClose: () => setState(() => _notice = null),
                    ),
                  ),
                Expanded(child: _content()),
                if (widget.createEvent != null && _sessionMatches)
                  Padding(
                    padding: const EdgeInsets.all(JySpace.lg),
                    child: FilledButton.icon(
                      key: const Key('calendar-create'),
                      onPressed: _canCreate ? _create : null,
                      icon: const Icon(Icons.event_available_outlined),
                      label: const Text('创建事件'),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _content() {
    if (!_sessionMatches) {
      return const StatusPanel(
        key: Key('calendar-session-invalid'),
        icon: Icons.lock_outline_rounded,
        tone: StatusTone.offline,
        title: '会话已变化',
        detail: '已隐藏已加载的群日历内容。请返回后重新打开。',
        fill: true,
      );
    }
    final failure = _failure;
    if (failure != null) {
      return StatusPanel(
        key: Key('calendar-${failure.name}'),
        icon: switch (failure) {
          _CalendarFailure.denied => Icons.lock_outline_rounded,
          _CalendarFailure.offline => Icons.cloud_off_rounded,
          _CalendarFailure.rateLimited => Icons.schedule_rounded,
          _CalendarFailure.budgetExhausted =>
            Icons.account_balance_wallet_outlined,
          _CalendarFailure.internal => Icons.error_outline_rounded,
          _CalendarFailure.malformed => Icons.report_gmailerrorred_outlined,
        },
        tone: failure == _CalendarFailure.denied
            ? StatusTone.offline
            : StatusTone.error,
        title: switch (failure) {
          _CalendarFailure.denied => '无权查看群日历',
          _CalendarFailure.offline => '宿主暂不可用',
          _CalendarFailure.rateLimited => '请求过于频繁，请稍后重试',
          _CalendarFailure.budgetExhausted => '额度不足',
          _CalendarFailure.internal => '宿主内部错误，请稍后重试',
          _CalendarFailure.malformed => '群日历响应无效',
        },
        detail: switch (failure) {
          _CalendarFailure.denied => '只有本群成员可以查看群日历。',
          _CalendarFailure.offline => '请检查与宿主的连接后重试。',
          _CalendarFailure.rateLimited => '请稍后手动重试，本次未读取到日程。',
          _CalendarFailure.budgetExhausted => '请检查账户额度后重试，本次未读取到日程。',
          _CalendarFailure.internal => '请稍后手动重试，本次未读取到日程。',
          _CalendarFailure.malformed => '宿主返回了无法识别的数据，未展示任何内容。',
        },
        action: _canLoad
            ? TextButton(
                key: const Key('calendar-retry'),
                onPressed: _load,
                child: const Text('重试'),
              )
            : null,
        fill: true,
      );
    }
    if (widget.loadEvents == null) {
      return const StatusPanel(
        key: Key('calendar-unbound'),
        icon: Icons.link_off_rounded,
        tone: StatusTone.offline,
        title: '当前未连接宿主',
        detail: '群日历需要连接宿主后读取，本机不缓存事件。',
        fill: true,
      );
    }
    final events = _events;
    if (events == null) {
      return const Center(child: JyBusyIndicator(label: '正在读取群日历'));
    }
    if (events.isEmpty) {
      return const StatusPanel(
        key: Key('calendar-empty'),
        icon: Icons.event_note_outlined,
        title: '还没有群日历事件',
        detail: '创建第一个事件，或从我的约定导入。',
        fill: true,
      );
    }
    return ListView(
      key: const Key('calendar-list'),
      padding: const EdgeInsets.only(bottom: JySpace.lg),
      children: <Widget>[
        Padding(
          padding: const EdgeInsetsDirectional.fromSTEB(
            JySpace.lg,
            JySpace.lg,
            JySpace.lg,
            0,
          ),
          child: Text(
            '近 $_windowDays 天 · 共 ${events.length} 个事件',
            key: const Key('calendar-summary'),
            style: Theme.of(
              context,
            ).textTheme.bodySmall?.copyWith(color: JyPalette.of(context).text3),
          ),
        ),
        for (final section in _groupByMonth(events))
          ...<Widget>[
            JySectionHeader(
              key: Key('calendar-month-${section.label}'),
              title: section.label,
            ),
            for (final (int index, GroupCalendarEvent event)
                in section.events.indexed) ...<Widget>[
              if (index > 0)
                Padding(
                  padding: const EdgeInsetsDirectional.only(
                    start: JySpace.lg,
                    end: JySpace.lg,
                  ),
                  child: groupOpenDivider(context),
                ),
              Padding(
                padding: const EdgeInsetsDirectional.symmetric(
                  horizontal: JySpace.lg,
                ),
                child: _CalendarEventTile(
                  key: Key('calendar-event-${event.id}'),
                  event: event,
                  canDelete: _canDelete(event),
                  deleting: _deleting.contains(event.id),
                  onDelete: () => _delete(event),
                ),
              ),
            ],
          ],
      ],
    );
  }
}

class _MonthSection {
  const _MonthSection(this.label, this.events);

  final String label;
  final List<GroupCalendarEvent> events;
}

List<_MonthSection> _groupByMonth(List<GroupCalendarEvent> events) {
  final sections = <String, List<GroupCalendarEvent>>{};
  for (final event in events) {
    final local = event.startsAt.toLocal();
    final label = '${local.year}年${local.month}月';
    (sections[label] ??= <GroupCalendarEvent>[]).add(event);
  }
  return <_MonthSection>[
    for (final entry in sections.entries)
      _MonthSection(entry.key, entry.value),
  ];
}

class _CalendarEventTile extends StatelessWidget {
  const _CalendarEventTile({
    super.key,
    required this.event,
    required this.canDelete,
    required this.deleting,
    required this.onDelete,
  });

  final GroupCalendarEvent event;
  final bool canDelete;
  final bool deleting;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    final TextTheme text = Theme.of(context).textTheme;
    final localStart = event.startsAt.toLocal();
    final localEnd = event.endsAt?.toLocal();
    final meta = <String>[
      '创建者 ${event.creatorId}',
      _formatOffset(event.utcOffsetMinutes),
      if (event.sourceCommitmentId != null) '来自约定',
    ].join(' · ');
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: JySpace.md),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Text(
                _formatClock(localStart),
                style: text.titleSmall?.copyWith(color: palette.signal),
              ),
              if (localEnd != null)
                Text(
                  '至 ${_formatClock(localEnd)}',
                  style: text.labelSmall?.copyWith(color: palette.text3),
                ),
            ],
          ),
          const SizedBox(width: JySpace.md),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Text(
                  event.title,
                  style: text.bodyLarge?.copyWith(color: palette.text1),
                ),
                if (event.note case final String note) ...<Widget>[
                  const SizedBox(height: JySpace.xs),
                  Text(
                    note,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: text.bodySmall?.copyWith(color: palette.text2),
                  ),
                ],
                const SizedBox(height: JySpace.xs),
                Text(
                  meta,
                  style: text.labelSmall?.copyWith(color: palette.text3),
                ),
              ],
            ),
          ),
          if (canDelete)
            IconButton(
              key: Key('calendar-delete-${event.id}'),
              tooltip: '删除事件',
              onPressed: deleting ? null : onDelete,
              icon: deleting
                  ? const SizedBox.square(
                      dimension: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : Icon(Icons.delete_outline_rounded, color: palette.danger),
            ),
        ],
      ),
    );
  }
}

/// 创建事件对话框。只有宿主回执成功后才带事件关闭；失败保留输入。
class _CalendarCreateDialog extends StatefulWidget {
  const _CalendarCreateDialog({
    required this.creator,
    required this.loadCommitments,
    required this.sessionIsCurrent,
  });

  final GroupCalendarCreator creator;
  final GroupCommitmentLoader? loadCommitments;
  final bool Function() sessionIsCurrent;

  @override
  State<_CalendarCreateDialog> createState() => _CalendarCreateDialogState();
}

class _CalendarCreateDialogState extends State<_CalendarCreateDialog> {
  final TextEditingController _title = TextEditingController();
  final TextEditingController _note = TextEditingController();
  late DateTime _startsAt;
  late DateTime _endsAt;
  late int _utcOffsetMinutes;
  GroupCommitmentCandidate? _imported;
  bool _busy = false;
  bool _retired = false;
  String? _error;

  bool get _current =>
      mounted &&
      !_retired &&
      widget.sessionIsCurrent() &&
      ModalRoute.of(context)?.isCurrent == true;

  @override
  void initState() {
    super.initState();
    final now = DateTime.now();
    _utcOffsetMinutes = now.timeZoneOffset.inMinutes;
    _startsAt = DateTime(now.year, now.month, now.day, now.hour + 1);
    _endsAt = _startsAt.add(const Duration(hours: 1));
  }

  @override
  void dispose() {
    _title.dispose();
    _note.dispose();
    super.dispose();
  }

  Future<void> _pickStart() async {
    if (_busy || !_current) return;
    final picked = await _pickDateTime(_startsAt);
    if (picked == null || !_current) return;
    setState(() {
      _startsAt = picked;
      if (!_endsAt.isAfter(picked)) {
        _endsAt = picked.add(const Duration(hours: 1));
      }
    });
  }

  Future<void> _pickEnd() async {
    if (_busy || !_current) return;
    final picked = await _pickDateTime(_endsAt);
    if (picked == null || !_current) return;
    setState(() => _endsAt = picked);
  }

  Future<DateTime?> _pickDateTime(DateTime initial) async {
    final date = await showDatePicker(
      context: context,
      initialDate: initial,
      firstDate: DateTime(initial.year - 1),
      lastDate: DateTime(initial.year + 2),
    );
    if (date == null || !mounted) return null;
    final time = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(initial),
    );
    if (time == null || !mounted) return null;
    return DateTime(date.year, date.month, date.day, time.hour, time.minute);
  }

  Future<void> _importCommitment() async {
    final loader = widget.loadCommitments;
    if (loader == null || _busy || !_current) return;
    final candidate = await showJyDialog<GroupCommitmentCandidate>(
      context: context,
      builder: (_) => _CommitmentImportDialog(loader: loader),
    );
    if (candidate == null || !mounted || !_current) return;
    setState(() {
      _imported = candidate;
      _title.text = candidate.title;
      _note.text = candidate.note ?? '';
      _startsAt = candidate.startsAt.toLocal();
      _endsAt = (candidate.endsAt ?? candidate.startsAt).toLocal();
      _utcOffsetMinutes = candidate.utcOffsetMinutes;
      _error = null;
    });
  }

  Future<void> _submit() async {
    if (_busy || !_current) return;
    final title = _title.text.trim();
    if (title.isEmpty) {
      setState(() => _error = '请填写事件标题。');
      return;
    }
    if (!_endsAt.isAfter(_startsAt)) {
      setState(() => _error = '结束时间必须晚于开始时间。');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final created = await widget.creator(
        GroupCalendarDraft(
          title: title,
          note: _note.text.trim().isEmpty ? null : _note.text.trim(),
          startsAt: _startsAt,
          endsAt: _endsAt,
          utcOffsetMinutes: _utcOffsetMinutes,
          sourceCommitmentId: _imported?.id,
        ),
      );
      if (!_current) return;
      setState(() {
        _busy = false;
        _retired = true;
      });
      if (!mounted) return;
      Navigator.of(context).pop(created);
    } on HostRequestException catch (error) {
      if (!_current) return;
      setState(() {
        _busy = false;
        _error = _writeFailureMessage(error);
      });
    } catch (_) {
      if (!_current) return;
      setState(() {
        _busy = false;
        _error = '创建失败：宿主响应无效';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    final live = widget.sessionIsCurrent();
    return PopScope(
      canPop: !_busy,
      child: AlertDialog(
        title: const Text('创建群日历事件'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              if (!live)
                Text(
                  '会话已变化，已隐藏输入。请关闭后重新打开群日历。',
                  key: const Key('calendar-dialog-invalid'),
                  style: Theme.of(
                    context,
                  ).textTheme.bodyMedium?.copyWith(color: palette.danger),
                )
              else
                Text(
                  '事件时间按本机时区偏移提交；成员都可创建，创建者或群主可删除。',
                  style: Theme.of(
                    context,
                  ).textTheme.bodyMedium?.copyWith(color: palette.text2),
                ),
              const SizedBox(height: JySpace.lg),
              TextField(
                key: const Key('calendar-title'),
                controller: _title,
                enabled: live && !_busy,
                maxLength: GroupCalendarEvent.maxTitleLength,
                decoration: const InputDecoration(labelText: '标题（1–200 字）'),
              ),
              TextField(
                key: const Key('calendar-note'),
                controller: _note,
                enabled: live && !_busy,
                maxLength: GroupCalendarEvent.maxNoteLength,
                maxLines: 3,
                minLines: 1,
                decoration: const InputDecoration(labelText: '备注（可选，最多 2000 字）'),
              ),
              const SizedBox(height: JySpace.sm),
              _DialogField(
                buttonKey: const Key('calendar-start'),
                label: '开始：${_formatDateTime(_startsAt)}',
                icon: Icons.schedule_rounded,
                onPressed: live && !_busy ? _pickStart : null,
              ),
              _DialogField(
                buttonKey: const Key('calendar-end'),
                label: '结束：${_formatDateTime(_endsAt)}',
                icon: Icons.schedule_outlined,
                onPressed: live && !_busy ? _pickEnd : null,
              ),
              Padding(
                padding: const EdgeInsets.only(top: JySpace.sm),
                child: Text(
                  '时区偏移：${_formatOffset(_utcOffsetMinutes)}（本机）',
                  key: const Key('calendar-offset'),
                  style: Theme.of(
                    context,
                  ).textTheme.bodySmall?.copyWith(color: palette.text3),
                ),
              ),
              if (widget.loadCommitments != null)
                Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: TextButton.icon(
                    key: const Key('calendar-import-commitment'),
                    onPressed: live && !_busy ? _importCommitment : null,
                    icon: const Icon(Icons.download_outlined),
                    label: const Text('从我的约定导入'),
                  ),
                ),
              if (_imported case final GroupCommitmentCandidate candidate)
                Padding(
                  padding: const EdgeInsets.only(top: JySpace.xs),
                  child: Text(
                    '已导入约定：${candidate.title}',
                    key: const Key('calendar-import-source'),
                    style: Theme.of(
                      context,
                    ).textTheme.bodySmall?.copyWith(color: palette.signal),
                  ),
                ),
              if (_error case final String message)
                Padding(
                  padding: const EdgeInsets.only(top: JySpace.sm),
                  child: Text(
                    message,
                    key: const Key('calendar-create-error'),
                    style: Theme.of(
                      context,
                    ).textTheme.bodySmall?.copyWith(color: palette.danger),
                  ),
                ),
            ],
          ),
        ),
        actions: <Widget>[
          TextButton(
            key: const Key('calendar-cancel'),
            onPressed: _busy
                ? null
                : () {
                    setState(() => _retired = true);
                    Navigator.of(context).pop();
                  },
            child: const Text('取消'),
          ),
          FilledButton(
            key: const Key('calendar-submit'),
            onPressed: live && !_busy ? _submit : null,
            child: _busy ? const Text('创建中…') : const Text('创建'),
          ),
        ],
      ),
    );
  }
}

class _DialogField extends StatelessWidget {
  const _DialogField({
    required this.buttonKey,
    required this.label,
    required this.icon,
    required this.onPressed,
  });

  final Key buttonKey;
  final String label;
  final IconData icon;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    return Align(
      alignment: AlignmentDirectional.centerStart,
      child: TextButton.icon(
        key: buttonKey,
        onPressed: onPressed,
        icon: Icon(icon),
        label: Text(label),
      ),
    );
  }
}

/// 「从我的约定导入」列表：只显示本人 AI 已确认（confirmed）的约定。
class _CommitmentImportDialog extends StatefulWidget {
  const _CommitmentImportDialog({required this.loader});

  final GroupCommitmentLoader loader;

  @override
  State<_CommitmentImportDialog> createState() =>
      _CommitmentImportDialogState();
}

class _CommitmentImportDialogState extends State<_CommitmentImportDialog> {
  List<GroupCommitmentCandidate>? _candidates;
  bool _loading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    if (!mounted) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final candidates = await widget.loader();
      if (!mounted) return;
      setState(() {
        _candidates = candidates;
        _loading = false;
      });
    } on HostRequestException catch (error) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = _writeFailureMessage(error);
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '约定读取失败：宿主响应无效';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    final Widget content;
    if (_loading) {
      content = const Padding(
        padding: EdgeInsets.all(JySpace.xl),
        child: Center(child: JyBusyIndicator(label: '正在读取我的约定')),
      );
    } else if (_error case final String message) {
      content = Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Text(
            message,
            key: const Key('calendar-import-error'),
            style: Theme.of(
              context,
            ).textTheme.bodyMedium?.copyWith(color: palette.danger),
          ),
          const SizedBox(height: JySpace.sm),
          TextButton(
            key: const Key('calendar-import-retry'),
            onPressed: _load,
            child: const Text('重试'),
          ),
        ],
      );
    } else if ((_candidates ?? const <GroupCommitmentCandidate>[]).isEmpty) {
      content = const Text(
        '没有可导入的已确认约定。只有本人 AI 已确认（confirmed）的约定可以导入。',
        key: Key('calendar-import-empty'),
      );
    } else {
      content = SizedBox(
        width: 320,
        height: 320,
        child: ListView(
          children: <Widget>[
            for (final candidate in _candidates!)
              ListTile(
                key: Key('calendar-commitment-${candidate.id}'),
                title: Text(candidate.title),
                subtitle: Text(
                  '${_formatDateTime(candidate.startsAt.toLocal())} · '
                  '${_formatOffset(candidate.utcOffsetMinutes)}',
                ),
                onTap: () => Navigator.of(context).pop(candidate),
              ),
          ],
        ),
      );
    }
    return AlertDialog(
      title: const Text('从我的约定导入'),
      content: content,
      actions: <Widget>[
        TextButton(
          key: const Key('calendar-import-close'),
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('关闭'),
        ),
      ],
    );
  }
}

String _writeFailureMessage(HostRequestException error) {
  return switch (error.failure.code) {
    FailureCode.unauthenticated => '登录已失效，请返回后重新登录。',
    FailureCode.forbidden => '宿主拒绝了该操作（无权执行）。',
    FailureCode.notFound => '目标不存在或已不可见。',
    FailureCode.conflict => '操作与当前状态冲突，请刷新后重试。',
    FailureCode.rateLimited => '请求过于频繁，请稍后重试。',
    FailureCode.budgetExhausted => '额度不足',
    FailureCode.internal => '宿主内部错误，请稍后重试',
    FailureCode.invalidArgument => '参数无效，请检查输入。',
    _ => '宿主暂不可用，请稍后重试。',
  };
}

String _two(int value) => value.toString().padLeft(2, '0');

String _formatDateTime(DateTime time) {
  final local = time.toLocal();
  return '${local.year}-${_two(local.month)}-${_two(local.day)} '
      '${_two(local.hour)}:${_two(local.minute)}';
}

String _formatClock(DateTime local) => '${_two(local.hour)}:${_two(local.minute)}';

String _formatOffset(int minutes) {
  final sign = minutes < 0 ? '-' : '+';
  final absolute = minutes.abs();
  return 'UTC$sign${_two(absolute ~/ 60)}:${_two(absolute % 60)}';
}

/// 从群会话打开群日历。只有已连接、在线、已解锁且账号可用的宿主会话才能
/// 打开；否则显示诚实的不可用说明。
Future<void> openGroupCalendar(
  BuildContext context,
  ShellViewModel model,
  String conversationId,
) async {
  if (!context.mounted || ModalRoute.of(context)?.isCurrent != true) return;
  final runtime = model is ClientRuntime ? model : null;
  final connection = runtime?.connection;
  final accountId = runtime?.connectedAccountId;
  if (runtime == null ||
      connection == null ||
      accountId == null ||
      !runtime.authenticated ||
      !runtime.online ||
      runtime.locked) {
    await _showUnavailable(context, '群日历', '需要连接宿主并解锁后才能查看群日历。');
    return;
  }
  String? ownerAccountId;
  for (final conversation in runtime.conversations) {
    if (conversation.id == conversationId) {
      ownerAccountId = conversation.ownerAccountId;
      break;
    }
  }
  final api = GroupCalendarApi(connection);
  final companion = CompanionApi(connection);
  final aiAccountIds = <String>[
    for (final ai in runtime.ownAiAccounts)
      if (!ai.disabled) ai.accountId,
  ];
  bool sessionCurrent() =>
      runtime.authenticated &&
      !runtime.locked &&
      identical(runtime.connection, connection) &&
      runtime.connectedAccountId == accountId;
  await Navigator.of(context).push<void>(
    MaterialPageRoute<void>(
      builder: (_) => GroupCalendarScreen(
        key: ValueKey<Object?>(
          (
            'group-calendar',
            conversationId,
            accountId,
            runtime.ownAiSessionContext,
          ),
        ),
        conversationId: conversationId,
        myAccountId: accountId,
        canModerate: ownerAccountId == accountId,
        sessionContext: () => sessionCurrent(),
        sessionChanges: runtime,
        loadEvents: ({required DateTime from, required DateTime to}) =>
            api.list(conversationId, from: from, to: to),
        createEvent: (draft) => api.create(
          conversationId: conversationId,
          title: draft.title,
          startsAt: draft.startsAt,
          utcOffsetMinutes: draft.utcOffsetMinutes,
          note: draft.note,
          endsAt: draft.endsAt,
          sourceCommitmentId: draft.sourceCommitmentId,
        ),
        deleteEvent: (eventId) =>
            api.delete(conversationId: conversationId, eventId: eventId),
        loadCommitments: () async {
          if (aiAccountIds.isEmpty) return const <GroupCommitmentCandidate>[];
          final seen = <String>{};
          final candidates = <GroupCommitmentCandidate>[];
          for (final aiAccountId in aiAccountIds) {
            final commitments = await companion.commitments(aiAccountId);
            if (!sessionCurrent()) {
              throw const _GroupCalendarSessionLost();
            }
            for (final commitment in commitments) {
              if (!commitment.confirmed) continue;
              if (!seen.add(commitment.id)) continue;
              candidates.add(
                GroupCommitmentCandidate(
                  id: commitment.id,
                  title: commitment.title,
                  note: commitment.detail,
                  startsAt: commitment.startsAt,
                  endsAt: commitment.endsAt,
                  utcOffsetMinutes: commitment.utcOffsetMinutes,
                ),
              );
            }
          }
          candidates.sort((a, b) => a.startsAt.compareTo(b.startsAt));
          return List<GroupCommitmentCandidate>.unmodifiable(candidates);
        },
      ),
    ),
  );
}

class _GroupCalendarSessionLost implements Exception {
  const _GroupCalendarSessionLost();
}

Future<void> _showUnavailable(
  BuildContext context,
  String feature,
  String detail,
) async {
  if (!context.mounted) return;
  await showJyDialog<void>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: Text('$feature暂不可用'),
      content: Text(detail),
      actions: <Widget>[
        TextButton(
          key: const Key('calendar-unavailable-close'),
          onPressed: () => Navigator.of(dialogContext).pop(),
          child: const Text('知道了'),
        ),
      ],
    ),
  );
}
