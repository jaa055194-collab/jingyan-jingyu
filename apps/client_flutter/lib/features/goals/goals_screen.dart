import 'package:material_ui/material_ui.dart';

import '../../app/status_panel.dart';
import '../../net/goals_api.dart';
import '../../ui/ui.dart';

/// One selectable goal subject in the create sheet: the owner themself or one
/// active AI account the owner operates.
final class GoalSubject {
  const GoalSubject({required this.accountId, required this.displayName});
  final String accountId;
  final String displayName;
}

/// Creates one goal through the host authority (never a local draft).
typedef GoalCreator = Future<GoalSummary> Function({
  required String subjectAccountId,
  required String title,
  String? note,
  required int utcOffsetMinutes,
});

/// Archives/unarchives one goal through the host authority.
typedef GoalArchiver = Future<GoalSummary> Function(
  String goalId,
  bool archived,
);

/// CR-06 共同目标（每日习惯打卡）页面。
///
/// 数据全部来自宿主回执：streak、当日状态与 3/7/30 天徽章只在服务端连续
/// 天数基础上推导，不写本地假数据。写操作只在显式点击后发起一次，失败不
/// 自动重试；打卡成功后先等宿主回执再更新页面。本片不含 AI 教练提醒、每周
/// 复盘、目标拆解到日程或系统通知，这些缺口在 UI 上如实说明。
class GoalsScreen extends StatefulWidget {
  const GoalsScreen({
    super.key,
    this.loadGoals,
    this.loadSubjects,
    this.createGoal,
    this.setArchived,
    this.checkIn,
    this.undoCheck,
    this.ownAccountId,
    this.sessionContext,
    this.sessionChanges,
  });

  /// Host-backed readers/writers. When absent the screen shows an honest
  /// unbound state instead of inventing targets.
  final Future<List<GoalSummary>> Function()? loadGoals;
  final Future<List<GoalSubject>> Function()? loadSubjects;
  final GoalCreator? createGoal;
  final GoalArchiver? setArchived;
  final Future<GoalCheckResult> Function(String goalId)? checkIn;
  final Future<GoalUndoResult> Function(String goalId)? undoCheck;

  /// The signed-in human account id, used to split 「我的目标」 from AI goals.
  final String? ownAccountId;

  /// A non-null runtime identity for this authenticated, unlocked session.
  /// The shell notifies on changes so a transient lock clears previously
  /// loaded goals instead of showing them inside a different session.
  final Object? Function()? sessionContext;
  final Listenable? sessionChanges;

  @override
  State<GoalsScreen> createState() => _GoalsScreenState();
}

class _GoalsScreenState extends State<GoalsScreen> {
  List<GoalSummary>? _goals;
  bool _loading = false;
  bool _failed = false;
  final Set<String> _busyGoals = {};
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
  void didUpdateWidget(GoalsScreen oldWidget) {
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
      (widget.sessionContext == null
          ? _sessionChanges == null
          : _openingContext != null &&
                widget.sessionContext!() == _openingContext);

  void _invalidateSession() {
    if (_sessionInvalid) return;
    setState(() {
      _sessionInvalid = true;
      _goals = null;
      _loading = false;
      _failed = false;
      _busyGoals.clear();
      _notice = null;
    });
  }

  void _onSessionChanged() {
    if (mounted && !_sessionMatches) _invalidateSession();
  }

  Future<void> _load() async {
    if (!mounted || !_sessionMatches || _loading) return;
    final load = widget.loadGoals;
    if (load == null) return;
    setState(() {
      _loading = true;
      _failed = false;
      _goals = null;
      _notice = null;
    });
    try {
      final loaded = await load();
      if (!mounted || !_sessionMatches) return;
      setState(() {
        _goals = List<GoalSummary>.unmodifiable(loaded);
        _loading = false;
      });
    } catch (_) {
      if (!mounted || !_sessionMatches) return;
      setState(() {
        _loading = false;
        _failed = true;
      });
    }
  }

  void _upsert(GoalSummary goal) {
    final current = _goals;
    if (current == null) return;
    final next = current.toList();
    final index = next.indexWhere((row) => row.id == goal.id);
    if (index >= 0) {
      next[index] = goal;
    } else {
      next.add(goal);
    }
    _goals = List<GoalSummary>.unmodifiable(next);
  }

  Future<void> _checkIn(GoalSummary goal) async {
    final action = widget.checkIn;
    if (action == null || goal.archived || _busyGoals.isNotEmpty) return;
    setState(() {
      _busyGoals.add(goal.id);
      _notice = null;
    });
    try {
      final receipt = await action(goal.id);
      if (!mounted || !_sessionMatches) return;
      setState(() {
        _upsert(receipt.goal);
        _notice = receipt.duplicate
            ? '宿主确认 ${receipt.goal.checkDay} 已打卡，未重复记录。'
            : '宿主已记录 ${receipt.goal.checkDay} 打卡。';
      });
    } catch (_) {
      if (!mounted || !_sessionMatches) return;
      setState(() => _notice = '打卡失败，宿主未记录；请稍后手动重试。');
    } finally {
      if (mounted) setState(() => _busyGoals.remove(goal.id));
    }
  }

  Future<void> _undo(GoalSummary goal) async {
    final action = widget.undoCheck;
    if (action == null || _busyGoals.isNotEmpty) return;
    setState(() {
      _busyGoals.add(goal.id);
      _notice = null;
    });
    try {
      final receipt = await action(goal.id);
      if (!mounted || !_sessionMatches) return;
      setState(() {
        _upsert(receipt.goal);
        _notice = receipt.removed
            ? '宿主已撤销 ${receipt.goal.checkDay} 打卡。'
            : '宿主确认 ${receipt.goal.checkDay} 本来没有打卡记录。';
      });
    } catch (_) {
      if (!mounted || !_sessionMatches) return;
      setState(() => _notice = '撤销失败，宿主未更改打卡记录。');
    } finally {
      if (mounted) setState(() => _busyGoals.remove(goal.id));
    }
  }

  Future<void> _toggleArchived(GoalSummary goal) async {
    final action = widget.setArchived;
    if (action == null || _busyGoals.isNotEmpty) return;
    final archive = !goal.archived;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        key: const Key('goal-archive-dialog'),
        title: Text(archive ? '归档这个目标？' : '取消归档？'),
        content: Text(
          archive ? '归档后不能再打卡，历史记录保留；可随时取消归档。' : '取消归档后可继续每日打卡；历史记录不受影响。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const Key('goal-archive-confirm'),
            onPressed: () => Navigator.pop(dialogContext, true),
            child: Text(archive ? '确认归档' : '确认取消归档'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted || !_sessionMatches) return;
    setState(() {
      _busyGoals.add(goal.id);
      _notice = null;
    });
    try {
      final updated = await action(goal.id, archive);
      if (!mounted || !_sessionMatches) return;
      setState(() {
        _upsert(updated);
        _notice = archive ? '宿主已归档该目标。' : '宿主已取消归档。';
      });
    } catch (_) {
      if (!mounted || !_sessionMatches) return;
      setState(() => _notice = archive ? '归档失败，目标保持原状态。' : '取消归档失败，目标保持原状态。');
    } finally {
      if (mounted) setState(() => _busyGoals.remove(goal.id));
    }
  }

  Future<void> _openCreate() async {
    final create = widget.createGoal;
    if (create == null || !_sessionMatches) return;
    final created = await showJySheet<GoalSummary>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => _CreateGoalSheet(
        ownAccountId: widget.ownAccountId,
        loadSubjects: widget.loadSubjects,
        createGoal: create,
      ),
    );
    if (created == null || !mounted || !_sessionMatches) return;
    setState(() {
      _upsert(created);
      _notice = '宿主已创建目标「${created.title}」。';
    });
  }

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    final bound = widget.loadGoals != null;
    if (!_sessionMatches) {
      return Scaffold(
        appBar: AppBar(title: const Text('共同目标')),
        body: SafeArea(
          child: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(JySpace.xl),
              child: StatusPanel(
                key: const Key('goals-session-invalid'),
                icon: Icons.lock_outline_rounded,
                title: '目标已清除',
                detail: '登录、锁定或账号已变化；目标信息已清除，请重新打开页面。',
              ),
            ),
          ),
        ),
      );
    }
    return Scaffold(
      appBar: AppBar(
        title: const Text('共同目标'),
        actions: [
          IconButton(
            key: const Key('goals-refresh'),
            tooltip: '刷新目标',
            onPressed: _loading || !bound ? null : _load,
            icon: const Icon(Icons.refresh_rounded),
          ),
        ],
      ),
      floatingActionButton: widget.createGoal == null
          ? null
          : FloatingActionButton.extended(
              key: const Key('goals-create'),
              onPressed: _loading ? null : _openCreate,
              icon: const Icon(Icons.add_rounded),
              label: const Text('新建目标'),
            ),
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: JySpace.md),
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.symmetric(vertical: JySpace.sm),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        _loading
                            ? '正在读取宿主目标…'
                            : '目标与打卡以宿主为准；下拉或点右上角刷新重新读取（无自动重试）。',
                        style: text.bodySmall?.copyWith(color: palette.text3),
                      ),
                    ),
                  ],
                ),
              ),
              Expanded(child: _body(context, bound, text)),
            ],
          ),
        ),
      ),
    );
  }

  Widget _body(BuildContext context, bool bound, TextTheme text) {
    final palette = JyPalette.of(context);
    final Widget child;
    if (_loading) {
      child = Center(
        key: const ValueKey('goals-loading'),
        child: const Padding(
          padding: EdgeInsets.all(JySpace.xl),
          child: JyBusyIndicator(label: '正在读取目标'),
        ),
      );
    } else if (!bound) {
      child = Center(
        key: const ValueKey('goals-unbound-state'),
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(JySpace.xl),
          child: StatusPanel(
            key: const Key('goals-unbound'),
            tone: StatusTone.offline,
            icon: Icons.link_off_rounded,
            title: '还没有连接宿主',
            detail: '共同目标需要接入宿主连接后显示；离线时不创建、不打卡、不推断进度。',
          ),
        ),
      );
    } else if (_failed) {
      child = Center(
        key: const ValueKey('goals-failed'),
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(JySpace.xl),
          child: StatusPanel(
            tone: StatusTone.error,
            icon: Icons.cloud_off_rounded,
            title: '没能读取目标',
            detail: '读取失败，请稍后重试；不会自动重试。',
            action: FilledButton.tonal(
              key: const Key('goals-retry'),
              style: FilledButton.styleFrom(
                backgroundColor: palette.signalSoft,
                foregroundColor: palette.onSignalSoft,
              ),
              onPressed: _load,
              child: const Text('手动重试'),
            ),
          ),
        ),
      );
    } else {
      child = KeyedSubtree(
        key: const ValueKey('goals-content'),
        child: _content(context, text),
      );
    }
    return JySwitcher(child: child);
  }

  Widget _content(BuildContext context, TextTheme text) {
    final palette = JyPalette.of(context);
    final goals = _goals ?? const <GoalSummary>[];
    final ownId = widget.ownAccountId;
    final ownGoals = ownId == null
        ? goals
        : [
            for (final goal in goals)
              if (goal.subjectAccountId == ownId) goal,
          ];
    final aiGroups = <String, List<GoalSummary>>{};
    if (ownId != null) {
      for (final goal in goals) {
        if (goal.subjectAccountId == ownId) continue;
        (aiGroups[goal.subjectAccountId] ??= <GoalSummary>[]).add(goal);
      }
    }
    final notice = _notice;
    final children = <Widget>[
      Padding(
        padding: const EdgeInsets.only(bottom: JySpace.sm),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.only(top: 1),
              child: ExcludeSemantics(
                child: Icon(
                  Icons.info_outline_rounded,
                  size: 16,
                  color: palette.text3,
                ),
              ),
            ),
            const SizedBox(width: JySpace.sm),
            Expanded(
              child: Text(
                '仅每日目标；徽章只按宿主连续天数推导。本片不含 AI 教练提醒、'
                '每周复盘、日程拆解或系统通知。',
                key: const Key('goals-live-note'),
                style: text.bodySmall?.copyWith(color: palette.text3),
              ),
            ),
          ],
        ),
      ),
      if (notice != null)
        Padding(
          padding: const EdgeInsets.only(bottom: JySpace.sm),
          child: JySlab(
            key: const Key('goals-notice'),
            tone: JyTone.raised,
            child: Text(
              notice,
              style: text.bodyMedium?.copyWith(color: palette.text2),
            ),
          ),
        ),
    ];
    if (goals.isEmpty) {
      children.add(
        Padding(
          padding: const EdgeInsets.only(top: JySpace.xl),
          child: StatusPanel(
            key: const Key('goals-empty'),
            icon: Icons.flag_outlined,
            title: '还没有目标',
            detail: widget.createGoal == null
                ? '宿主连接不可用，创建入口暂不可用。'
                : '创建第一个每日目标，和你的 AI 一起坚持。',
            action: widget.createGoal == null
                ? null
                : FilledButton(
                    key: const Key('goals-empty-create'),
                    onPressed: _openCreate,
                    child: const Text('新建目标'),
                  ),
          ),
        ),
      );
    } else {
      children.add(const JySectionHeader(title: '我的目标'));
      if (ownGoals.isEmpty) {
        children.add(_emptyCard(context, '还没有自己的目标。'));
      } else {
        for (var i = 0; i < ownGoals.length; i++) {
          final goal = ownGoals[i];
          children.add(
            Padding(
              padding: const EdgeInsets.only(bottom: JySpace.md),
              child: JyEntrance(
                index: i,
                child: _GoalCard(
                  key: ValueKey('goal-card-${goal.id}'),
                  goal: goal,
                  busy: _busyGoals.contains(goal.id),
                  actionsEnabled: _busyGoals.isEmpty,
                  onCheckIn: widget.checkIn == null
                      ? null
                      : () => _checkIn(goal),
                  onUndo: widget.undoCheck == null ? null : () => _undo(goal),
                  onToggleArchived: widget.setArchived == null
                      ? null
                      : () => _toggleArchived(goal),
                ),
              ),
            ),
          );
        }
      }
      for (final group in aiGroups.entries) {
        children.add(const SizedBox(height: JySpace.sm));
        children.add(
          JySectionHeader(
            title: '她的目标 · ${group.value.first.subjectDisplayName}',
          ),
        );
        for (var i = 0; i < group.value.length; i++) {
          final goal = group.value[i];
          children.add(
            Padding(
              padding: const EdgeInsets.only(bottom: JySpace.md),
              child: JyEntrance(
                index: i,
                child: _GoalCard(
                  key: ValueKey('goal-card-${goal.id}'),
                  goal: goal,
                  busy: _busyGoals.contains(goal.id),
                  actionsEnabled: _busyGoals.isEmpty,
                  onCheckIn: widget.checkIn == null
                      ? null
                      : () => _checkIn(goal),
                  onUndo: widget.undoCheck == null ? null : () => _undo(goal),
                  onToggleArchived: widget.setArchived == null
                      ? null
                      : () => _toggleArchived(goal),
                ),
              ),
            ),
          );
        }
      }
      children.add(const SizedBox(height: JySpace.xxl));
    }
    return RefreshIndicator(
      onRefresh: _load,
      child: ListView(
        padding: EdgeInsets.zero,
        children: [
          for (final child in children)
            Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 720),
                child: child,
              ),
            ),
        ],
      ),
    );
  }

  Widget _emptyCard(BuildContext context, String message) {
    final palette = JyPalette.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: JySpace.md),
      child: JySlab(
        tone: JyTone.raised,
        child: Row(
          children: [
            ExcludeSemantics(
              child: Icon(
                Icons.info_outline_rounded,
                size: 18,
                color: palette.text3,
              ),
            ),
            const SizedBox(width: JySpace.sm),
            Expanded(
              child: Text(
                message,
                style: Theme.of(context).textTheme.bodyMedium
                    ?.copyWith(color: palette.text2),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// One goal card: server-projected title/note, streak, recent days, badges and
/// the explicit check/undo/archive controls. Every control is inert while a
/// write is in flight, and none of them invents progress before the receipt.
class _GoalCard extends StatelessWidget {
  const _GoalCard({
    super.key,
    required this.goal,
    required this.busy,
    required this.actionsEnabled,
    this.onCheckIn,
    this.onUndo,
    this.onToggleArchived,
  });

  final GoalSummary goal;
  final bool busy;
  final bool actionsEnabled;
  final VoidCallback? onCheckIn;
  final VoidCallback? onUndo;
  final VoidCallback? onToggleArchived;

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    final note = goal.note;
    return JySlab(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Text(
                  goal.title,
                  key: Key('goal-title-${goal.id}'),
                  style: text.titleMedium?.copyWith(color: palette.text1),
                ),
              ),
              if (goal.archived)
                Padding(
                  padding: const EdgeInsets.only(left: JySpace.sm),
                  child: _GoalPill(
                    key: Key('goal-archived-${goal.id}'),
                    label: '已归档',
                  ),
                ),
            ],
          ),
          if (note != null && note.trim().isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: JySpace.xs),
              child: Text(
                note,
                key: Key('goal-note-${goal.id}'),
                style: text.bodyMedium?.copyWith(color: palette.text2),
              ),
            ),
          Padding(
            padding: const EdgeInsets.only(top: JySpace.sm),
            child: Text(
              '连续 ${goal.currentStreak} 天 · 最佳 ${goal.bestStreak} 天',
              key: Key('goal-streak-${goal.id}'),
              style: text.bodySmall?.copyWith(
                color: palette.text2,
                fontFeatures: JyTypography.tabularFigures,
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.only(top: JySpace.sm),
            child: Row(
              children: [
                for (final day in goal.recentDays)
                  Expanded(
                    child: Column(
                      key: Key('goal-day-${goal.id}-${day.day}'),
                      children: [
                        Icon(
                          day.checked
                              ? Icons.check_circle_rounded
                              : Icons.radio_button_unchecked,
                          key: Key('goal-day-icon-${goal.id}-${day.day}'),
                          size: 20,
                          color: day.checked ? palette.signal : palette.text3,
                        ),
                        Text(
                          day.day.substring(5),
                          style: text.bodySmall?.copyWith(
                            color: palette.text3,
                            fontFeatures: JyTypography.tabularFigures,
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
          if (goal.earnedBadges.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: JySpace.sm),
              child: Wrap(
                spacing: JySpace.xs,
                runSpacing: JySpace.xs,
                children: [
                  for (final threshold in goal.earnedBadges)
                    _GoalPill(
                      key: Key('goal-badge-${goal.id}-$threshold'),
                      label: '$threshold 天徽章',
                      icon: Icons.emoji_events_outlined,
                    ),
                ],
              ),
            ),
          Padding(
            padding: const EdgeInsets.only(top: JySpace.md),
            child: Row(
              children: [
                if (busy)
                  Padding(
                    padding: const EdgeInsets.only(right: JySpace.sm),
                    child: SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: palette.signal,
                      ),
                    ),
                  ),
                Expanded(
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: _primaryAction(context),
                  ),
                ),
                TextButton(
                  key: Key('goal-archive-${goal.id}'),
                  onPressed: actionsEnabled ? onToggleArchived : null,
                  child: Text(goal.archived ? '取消归档' : '归档'),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _primaryAction(BuildContext context) {
    if (goal.archived) {
      return Text(
        '已归档，不再打卡',
        key: Key('goal-archived-hint-${goal.id}'),
        style: Theme.of(context).textTheme.bodySmall
            ?.copyWith(color: JyPalette.of(context).text3),
      );
    }
    if (goal.checkedToday) {
      return Wrap(
        spacing: JySpace.sm,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Text(
            '今日已打卡',
            key: Key('goal-checked-${goal.id}'),
            style: Theme.of(context).textTheme.bodyMedium
                ?.copyWith(color: JyPalette.of(context).text2),
          ),
          TextButton(
            key: Key('goal-undo-${goal.id}'),
            onPressed: actionsEnabled ? onUndo : null,
            child: const Text('撤销今日打卡'),
          ),
        ],
      );
    }
    return FilledButton.tonalIcon(
      key: Key('goal-check-${goal.id}'),
      onPressed: actionsEnabled ? onCheckIn : null,
      icon: const Icon(Icons.check_rounded, size: 18),
      label: const Text('今日打卡'),
    );
  }
}

/// Small v2-design pill used for the archived marker and earned badges. It is
/// plain theme text (not a Material [Chip]) so it follows the app text style
/// and stays readable in the harness renders.
class _GoalPill extends StatelessWidget {
  const _GoalPill({super.key, required this.label, this.icon});

  final String label;
  final IconData? icon;

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    final icon = this.icon;
    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: JySpace.sm,
        vertical: JySpace.xs,
      ),
      decoration: BoxDecoration(
        color: palette.emberSoft,
        borderRadius: BorderRadius.circular(JyRadius.sm),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            ExcludeSemantics(
              child: Icon(icon, size: 16, color: palette.onEmberSoft),
            ),
            const SizedBox(width: JySpace.xs),
          ],
          Text(
            label,
            style: Theme.of(context).textTheme.bodySmall
                ?.copyWith(color: palette.onEmberSoft),
          ),
        ],
      ),
    );
  }
}

/// Create sheet. The subject list and the timezone offset are explicit; nothing
/// is submitted until the user taps the single submit button, and no local
/// draft is treated as a created goal.
class _CreateGoalSheet extends StatefulWidget {
  const _CreateGoalSheet({
    required this.ownAccountId,
    required this.loadSubjects,
    required this.createGoal,
  });

  final String? ownAccountId;
  final Future<List<GoalSubject>> Function()? loadSubjects;
  final GoalCreator createGoal;

  @override
  State<_CreateGoalSheet> createState() => _CreateGoalSheetState();
}

class _CreateGoalSheetState extends State<_CreateGoalSheet> {
  final _title = TextEditingController();
  final _note = TextEditingController();
  final _utcOffsetMinutes = DateTime.now().timeZoneOffset.inMinutes;
  List<GoalSubject>? _subjects;
  bool _subjectsFailed = false;
  String? _subjectAccountId;
  String? _titleError;
  String? _noteError;
  String? _submitError;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    _subjectAccountId = widget.ownAccountId;
    final load = widget.loadSubjects;
    if (load == null) {
      _subjects = const [];
    } else {
      _loadSubjects(load);
    }
  }

  Future<void> _loadSubjects(Future<List<GoalSubject>> Function() load) async {
    try {
      final loaded = await load();
      if (!mounted) return;
      setState(() {
        _subjects = List<GoalSubject>.unmodifiable(loaded);
        _subjectsFailed = false;
        final current = _subjectAccountId;
        if (current == null ||
            (current != widget.ownAccountId &&
                !_subjects!.any((row) => row.accountId == current))) {
          _subjectAccountId = widget.ownAccountId;
        }
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _subjects = const [];
        _subjectsFailed = true;
      });
    }
  }

  @override
  void dispose() {
    _title.dispose();
    _note.dispose();
    super.dispose();
  }

  static String offsetLabel(int minutes) {
    final sign = minutes < 0 ? '-' : '+';
    final total = minutes.abs();
    final hours = (total ~/ 60).toString().padLeft(2, '0');
    final mins = (total % 60).toString().padLeft(2, '0');
    return 'UTC$sign$hours:$mins';
  }

  bool _validate() {
    final title = _title.text.trim();
    final note = _note.text.trim();
    setState(() {
      _titleError = title.isEmpty
          ? '请输入目标标题'
          : title.length > GoalSummary.maxTitleLength
          ? '标题不能超过 ${GoalSummary.maxTitleLength} 个字符'
          : null;
      _noteError = note.length > GoalSummary.maxNoteLength
          ? '备注不能超过 ${GoalSummary.maxNoteLength} 个字符'
          : null;
      _submitError = null;
    });
    return _titleError == null && _noteError == null;
  }

  Future<void> _submit() async {
    if (_saving || !_validate()) return;
    final subject = _subjectAccountId;
    if (subject == null) {
      setState(() => _submitError = '未登录或缺少目标主体，无法创建。');
      return;
    }
    setState(() {
      _saving = true;
      _submitError = null;
    });
    try {
      final created = await widget.createGoal(
        subjectAccountId: subject,
        title: _title.text.trim(),
        note: _note.text.trim(),
        utcOffsetMinutes: _utcOffsetMinutes,
      );
      if (!mounted) return;
      Navigator.of(context).pop(created);
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _submitError = '创建失败，未保存；请检查连接后重试。';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    final subjects = _subjects;
    final loadingSubjects = subjects == null;
    final offset = offsetLabel(_utcOffsetMinutes);
    return Padding(
      padding: EdgeInsets.only(
        left: JySpace.lg,
        right: JySpace.lg,
        top: JySpace.lg,
        bottom: MediaQuery.viewInsetsOf(context).bottom + JySpace.lg,
      ),
      child: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              '新建共同目标',
              style: text.titleLarge?.copyWith(color: palette.text1),
            ),
            const SizedBox(height: JySpace.xs),
            Text(
              '每日目标。打卡日由宿主按创建时提交的时区偏移计算，跨时区旅行不会重算。',
              style: text.bodySmall?.copyWith(color: palette.text3),
            ),
            const SizedBox(height: JySpace.md),
            if (loadingSubjects)
              Text(
                '正在读取可选的 AI 主体…',
                key: const Key('goal-create-subjects-loading'),
                style: text.bodySmall?.copyWith(color: palette.text3),
              )
            else ...[
              DropdownButtonFormField<String>(
                key: const Key('goal-create-subject'),
                initialValue: _subjectAccountId,
                decoration: const InputDecoration(
                  labelText: '目标主体',
                  border: OutlineInputBorder(),
                ),
                items: [
                  if (widget.ownAccountId != null)
                    DropdownMenuItem(
                      key: const Key('goal-create-subject-self'),
                      value: widget.ownAccountId,
                      child: const Text('我自己（当前账号）'),
                    ),
                  for (final subject in subjects)
                    DropdownMenuItem(
                      key: Key('goal-create-subject-${subject.accountId}'),
                      value: subject.accountId,
                      child: Text(subject.displayName),
                    ),
                ],
                onChanged: _saving
                    ? null
                    : (value) => setState(() => _subjectAccountId = value),
              ),
              if (_subjectsFailed)
                Padding(
                  padding: const EdgeInsets.only(top: JySpace.xs),
                  child: Text(
                    'AI 主体列表读取失败；可先创建「我自己」的目标，稍后重试。',
                    key: const Key('goal-create-subjects-failed'),
                    style: text.bodySmall?.copyWith(color: palette.danger),
                  ),
                ),
            ],
            const SizedBox(height: JySpace.md),
            TextField(
              key: const Key('goal-create-title'),
              controller: _title,
              enabled: !_saving,
              maxLength: GoalSummary.maxTitleLength,
              decoration: InputDecoration(
                labelText: '标题',
                hintText: '例如：每日晨跑 20 分钟',
                border: const OutlineInputBorder(),
                errorText: _titleError,
              ),
            ),
            const SizedBox(height: JySpace.sm),
            TextField(
              key: const Key('goal-create-note'),
              controller: _note,
              enabled: !_saving,
              maxLength: GoalSummary.maxNoteLength,
              maxLines: 3,
              decoration: InputDecoration(
                labelText: '备注（可选）',
                border: const OutlineInputBorder(),
                errorText: _noteError,
              ),
            ),
            const SizedBox(height: JySpace.xs),
            Text(
              '时区偏移（创建时固定）：$offset',
              key: const Key('goal-create-offset'),
              style: text.bodySmall?.copyWith(color: palette.text2),
            ),
            const SizedBox(height: JySpace.xs),
            Text(
              '本机当前偏移由系统提供并显式提交；宿主只按此偏移计算每日打卡日，'
              '不推断、不自动跟随旅行改时区。',
              style: text.bodySmall?.copyWith(color: palette.text3),
            ),
            if (_submitError != null)
              Padding(
                padding: const EdgeInsets.only(top: JySpace.sm),
                child: Text(
                  _submitError!,
                  key: const Key('goal-create-error'),
                  style: text.bodyMedium?.copyWith(color: palette.danger),
                ),
              ),
            const SizedBox(height: JySpace.md),
            FilledButton(
              key: const Key('goal-create-submit'),
              onPressed: _saving ? null : _submit,
              child: _saving
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Text('创建目标'),
            ),
          ],
        ),
      ),
    );
  }
}
