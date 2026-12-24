import 'package:material_ui/material_ui.dart';

import '../../app/status_panel.dart';
import '../../net/companion_api.dart';
import '../../ui/ui.dart';
import 'companion_common.dart';

/// FR-53「约定、日程与提醒」页面。
///
/// 约定以服务端数据库为准：候选必须经提议收件箱确认；已确认约定可完成/取消。
/// 提醒默认「当天 09:00 + 提前 3 天」，只在页面内展示（系统通知仍是缺口）。
class ScheduleScreen extends StatefulWidget {
  const ScheduleScreen({
    super.key,
    this.api,
    this.aiAccountId,
    this.aiDisplayName,
    this.sessionContext,
    this.sessionChanges,
  });

  final CompanionApi? api;
  final String? aiAccountId;
  final String? aiDisplayName;
  final Object? Function()? sessionContext;
  final Listenable? sessionChanges;

  @override
  State<ScheduleScreen> createState() => _ScheduleScreenState();
}

class _ScheduleScreenState extends State<ScheduleScreen> {
  List<Commitment>? _commitments;
  List<DueReminder>? _due;
  bool _loading = false;
  bool _failed = false;
  bool _fromCache = false;
  DateTime? _cachedAt;
  String? _notice;
  bool _busy = false;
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
  void didUpdateWidget(ScheduleScreen oldWidget) {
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
      _commitments = null;
      _due = null;
      _loading = false;
      _failed = false;
      _notice = null;
    });
  }

  void _onSessionChanged() {
    if (mounted && !_sessionMatches) _invalidateSession();
  }

  Future<void> _load() async {
    final api = widget.api;
    final aiId = widget.aiAccountId;
    if (api == null || aiId == null || !mounted || _loading ||
        !_sessionMatches) {
      return;
    }
    setState(() {
      _loading = true;
      _failed = false;
    });
    try {
      final commitments = await api.commitments(aiId);
      final commitmentsFromCache = api.fromCache;
      final cachedAt = api.cachedAt;
      final due = await api.dueReminders(aiId);
      if (!mounted || !_sessionMatches) return;
      setState(() {
        _commitments = commitments;
        _due = due;
        _fromCache = commitmentsFromCache || api.fromCache;
        _cachedAt = cachedAt ?? api.cachedAt;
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

  Future<void> _createCommitment() async {
    final api = widget.api;
    final aiId = widget.aiAccountId;
    if (api == null || aiId == null || _busy || _fromCache || !_sessionMatches) {
      return;
    }
    final created = await showJySheet<Commitment>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => _CreateCommitmentSheet(
        aiDisplayName: widget.aiDisplayName,
        create: api.createCommitment,
        aiAccountId: aiId,
      ),
    );
    if (created == null || !mounted || !_sessionMatches) return;
    setState(() => _notice = '宿主已创建约定「${created.title}」。');
    await _load();
  }

  Future<void> _transition(Commitment commitment, String status, String done) async {
    final api = widget.api;
    final aiId = widget.aiAccountId;
    if (api == null || aiId == null || _busy || !_sessionMatches) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        key: Key('commitment-$status-dialog'),
        title: Text(done == '完成' ? '标记为已完成？' : '取消这个约定？'),
        content: Text(done == '完成' ? '完成后提醒会停止；记录保留。' : '取消后不再提醒；记录保留但不能再恢复。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('返回'),
          ),
          FilledButton(
            key: Key('commitment-$status-confirm'),
            onPressed: () => Navigator.pop(dialogContext, true),
            child: Text('确认$done'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted || !_sessionMatches) return;
    setState(() => _busy = true);
    try {
      await api.transitionCommitment(aiId, commitment.id, status: status);
      if (!mounted || !_sessionMatches) return;
      setState(() => _notice = '宿主已$done约定「${commitment.title}」。');
      await _load();
    } catch (_) {
      if (!mounted || !_sessionMatches) return;
      setState(() => _notice = '$done失败，约定保持原状态。');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _decideCandidate(Commitment commitment, String decision) async {
    final api = widget.api;
    final aiId = widget.aiAccountId;
    if (api == null || aiId == null || _busy || !_sessionMatches) return;
    setState(() => _busy = true);
    try {
      await api.decideInbox(
        aiId,
        'commitment_candidate:${commitment.id}',
        decision: decision,
      );
      if (!mounted || !_sessionMatches) return;
      setState(
        () => _notice = decision == 'approve'
            ? '已确认约定「${commitment.title}」，提醒已排好。'
            : '已拒绝候选约定「${commitment.title}」。',
      );
      await _load();
    } catch (_) {
      if (!mounted || !_sessionMatches) return;
      setState(() => _notice = '处理候选约定失败；候选保持不变。');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _ackReminder(DueReminder reminder) async {
    final api = widget.api;
    final aiId = widget.aiAccountId;
    if (api == null || aiId == null || _busy || !_sessionMatches) return;
    setState(() => _busy = true);
    try {
      // 原样回传这条提醒下发时的排期代次（旧宿主未下发时为 null，请求体保持
      // 空对象）。宿主裁决可能是旧代次（staleSchedule）、改期后缺代次
      // （scheduleGenerationRequired）或幂等拒绝：都不做本地确认，一律以宿主
      // 当前有效排期重新加载提醒列表，等用户对当前提醒再次确认。
      await api.acknowledgeReminder(
        aiId,
        reminder.commitmentId,
        reminder.kind,
        scheduleGeneration: reminder.scheduleGeneration,
      );
      if (!mounted || !_sessionMatches) return;
      await _load();
    } catch (_) {
      if (!mounted || !_sessionMatches) return;
      setState(() => _notice = '提醒回执失败，稍后手动重试。');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final bound = widget.api != null && widget.aiAccountId != null;
    return Scaffold(
      appBar: AppBar(
        title: Text(
          widget.aiDisplayName == null
              ? '约定日程'
              : '约定日程 · ${widget.aiDisplayName}',
        ),
        actions: [
          IconButton(
            key: const Key('schedule-refresh'),
            tooltip: '刷新日程',
            onPressed: _loading || !bound || !_sessionMatches ? null : _load,
            icon: const Icon(Icons.refresh_rounded),
          ),
        ],
      ),
      floatingActionButton: bound && _sessionMatches
          ? FloatingActionButton.extended(
              key: const Key('schedule-create'),
              onPressed: _busy || _fromCache || _loading
                  ? null
                  : _createCommitment,
              icon: const Icon(Icons.add_rounded),
              label: const Text('新建约定'),
            )
          : null,
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: JySpace.md),
          child: _sessionMatches ? _body(context, bound) : _sessionInvalidBody(),
        ),
      ),
    );
  }

  Widget _sessionInvalidBody() => CompanionStatusPanel(
    panelKey: const Key('schedule-session-invalid'),
    icon: Icons.lock_outline_rounded,
    title: '日程已清除',
    detail: '登录、锁定或账号已变化；日程信息已清除，请重新打开页面。',
  );

  Widget _body(BuildContext context, bool bound) {
    if (_loading) {
      return Center(
        key: const ValueKey('schedule-loading'),
        child: const Padding(
          padding: EdgeInsets.all(JySpace.xl),
          child: JyBusyIndicator(label: '正在读取约定日程'),
        ),
      );
    }
    if (!bound) {
      return CompanionStatusPanel(
        panelKey: const Key('schedule-unbound'),
        tone: StatusTone.offline,
        icon: Icons.link_off_rounded,
        title: '还没有连接宿主',
        detail: '约定与提醒以宿主数据库为准；离线时只展示本机缓存。',
      );
    }
    if (_failed) {
      return CompanionStatusPanel(
        panelKey: const Key('schedule-failed'),
        tone: StatusTone.error,
        icon: Icons.cloud_off_rounded,
        title: '没能读取日程',
        detail: '读取失败，请稍后手动重试；不会自动重试。',
        action: FilledButton.tonal(
          key: const Key('schedule-retry'),
          onPressed: _load,
          child: const Text('手动重试'),
        ),
      );
    }
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    final commitments = _commitments ?? const <Commitment>[];
    final candidates = [
      for (final commitment in commitments)
        if (commitment.candidate) commitment,
    ];
    final confirmed = [
      for (final commitment in commitments)
        if (commitment.confirmed) commitment,
    ];
    final closed = [
      for (final commitment in commitments)
        if (commitment.closed && commitment.status == 'completed') commitment,
    ];
    final due = _due ?? const <DueReminder>[];
    return RefreshIndicator(
      onRefresh: _load,
      child: ListView(
        padding: EdgeInsets.zero,
        children: [
          if (_fromCache) CompanionOfflineBanner(cachedAt: _cachedAt),
          const CompanionHint(
            '约定以宿主为准；从对话提取的候选必须先确认才生效。'
            '提醒默认当天 09:00 + 提前 3 天（静默窗顺延到 08:00），目前只在页面内展示，'
            '系统通知仍是缺口。',
          ),
          if (_notice != null)
            Padding(
              padding: const EdgeInsets.only(bottom: JySpace.sm),
              child: JySlab(
                key: const Key('schedule-notice'),
                tone: JyTone.raised,
                child: Text(
                  _notice!,
                  style: text.bodyMedium?.copyWith(color: palette.text2),
                ),
              ),
            ),
          if (due.isNotEmpty) ...[
            const JySectionHeader(title: '现在提醒'),
            for (final reminder in due)
              Padding(
                padding: const EdgeInsets.only(bottom: JySpace.sm),
                child: Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 720),
                    child: JySlab(
                      key: Key(
                        'due-reminder-${reminder.commitmentId}-${reminder.kind}',
                      ),
                      child: Row(
                        children: [
                          ExcludeSemantics(
                            child: Icon(
                              Icons.notifications_active_outlined,
                              size: 20,
                              color: palette.signal,
                            ),
                          ),
                          const SizedBox(width: JySpace.sm),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  reminder.title,
                                  style: text.titleSmall?.copyWith(
                                    color: palette.text1,
                                  ),
                                ),
                                Text(
                                  '${reminder.kind == 'same_day' ? '今天' : '提前 3 天提醒'} · '
                                  '${formatCompanionMoment(reminder.startsAt)}'
                                  '${reminder.overdueSeconds > 300 ? ' · 已逾期，原定 ${formatCompanionMoment(reminder.dueAt)}' : ''}',
                                  style: text.bodySmall?.copyWith(
                                    color: palette.text3,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          TextButton(
                            key: Key(
                              'due-ack-${reminder.commitmentId}-${reminder.kind}',
                            ),
                            onPressed: _busy ? null : () => _ackReminder(reminder),
                            child: const Text('知道了'),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
          ],
          if (candidates.isNotEmpty) ...[
            const JySectionHeader(title: '候选约定（需要你确认）'),
            for (final commitment in candidates)
              Padding(
                padding: const EdgeInsets.only(bottom: JySpace.md),
                child: Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 720),
                    child: JySlab(
                      key: Key('candidate-${commitment.id}'),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            commitment.title,
                            style: text.titleMedium?.copyWith(
                              color: palette.text1,
                            ),
                          ),
                          const SizedBox(height: JySpace.xs),
                          Text(
                            '${formatCompanionMoment(commitment.startsAt)} · '
                            '证据：${commitment.evidenceLevel == 'model_claim' ? '她的判断（需你确认）' : '你当时说过'} · '
                            '置信度 ${commitment.confidence}%',
                            style: text.bodySmall?.copyWith(color: palette.text3),
                          ),
                          if (commitment.quote != null)
                            Padding(
                              padding: const EdgeInsets.only(top: JySpace.xs),
                              child: Text(
                                '「${commitment.quote}」',
                                style: text.bodySmall?.copyWith(
                                  color: palette.text3,
                                ),
                              ),
                            ),
                          const SizedBox(height: JySpace.sm),
                          Row(
                            children: [
                              FilledButton.tonal(
                                key: Key('candidate-confirm-${commitment.id}'),
                                onPressed: _busy
                                    ? null
                                    : () => _decideCandidate(commitment, 'approve'),
                                child: const Text('确认约定'),
                              ),
                              const SizedBox(width: JySpace.sm),
                              TextButton(
                                key: Key('candidate-reject-${commitment.id}'),
                                onPressed: _busy
                                    ? null
                                    : () => _decideCandidate(commitment, 'reject'),
                                child: const Text('拒绝'),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
          ],
          const JySectionHeader(title: '未来日程'),
          if (confirmed.isEmpty)
            Padding(
              padding: const EdgeInsets.only(bottom: JySpace.md),
              child: _emptyCard(
                context,
                _fromCache ? '缓存里还没有已确认的约定。' : '还没有已确认的约定；点右下角新建一个。',
              ),
            )
          else
            for (final commitment in confirmed)
              Padding(
                padding: const EdgeInsets.only(bottom: JySpace.md),
                child: Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 720),
                    child: _CommitmentCard(
                      commitment: commitment,
                      busy: _busy,
                      onComplete: () => _transition(commitment, 'completed', '完成'),
                      onCancel: () => _transition(commitment, 'cancelled', '取消'),
                    ),
                  ),
                ),
              ),
          if (closed.isNotEmpty) ...[
            const JySectionHeader(title: '最近完成'),
            for (final commitment in closed)
              Padding(
                padding: const EdgeInsets.only(bottom: JySpace.xs),
                child: Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 720),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: JySpace.xs,
                        vertical: JySpace.xs,
                      ),
                      child: Row(
                        children: [
                          ExcludeSemantics(
                            child: Icon(
                              Icons.check_circle_outline_rounded,
                              size: 18,
                              color: palette.text3,
                            ),
                          ),
                          const SizedBox(width: JySpace.sm),
                          Expanded(
                            child: Text(
                              commitment.title,
                              style: text.bodyMedium?.copyWith(
                                color: palette.text3,
                              ),
                            ),
                          ),
                          Text(
                            formatCompanionMoment(commitment.startsAt),
                            style: text.bodySmall?.copyWith(
                              color: palette.text3,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
          ],
          const SizedBox(height: JySpace.xxl),
        ],
      ),
    );
  }

  Widget _emptyCard(BuildContext context, String message) {
    final palette = JyPalette.of(context);
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 720),
        child: JySlab(
          tone: JyTone.raised,
          child: Text(
            message,
            style: Theme.of(context).textTheme.bodyMedium?.copyWith(
              color: palette.text2,
            ),
          ),
        ),
      ),
    );
  }
}

class _CommitmentCard extends StatelessWidget {
  const _CommitmentCard({
    required this.commitment,
    required this.busy,
    required this.onComplete,
    required this.onCancel,
  });

  final Commitment commitment;
  final bool busy;
  final VoidCallback onComplete;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    final days = commitment.startsAt.toLocal().difference(DateTime.now()).inDays;
    return JySlab(
      key: Key('commitment-${commitment.id}'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  commitment.title,
                  style: text.titleMedium?.copyWith(color: palette.text1),
                ),
              ),
              Text(
                days >= 0 ? (days == 0 ? '今天' : '$days 天后') : '已过',
                style: text.bodySmall?.copyWith(color: palette.text3),
              ),
            ],
          ),
          const SizedBox(height: JySpace.xs),
          Text(
            formatCompanionMoment(commitment.startsAt),
            style: text.bodySmall?.copyWith(
              color: palette.text2,
              fontFeatures: JyTypography.tabularFigures,
            ),
          ),
          if (commitment.detail != null)
            Padding(
              padding: const EdgeInsets.only(top: JySpace.xs),
              child: Text(
                commitment.detail!,
                style: text.bodyMedium?.copyWith(color: palette.text2),
              ),
            ),
          if (commitment.reminders.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: JySpace.xs),
              child: Text(
                '提醒：${[
                  for (final reminder in commitment.reminders)
                    reminder.kind == 'same_day' ? '当天 09:00' : '提前 3 天 09:00',
                ].join('、')}',
                style: text.bodySmall?.copyWith(color: palette.text3),
              ),
            ),
          const SizedBox(height: JySpace.sm),
          Row(
            children: [
              FilledButton.tonalIcon(
                key: Key('commitment-complete-${commitment.id}'),
                onPressed: busy ? null : onComplete,
                icon: const Icon(Icons.check_rounded, size: 18),
                label: const Text('完成'),
              ),
              const SizedBox(width: JySpace.sm),
              TextButton(
                key: Key('commitment-cancel-${commitment.id}'),
                onPressed: busy ? null : onCancel,
                child: const Text('取消'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// 新建约定的底部面板：时间由设备本地时区显式提交。
class _CreateCommitmentSheet extends StatefulWidget {
  const _CreateCommitmentSheet({
    required this.aiDisplayName,
    required this.aiAccountId,
    required this.create,
  });

  final String? aiDisplayName;
  final String aiAccountId;
  final Future<Commitment> Function(
    String aiId, {
    required String title,
    required DateTime startsAt,
    required int utcOffsetMinutes,
    String? detail,
  })
  create;

  @override
  State<_CreateCommitmentSheet> createState() => _CreateCommitmentSheetState();
}

class _CreateCommitmentSheetState extends State<_CreateCommitmentSheet> {
  final _title = TextEditingController();
  final _detail = TextEditingController();
  late DateTime _startsAt;
  bool _saving = false;
  String? _error;
  String? _titleError;

  @override
  void initState() {
    super.initState();
    final now = DateTime.now();
    _startsAt = DateTime(now.year, now.month, now.day + 1, 10);
  }

  @override
  void dispose() {
    _title.dispose();
    _detail.dispose();
    super.dispose();
  }

  Future<void> _pickDate() async {
    final picked = await showDatePicker(
      context: context,
      initialDate: _startsAt,
      firstDate: DateTime.now().subtract(const Duration(days: 1)),
      lastDate: DateTime.now().add(const Duration(days: 365)),
    );
    if (picked == null || !mounted) return;
    setState(
      () => _startsAt = DateTime(
        picked.year,
        picked.month,
        picked.day,
        _startsAt.hour,
        _startsAt.minute,
      ),
    );
  }

  Future<void> _pickTime() async {
    final picked = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(_startsAt),
    );
    if (picked == null || !mounted) return;
    setState(
      () => _startsAt = DateTime(
        _startsAt.year,
        _startsAt.month,
        _startsAt.day,
        picked.hour,
        picked.minute,
      ),
    );
  }

  Future<void> _submit() async {
    if (_saving) return;
    final title = _title.text.trim();
    setState(() {
      _titleError = title.isEmpty
          ? '请输入约定标题'
          : title.length > 100
          ? '标题不能超过 100 个字符'
          : null;
      _error = null;
    });
    if (_titleError != null) return;
    setState(() => _saving = true);
    try {
      final created = await widget.create(
        widget.aiAccountId,
        title: title,
        startsAt: _startsAt,
        utcOffsetMinutes: DateTime.now().timeZoneOffset.inMinutes,
        detail: _detail.text.trim().isEmpty ? null : _detail.text.trim(),
      );
      if (!mounted) return;
      Navigator.of(context).pop(created);
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _error = '创建失败，宿主没有保存；请检查连接后重试。';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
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
              widget.aiDisplayName == null
                  ? '新建约定'
                  : '新建约定 · ${widget.aiDisplayName}',
              style: text.titleLarge?.copyWith(color: palette.text1),
            ),
            const SizedBox(height: JySpace.xs),
            Text(
              '确认后写入宿主日程；默认提醒为当天 09:00 与提前 3 天 09:00（本地时区）。',
              style: text.bodySmall?.copyWith(color: palette.text3),
            ),
            const SizedBox(height: JySpace.md),
            TextField(
              key: const Key('commitment-create-title'),
              controller: _title,
              enabled: !_saving,
              maxLength: 100,
              decoration: InputDecoration(
                labelText: '约定标题',
                hintText: '例如：一起看晚场电影',
                border: const OutlineInputBorder(),
                errorText: _titleError,
              ),
            ),
            const SizedBox(height: JySpace.sm),
            TextField(
              key: const Key('commitment-create-detail'),
              controller: _detail,
              enabled: !_saving,
              maxLength: 500,
              maxLines: 2,
              decoration: const InputDecoration(
                labelText: '备注（可选）',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: JySpace.sm),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    key: const Key('commitment-create-date'),
                    onPressed: _saving ? null : _pickDate,
                    icon: const Icon(Icons.calendar_today_rounded, size: 18),
                    label: Text(
                      '${_startsAt.year}-${_startsAt.month.toString().padLeft(2, '0')}-${_startsAt.day.toString().padLeft(2, '0')}',
                    ),
                  ),
                ),
                const SizedBox(width: JySpace.sm),
                Expanded(
                  child: OutlinedButton.icon(
                    key: const Key('commitment-create-time'),
                    onPressed: _saving ? null : _pickTime,
                    icon: const Icon(Icons.schedule_rounded, size: 18),
                    label: Text(
                      '${_startsAt.hour.toString().padLeft(2, '0')}:${_startsAt.minute.toString().padLeft(2, '0')}',
                    ),
                  ),
                ),
              ],
            ),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.only(top: JySpace.sm),
                child: Text(
                  _error!,
                  key: const Key('commitment-create-error'),
                  style: text.bodyMedium?.copyWith(color: palette.danger),
                ),
              ),
            const SizedBox(height: JySpace.md),
            FilledButton(
              key: const Key('commitment-create-submit'),
              onPressed: _saving ? null : _submit,
              child: _saving
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Text('创建约定'),
            ),
          ],
        ),
      ),
    );
  }
}