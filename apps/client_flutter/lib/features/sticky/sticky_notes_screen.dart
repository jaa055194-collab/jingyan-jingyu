import 'package:material_ui/material_ui.dart';

import '../../app/status_panel.dart';
import '../../data/offline_sticky_repository.dart';
import '../../net/sticky_api.dart';
import '../../ui/ui.dart';
import '../companion/companion_common.dart';

/// CR-12「便利贴」目标板。
///
/// 仅展示宿主确认过的便利贴；候选留在 FR-56 收件箱。在线读取成功才刷新账号
/// 分区的加密缓存，离线时只读并标注缓存时间。一键清空离线时只进入持久待同步
/// 队列，页面明确显示「清空待同步」，不会把缓存行说成宿主已清除。修改到期、
/// 升级为 FR-53 候选和提醒 ack 只在在线、解锁、同账号时可用。
class StickyNotesScreen extends StatefulWidget {
  const StickyNotesScreen({
    super.key,
    this.repository,
    this.actions,
    this.aiAccountId,
    this.aiDisplayName,
    this.sessionContext,
    this.sessionChanges,
    this.sessionActive,
  });

  final OfflineStickyRepository? repository;
  final StickyActions? actions;
  final String? aiAccountId;
  final String? aiDisplayName;
  final Object? Function()? sessionContext;
  final Listenable? sessionChanges;

  /// Explicit current-session predicate. It must include authentication, lock,
  /// generation, account and this AI's ownership. Lock sets it false even when
  /// the displayed sessionContext value does not change.
  final bool Function()? sessionActive;

  @override
  State<StickyNotesScreen> createState() => _StickyNotesScreenState();
}

class _StickyNotesScreenState extends State<StickyNotesScreen> {
  StickyBoard? _board;
  List<StickyNote> _reminders = const [];
  bool _loading = false;
  bool _failed = false;
  bool _busy = false;
  String? _notice;
  late final Object? _openingContext;
  late final Listenable? _sessionChanges;
  bool _sessionInvalid = false;

  @override
  void initState() {
    super.initState();
    _openingContext = widget.sessionContext?.call();
    _sessionChanges = widget.sessionChanges;
    _sessionChanges?.addListener(_onSessionChanged);
    _load();
  }

  @override
  void didUpdateWidget(StickyNotesScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(_sessionChanges, widget.sessionChanges) ||
        !_sessionMatches) {
      _invalidateSession();
    }
  }

  @override
  void dispose() {
    _sessionChanges?.removeListener(_onSessionChanged);
    super.dispose();
  }

  bool get _sessionMatches =>
      !_sessionInvalid &&
      (widget.sessionActive?.call() ?? true) &&
      (widget.sessionContext == null
          ? _sessionChanges == null
          : _openingContext != null &&
                widget.sessionContext!() == _openingContext);

  void _invalidateSession() {
    if (_sessionInvalid) return;
    setState(() {
      _sessionInvalid = true;
      _board = null;
      _reminders = const [];
      _loading = false;
      _failed = false;
      _busy = false;
      _notice = null;
    });
  }

  void _onSessionChanged() {
    if (mounted && !_sessionMatches) _invalidateSession();
  }

  Future<void> _load() async {
    final repository = widget.repository;
    if (repository == null || !mounted || _loading || !_sessionMatches) return;
    setState(() {
      _loading = true;
      _failed = false;
    });
    try {
      final board = await repository.load();
      if (!mounted || !_sessionMatches) return;
      var reminders = const <StickyNote>[];
      final actions = widget.actions;
      if (!board.offline && actions != null) {
        try {
          reminders = await actions.reminders(widget.aiAccountId!);
        } catch (_) {
          // The page-level reminder slot is subordinate to the board: an
          // unreadable reminder list must not hide confirmed sticky notes.
          reminders = const [];
        }
      }
      if (!mounted || !_sessionMatches) return;
      setState(() {
        _board = board;
        _reminders = reminders;
        _loading = false;
        _failed = false;
      });
    } catch (_) {
      if (!mounted || !_sessionMatches) return;
      setState(() {
        _loading = false;
        _failed = true;
      });
    }
  }

  bool get _canWrite =>
      _sessionMatches &&
      !_busy &&
      _board != null &&
      !_board!.offline &&
      widget.actions != null &&
      widget.repository != null;

  Future<void> _editDue(StickyNote note) async {
    if (!_canWrite) return;
    final value = await showDialog<({DateTime? dueAt, int? offset})>(
      context: context,
      builder: (_) => _DueDialog(note: note),
    );
    if (value == null || !mounted || !_sessionMatches) return;
    setState(() => _busy = true);
    var hostApplied = false;
    try {
      final updated = await widget.actions!.setDue(
        widget.aiAccountId!,
        note.id,
        expectedRevision: note.revision,
        dueAt: value.dueAt,
        utcOffsetMinutes: value.offset,
      );
      hostApplied = true;
      await widget.repository!.applyNote(
        updated,
        boardRevision: updated.boardRevision,
      );
      if (!mounted || !_sessionMatches) return;
      setState(() {
        _replace(note.id, updated);
        _notice = value.dueAt == null
            ? '已清除到期时间。'
            : '到期时间已更新；提醒只在打开本页时出现。';
      });
    } catch (_) {
      if (!mounted || !_sessionMatches) return;
      setState(
        () => _notice = hostApplied
            ? '宿主已更新，但本机缓存写入失败；请联网刷新目标板后再操作。'
            : '修改到期失败，便利贴保持原状态。',
      );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _upgrade(StickyNote note) async {
    if (!_canWrite || note.dueAt == null) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        key: const Key('sticky-upgrade-dialog'),
        title: const Text('升级为正式约定候选？'),
        content: const Text(
          '只会创建 FR-53 约定候选；仍需到提议收件箱确认后才会生效。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('返回'),
          ),
          FilledButton(
            key: const Key('sticky-upgrade-confirm'),
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('创建候选'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted || !_sessionMatches) return;
    setState(() => _busy = true);
    var hostApplied = false;
    try {
      final result = await widget.actions!.upgrade(
        widget.aiAccountId!,
        note.id,
        expectedRevision: note.revision,
      );
      hostApplied = true;
      await widget.repository!.applyNote(
        result.note,
        boardRevision: result.boardRevision,
        removed: true,
      );
      if (!mounted || !_sessionMatches) return;
      setState(() {
        final board = _board;
        if (board != null) {
          final items = [
            for (final item in board.items)
              if (item.id != note.id) item,
          ];
          _board = StickyBoard(
            items: List<StickyNote>.unmodifiable(items),
            boardRevision: result.boardRevision,
            offline: board.offline,
            pendingClear: board.pendingClear,
            pendingClearCount: board.pendingClearCount,
            cachedAt: board.cachedAt,
            conflict: board.conflict,
            syncNotice: board.syncNotice,
          );
        }
        _notice = '已创建约定候选「${result.commitment.title}」，仍要到收件箱确认。';
      });
    } catch (_) {
      if (!mounted || !_sessionMatches) return;
      setState(
        () => _notice = hostApplied
            ? '宿主已创建候选，但本机缓存写入失败；请联网刷新目标板。'
            : '升级失败；便利贴仍在目标板，约定未创建。',
      );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _clearAll() async {
    final repository = widget.repository;
    if (repository == null || _busy || !_sessionMatches) return;
    final offline = _board?.offline ?? false;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        key: const Key('sticky-clear-confirm'),
        title: const Text('清空全部便利贴？'),
        content: Text(
          offline
              ? '当前离线：只记录一条待同步清空，联网后按宿主目标板版本同步。'
                    '不会把其他设备新增的内容当作本地已删除。'
              : '将清空目标板上所有待确认与已确认便利贴，并取消提醒；'
                    '其他设备新增的内容会触发冲突而不会被静默覆盖。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('返回'),
          ),
          FilledButton(
            key: const Key('sticky-clear-confirm-yes'),
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('确认清空'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted || !_sessionMatches) return;
    setState(() => _busy = true);
    try {
      final board = await repository.clearAll();
      if (!mounted || !_sessionMatches) return;
      setState(() {
        _board = board;
        _reminders = const [];
        _notice = board.conflict
            ? (board.syncNotice ?? '清空同步冲突：已拉取宿主最新内容，请核对。')
            : board.pendingClear
            ? '已记录清空待同步；联网后按宿主版本同步。'
            : '宿主已清空便利贴。';
      });
    } catch (_) {
      if (!mounted || !_sessionMatches) return;
      setState(() => _notice = '清空失败；目标板保持原样，请稍后重试。');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _ack(StickyNote note) async {
    if (!_canWrite) return;
    setState(() => _busy = true);
    var hostApplied = false;
    try {
      final updated = await widget.actions!.ackReminder(
        widget.aiAccountId!,
        note.id,
        expectedRevision: note.revision,
      );
      hostApplied = true;
      await widget.repository!.applyNote(
        updated,
        boardRevision: updated.boardRevision,
      );
      if (!mounted || !_sessionMatches) return;
      setState(() {
        _reminders = [
          for (final row in _reminders)
            if (row.id != note.id) row,
        ];
        _replace(note.id, updated);
      });
    } catch (_) {
      if (!mounted || !_sessionMatches) return;
      setState(
        () => _notice = hostApplied
            ? '宿主已确认提醒，但本机缓存写入失败；请联网刷新目标板。'
            : '提醒确认失败；提醒仍在页面上。',
      );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _replace(String id, StickyNote note) {
    final board = _board;
    if (board == null) return;
    _board = StickyBoard(
      items: List<StickyNote>.unmodifiable([
        for (final item in board.items) item.id == id ? note : item,
      ]),
      boardRevision: note.boardRevision,
      offline: board.offline,
      pendingClear: board.pendingClear,
      pendingClearCount: board.pendingClearCount,
      cachedAt: board.cachedAt,
      conflict: board.conflict,
      syncNotice: board.syncNotice,
    );
  }

  @override
  Widget build(BuildContext context) {
    final bound = widget.repository != null;
    return Scaffold(
      appBar: AppBar(
        title: Text(
          widget.aiDisplayName == null
              ? '便利贴'
              : '便利贴 · ${widget.aiDisplayName}',
        ),
        actions: [
          IconButton(
            key: const Key('sticky-refresh'),
            tooltip: '刷新便利贴',
            onPressed: _loading || !bound || !_sessionMatches ? null : _load,
            icon: const Icon(Icons.refresh_rounded),
          ),
        ],
      ),
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: JySpace.md),
          child: _sessionMatches ? _body(context, bound) : _sessionInvalidBody(),
        ),
      ),
    );
  }

  Widget _sessionInvalidBody() => CompanionStatusPanel(
    panelKey: const Key('sticky-session-invalid'),
    icon: Icons.lock_outline_rounded,
    title: '便利贴已清除',
    detail: '登录、锁定或账号已变化；含正文的目标板已关闭，请重新打开页面。',
  );

  Widget _body(BuildContext context, bool bound) {
    if (_loading && _board == null) {
      return const Center(
        key: ValueKey('sticky-loading'),
        child: Padding(
          padding: EdgeInsets.all(JySpace.xl),
          child: JyBusyIndicator(label: '正在读取便利贴'),
        ),
      );
    }
    if (!bound) {
      return CompanionStatusPanel(
        panelKey: const Key('sticky-unbound'),
        tone: StatusTone.offline,
        icon: Icons.sticky_note_2_outlined,
        title: '还没有连接便利贴',
        detail: '目标板保存在宿主；登录并连接后才能读取本账号的便利贴。',
      );
    }
    if (_failed) {
      return CompanionStatusPanel(
        panelKey: const Key('sticky-failed'),
        tone: StatusTone.error,
        icon: Icons.cloud_off_rounded,
        title: '没能读取便利贴',
        detail: '读取失败；损坏或不可用的本机缓存不会被当成空目标板，请手动重试。',
        action: FilledButton.tonal(
          key: const Key('sticky-retry'),
          onPressed: _load,
          child: const Text('手动重试'),
        ),
      );
    }
    final board = _board;
    if (board == null) return const SizedBox.shrink();
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    final items = board.items;
    return RefreshIndicator(
      onRefresh: _load,
      child: ListView(
        padding: EdgeInsets.zero,
        children: [
          if (board.offline) CompanionOfflineBanner(cachedAt: board.cachedAt),
          if (board.pendingClear)
            Padding(
              padding: const EdgeInsets.only(bottom: JySpace.sm),
              child: JySlab(
                key: const Key('sticky-pending-clear'),
                tone: JyTone.raised,
                child: Row(
                  children: [
                    ExcludeSemantics(
                      child: Icon(
                        Icons.sync_problem_outlined,
                        size: 16,
                        color: palette.warning,
                      ),
                    ),
                    const SizedBox(width: JySpace.sm),
                    Expanded(
                      child: Text(
                        '清空待同步 · ${board.pendingClearCount} 项操作；'
                        '联网后按宿主版本幂等同步。',
                        style: text.bodySmall?.copyWith(color: palette.text2),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          if (board.conflict || board.syncNotice != null)
            Padding(
              padding: const EdgeInsets.only(bottom: JySpace.sm),
              child: JyBanner(
                key: const Key('sticky-conflict'),
                kind: JyBannerKind.error,
                message: board.syncNotice ?? '清空同步冲突，已拉取宿主最新内容。',
              ),
            ),
          if (_notice != null)
            Padding(
              padding: const EdgeInsets.only(bottom: JySpace.sm),
              child: JySlab(
                key: const Key('sticky-notice'),
                tone: JyTone.raised,
                child: Text(
                  _notice!,
                  style: text.bodyMedium?.copyWith(color: palette.text2),
                ),
              ),
            ),
          for (final note in _reminders)
            Padding(
              padding: const EdgeInsets.only(bottom: JySpace.sm),
              child: JySlab(
                key: Key('sticky-reminder-${note.id}'),
                tone: JyTone.raised,
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        '到期：${formatCompanionMoment(note.dueAt!)} · ${note.text}',
                        style: text.bodyMedium?.copyWith(color: palette.text1),
                      ),
                    ),
                    const SizedBox(width: JySpace.sm),
                    TextButton(
                      key: Key('sticky-reminder-ack-${note.id}'),
                      onPressed: _canWrite ? () => _ack(note) : null,
                      child: const Text('知道了'),
                    ),
                  ],
                ),
              ),
            ),
          const CompanionHint(
            '这里只放已确认的便利贴。候选仍在提议收件箱；未确认不上目标板、'
            '不提醒。提醒只在打开本页时作为页面位点出现，不是系统通知。',
          ),
          Padding(
            padding: const EdgeInsets.only(bottom: JySpace.sm),
            child: Text(
              '已确认 ${items.length} 条 · 目标板版本 ${board.boardRevision}',
              key: const Key('sticky-counts'),
              style: text.bodySmall?.copyWith(color: palette.text3),
            ),
          ),
          if (items.isEmpty)
            CompanionStatusPanel(
              panelKey: const Key('sticky-empty'),
              icon: Icons.sticky_note_2_outlined,
              title: '目标板还是空的',
              detail: board.offline
                  ? '本机缓存里没有已确认便利贴；连上宿主后再确认一次。'
                  : '她提议的便利贴会先进入收件箱；你确认后才会出现在这里和聊天顶部。',
            )
          else
            for (final note in items)
              Padding(
                padding: const EdgeInsets.only(bottom: JySpace.md),
                child: Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 720),
                    child: JySlab(
                      key: Key('sticky-note-${note.id}'),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              _KindPill(kind: note.kind),
                              const Spacer(),
                              Text(
                                formatCompanionMoment(note.createdAt),
                                style: text.bodySmall?.copyWith(
                                  color: palette.text3,
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: JySpace.sm),
                          Text(
                            note.text,
                            style: text.titleMedium?.copyWith(
                              color: palette.text1,
                            ),
                          ),
                          if (note.dueAt != null)
                            Padding(
                              padding: const EdgeInsets.only(top: JySpace.xs),
                              child: Text(
                                '到期：${formatCompanionMoment(note.dueAt!)}',
                                style: text.bodySmall?.copyWith(
                                  color: palette.text2,
                                ),
                              ),
                            ),
                          Padding(
                            padding: const EdgeInsets.only(top: JySpace.xs),
                            child: Text(
                              '来源：本人与自有 AI 的私聊 · '
                              '${note.sourceMessageIds.length} 条消息',
                              style: text.bodySmall?.copyWith(
                                color: palette.text3,
                              ),
                            ),
                          ),
                          const SizedBox(height: JySpace.sm),
                          Wrap(
                            spacing: JySpace.sm,
                            runSpacing: JySpace.xs,
                            children: [
                              TextButton(
                                key: Key('sticky-edit-due-${note.id}'),
                                onPressed: _canWrite
                                    ? () => _editDue(note)
                                    : null,
                                child: const Text('修改到期'),
                              ),
                              if (note.dueAt != null)
                                TextButton(
                                  key: Key('sticky-upgrade-${note.id}'),
                                  onPressed: _canWrite
                                      ? () => _upgrade(note)
                                      : null,
                                  child: const Text('升级为约定候选'),
                                ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
          Padding(
            padding: const EdgeInsets.only(top: JySpace.sm),
            child: Center(
              child: FilledButton.tonalIcon(
                key: const Key('sticky-clear-all'),
                onPressed: _busy || !_sessionMatches ? null : _clearAll,
                icon: const Icon(Icons.delete_sweep_outlined),
                label: Text(board.pendingClear ? '清空待同步' : '一键清空'),
              ),
            ),
          ),
          const SizedBox(height: JySpace.xxl),
        ],
      ),
    );
  }
}

class _KindPill extends StatelessWidget {
  const _KindPill({required this.kind});

  final StickyKind kind;

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: JySpace.sm,
        vertical: JySpace.xs,
      ),
      decoration: BoxDecoration(
        color: palette.emberSoft,
        borderRadius: BorderRadius.circular(JyRadius.sm),
      ),
      child: Text(
        kind.label,
        style: Theme.of(
          context,
        ).textTheme.bodySmall?.copyWith(color: palette.onEmberSoft),
      ),
    );
  }
}

class _DueDialog extends StatefulWidget {
  const _DueDialog({required this.note});

  final StickyNote note;

  @override
  State<_DueDialog> createState() => _DueDialogState();
}

class _DueDialogState extends State<_DueDialog> {
  late final TextEditingController _controller;
  String? _error;

  @override
  void initState() {
    super.initState();
    final due = widget.note.dueAt?.toLocal();
    _controller = TextEditingController(
      text: due == null ? '' : _formatInput(due),
    );
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _save() {
    final raw = _controller.text.trim();
    final normalized = raw.replaceFirst(' ', 'T');
    final parsed = DateTime.tryParse(normalized);
    if (parsed == null) {
      setState(() => _error = '请输入本地时间，例如 2026-12-06 18:30');
      return;
    }
    final local = DateTime(
      parsed.year,
      parsed.month,
      parsed.day,
      parsed.hour,
      parsed.minute,
    );
    Navigator.pop<({DateTime? dueAt, int? offset})>(
      context,
      (
        dueAt: local.toUtc(),
        offset: local.timeZoneOffset.inMinutes,
      ),
    );
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    key: const Key('sticky-edit-due-dialog'),
    title: const Text('设置到期时间'),
    content: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '留空或点「清除到期」表示不提醒。页面提醒按设备本地时间显示。',
          style: Theme.of(context).textTheme.bodySmall,
        ),
        const SizedBox(height: 12),
        TextField(
          key: const Key('sticky-due-input'),
          controller: _controller,
          keyboardType: TextInputType.datetime,
          decoration: InputDecoration(
            labelText: '本地时间',
            hintText: '2026-12-06 18:30',
            errorText: _error,
          ),
        ),
      ],
    ),
    actions: [
      TextButton(
        key: const Key('sticky-due-clear'),
        onPressed: () => Navigator.pop<({DateTime? dueAt, int? offset})>(
          context,
          (dueAt: null, offset: null),
        ),
        child: const Text('清除到期'),
      ),
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      FilledButton(
        key: const Key('sticky-due-save'),
        onPressed: _save,
        child: const Text('保存'),
      ),
    ],
  );

  static String _formatInput(DateTime local) {
    String two(int value) => value.toString().padLeft(2, '0');
    return '${local.year}-${two(local.month)}-${two(local.day)} '
        '${two(local.hour)}:${two(local.minute)}';
  }
}