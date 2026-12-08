library;

import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../app/status_panel.dart';
import '../../net/group_collab_api.dart';
import '../../ui/ui.dart';
import 'group_open_list.dart';

/// 宿主返回的投票列表读取（页面不直接依赖 `ClientRuntime`）。
typedef PollListLoader = Future<List<PollSummary>> Function();

/// 宿主返回的投票详情读取（含非匿名投票人）。
typedef PollReader = Future<PollDetail> Function(String pollId);

/// 新建投票：标题、2–10 个选项、多选/匿名/截止都由页面收集后交给宿主判定。
typedef PollCreator =
    Future<PollDetail> Function({
      required String question,
      required List<String> options,
      required bool multiSelect,
      required bool anonymous,
      DateTime? closesAt,
    });

/// 投票/改票：`choice` 为 0 起选项下标，宿主负责多选与截止校验。
typedef PollVoterWriter =
    Future<PollDetail> Function(String pollId, List<int> choice);

/// 撤销本人投票（幂等，宿主返回当前结果）。
typedef PollRetractor = Future<PollDetail> Function(String pollId);

/// 结束投票（仅创建者或群主，宿主判定）。
typedef PollCloser = Future<PollDetail> Function(String pollId);

enum _PollFailure { denied, unavailable, malformed }

/// 群投票页：列表 + 创建 + 详情（选项/百分比/投票/撤销/关闭）。
///
/// 所有计数、截止状态与本人选择都来自宿主；页面不做本地计票、不改写权限。
/// 写操作只在宿主确认后更新界面，失败保留已输入内容并显示诚实状态。
class GroupPollsScreen extends StatefulWidget {
  const GroupPollsScreen({
    super.key,
    required this.conversationId,
    this.listPolls,
    this.readPoll,
    this.createPoll,
    this.vote,
    this.retractVote,
    this.closePoll,
    this.currentAccountId,
    this.sessionCurrent,
    this.sessionChanges,
    this.now,
  });

  final String conversationId;
  final PollListLoader? listPolls;
  final PollReader? readPoll;
  final PollCreator? createPoll;
  final PollVoterWriter? vote;
  final PollRetractor? retractVote;
  final PollCloser? closePoll;
  final String? currentAccountId;

  /// 每次 await 后复核：会话（连接/账号/锁屏）是否仍是打开页面时的那一个。
  final bool Function()? sessionCurrent;

  /// 会话变化的通知源（通常是 `ChangeNotifier` 的 `ClientRuntime`），变化后
  /// 立即隐藏已解密的投票内容。
  final Listenable? sessionChanges;

  /// 测试注入的时钟；只影响展示，不参与宿主权威判定。
  final DateTime Function()? now;

  @override
  State<GroupPollsScreen> createState() => _GroupPollsScreenState();
}

class _GroupPollsScreenState extends State<GroupPollsScreen> {
  List<PollSummary> _polls = const [];
  bool _loaded = false;
  bool _reading = false;
  bool _sessionLost = false;
  _PollFailure? _failure;

  bool get _current => mounted && !_sessionLost && _sessionGuard;

  bool get _sessionGuard => widget.sessionCurrent?.call() ?? true;

  @override
  void initState() {
    super.initState();
    widget.sessionChanges?.addListener(_onSessionChanged);
    if (widget.listPolls != null && _sessionGuard) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _sessionGuard) unawaited(_refresh());
      });
    }
  }

  @override
  void dispose() {
    widget.sessionChanges?.removeListener(_onSessionChanged);
    super.dispose();
  }

  void _onSessionChanged() {
    if (_sessionGuard || _sessionLost) return;
    setState(() {
      _sessionLost = true;
      _polls = const [];
      _loaded = false;
    });
  }

  Future<void> _refresh() async {
    final loader = widget.listPolls;
    if (loader == null || _reading || !_current) return;
    setState(() {
      _reading = true;
      _failure = null;
    });
    try {
      final polls = await loader();
      if (!_current) return;
      setState(() {
        _polls = polls;
        _loaded = true;
        _reading = false;
      });
    } on Object catch (error) {
      if (!_current) return;
      setState(() {
        _failure = _failureOf(error);
        _loaded = true;
        _reading = false;
      });
    }
  }

  void _applyDetail(PollDetail detail) {
    if (!mounted || !_current) return;
    setState(() {
      final index = _polls.indexWhere((poll) => poll.id == detail.id);
      final next = List<PollSummary>.of(_polls);
      if (index >= 0) {
        next[index] = detail;
      } else {
        next.insert(0, detail);
      }
      _polls = List.unmodifiable(next);
      _loaded = true;
    });
  }

  Future<void> _openCreate() async {
    final creator = widget.createPoll;
    if (creator == null || !_current) return;
    final detail = await showJyDialog<PollDetail>(
      context: context,
      barrierDismissible: false,
      builder: (_) => _PollCreateDialog(
        createPoll: creator,
        sessionCurrent: () => _current,
        now: widget.now,
      ),
    );
    if (!mounted || detail == null || !_current) return;
    _applyDetail(detail);
  }

  Future<void> _openDetail(PollSummary poll) async {
    final reader = widget.readPoll;
    if (reader == null || !_current) return;
    await showJyDialog<void>(
      context: context,
      builder: (_) => _PollDetailDialog(
        summary: poll,
        reader: reader,
        vote: widget.vote,
        retractVote: widget.retractVote,
        closePoll: widget.closePoll,
        currentAccountId: widget.currentAccountId,
        sessionCurrent: () => _current,
        onChanged: _applyDetail,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('群投票'),
        actions: [
          IconButton(
            key: const Key('polls-refresh'),
            tooltip: '刷新',
            icon: const Icon(Icons.refresh_rounded),
            onPressed: widget.listPolls == null || _reading || !_current
                ? null
                : _refresh,
          ),
        ],
      ),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 720),
            child: _body(context),
          ),
        ),
      ),
    );
  }

  Widget _body(BuildContext context) {
    if (_sessionLost || !_sessionGuard) {
      return _status(
        key: 'polls-session-invalidated',
        icon: Icons.lock_outline_rounded,
        title: '会话已变化，投票内容已隐藏',
        detail: '解锁或重新登录后请重新打开群工具。',
        tone: StatusTone.offline,
      );
    }
    if (widget.listPolls == null) {
      return _status(
        key: 'polls-unbound',
        icon: Icons.cloud_off_rounded,
        title: '当前未连接宿主',
        detail: '群投票需要连接宿主后使用，本页不会在本地生成任何票数。',
        tone: StatusTone.offline,
      );
    }
    if (_reading && !_loaded) {
      return const Center(
        key: ValueKey('polls-loading'),
        child: JyBusyIndicator(label: '正在读取群投票'),
      );
    }
    if (_failure case final _PollFailure failure) {
      return _status(
        key: 'polls-${failure.name}',
        icon: switch (failure) {
          _PollFailure.denied => Icons.lock_outline_rounded,
          _PollFailure.unavailable => Icons.cloud_off_rounded,
          _PollFailure.malformed => Icons.error_outline_rounded,
        },
        title: switch (failure) {
          _PollFailure.denied => '宿主拒绝或当前账号无权查看投票',
          _PollFailure.unavailable => '暂时无法读取群投票',
          _PollFailure.malformed => '投票响应无效，未显示任何条目',
        },
        detail: switch (failure) {
          _PollFailure.denied => '请确认登录状态与群成员身份后重试。',
          _PollFailure.unavailable => '请检查宿主连接后重试，不会自动重试。',
          _PollFailure.malformed => '宿主响应不符合契约，本页不采用部分数据。',
        },
        tone: failure == _PollFailure.unavailable
            ? StatusTone.offline
            : StatusTone.error,
        action: FilledButton.tonal(
          key: const Key('polls-retry'),
          onPressed: _reading ? null : _refresh,
          child: const Text('重新读取'),
        ),
      );
    }
    if (!_loaded) {
      return _status(
        key: 'polls-not-loaded',
        icon: Icons.poll_outlined,
        title: '尚未读取群投票',
        detail: '点击下方按钮从宿主读取当前会话的投票。',
        action: FilledButton(
          key: const Key('polls-load'),
          onPressed: _refresh,
          child: const Text('读取投票'),
        ),
      );
    }
    if (_polls.isEmpty) {
      return _status(
        key: 'polls-empty',
        icon: Icons.poll_outlined,
        title: '还没有投票',
        detail: '发起一个投票，让群成员一起选择。',
        action: FilledButton.icon(
          key: const Key('poll-create'),
          onPressed: widget.createPoll == null ? null : _openCreate,
          icon: const Icon(Icons.add),
          label: const Text('发起投票'),
        ),
      );
    }
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(
            JySpace.lg,
            JySpace.md,
            JySpace.lg,
            JySpace.sm,
          ),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  '共 ${_polls.length} 个投票',
                  style: Theme.of(context).textTheme.titleSmall,
                ),
              ),
              FilledButton.tonalIcon(
                key: const Key('poll-create'),
                onPressed: widget.createPoll == null ? null : _openCreate,
                icon: const Icon(Icons.add, size: 18),
                label: const Text('发起投票'),
              ),
            ],
          ),
        ),
        Expanded(
          child: ListView.separated(
            key: const Key('polls-list'),
            padding: const EdgeInsets.fromLTRB(
              JySpace.lg,
              JySpace.sm,
              JySpace.lg,
              JySpace.xl,
            ),
            itemCount: _polls.length,
            separatorBuilder: (context, _) => groupOpenDivider(context),
            itemBuilder: (context, index) {
              final poll = _polls[index];
              return _PollCard(
                key: ValueKey('poll-${poll.id}'),
                poll: poll,
                onOpen: widget.readPoll == null ? null : () => _openDetail(poll),
              );
            },
          ),
        ),
      ],
    );
  }

  Widget _status({
    required String key,
    required IconData icon,
    required String title,
    String? detail,
    StatusTone tone = StatusTone.empty,
    Widget? action,
  }) => StatusPanel(
    key: Key(key),
    icon: icon,
    title: title,
    detail: detail,
    tone: tone,
    action: action,
    fill: true,
  );
}

class _PollCard extends StatelessWidget {
  const _PollCard({super.key, required this.poll, this.onOpen});

  final PollSummary poll;
  final VoidCallback? onOpen;

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    final myChoices = poll.myChoice
        .map((index) => poll.options[index])
        .where((option) => option.isNotEmpty)
        .join('、');
    return GroupOpenRow(
      onOpen: onOpen,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  poll.question,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: text.titleMedium?.copyWith(color: palette.text1),
                ),
              ),
              const SizedBox(width: JySpace.sm),
              _StatusPill(closed: poll.closed),
            ],
          ),
          const SizedBox(height: JySpace.sm),
          Wrap(
            spacing: JySpace.md,
            runSpacing: JySpace.xs,
            children: [
              _Meta(label: '共 ${poll.totalVotes} 票'),
              if (poll.closesAt case final DateTime closesAt)
                _Meta(label: '截止 ${_formatUtc(closesAt)} UTC'),
              if (poll.createdAt case final DateTime createdAt)
                _Meta(label: _formatUtc(createdAt)),
            ],
          ),
          if (myChoices.isNotEmpty) ...[
            const SizedBox(height: JySpace.sm),
            Text(
              '我的选择：$myChoices',
              style: text.bodySmall?.copyWith(color: palette.text2),
            ),
          ],
        ],
      ),
    );
  }
}

class _StatusPill extends StatelessWidget {
  const _StatusPill({required this.closed});

  final bool closed;

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    return DecoratedBox(
      decoration: ShapeDecoration(
        color: closed ? palette.raised : palette.signalSoft,
        shape: JyShapes.pill,
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: JySpace.sm,
          vertical: JySpace.xs,
        ),
        child: Text(
          closed ? '已结束' : '进行中',
          style: text.labelSmall?.copyWith(
            color: closed ? palette.text2 : palette.onSignalSoft,
          ),
        ),
      ),
    );
  }
}

class _Meta extends StatelessWidget {
  const _Meta({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    return Text(
      label,
      style: Theme.of(context).textTheme.labelSmall?.copyWith(
        color: palette.text3,
        fontFeatures: JyTypography.tabularFigures,
      ),
    );
  }
}

String _formatUtc(DateTime value) =>
    value.toUtc().toIso8601String().substring(0, 16).replaceFirst('T', ' ');

_PollFailure _failureOf(Object error) => switch (classifyGroupToolFailure(
  error,
)) {
  GroupToolFailure.denied => _PollFailure.denied,
  GroupToolFailure.malformed => _PollFailure.malformed,
  _ => _PollFailure.unavailable,
};

// ---------------------------------------------------------------------------
// 详情（选项 / 百分比 / 投票 / 撤销 / 关闭）
// ---------------------------------------------------------------------------

class _PollDetailDialog extends StatefulWidget {
  const _PollDetailDialog({
    required this.summary,
    required this.reader,
    required this.vote,
    required this.retractVote,
    required this.closePoll,
    required this.currentAccountId,
    required this.sessionCurrent,
    required this.onChanged,
  });

  final PollSummary summary;
  final PollReader reader;
  final PollVoterWriter? vote;
  final PollRetractor? retractVote;
  final PollCloser? closePoll;
  final String? currentAccountId;
  final bool Function() sessionCurrent;
  final ValueChanged<PollDetail> onChanged;

  @override
  State<_PollDetailDialog> createState() => _PollDetailDialogState();
}

class _PollDetailDialogState extends State<_PollDetailDialog> {
  PollDetail? _detail;
  _PollFailure? _failure;
  bool _reading = false;
  bool _busy = false;
  String? _writeError;
  final Set<int> _selection = <int>{};

  bool get _current => mounted && widget.sessionCurrent();

  PollSummary get _summary => _detail ?? widget.summary;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_load());
    });
  }

  Future<void> _load() async {
    if (_reading || !_current) return;
    setState(() {
      _reading = true;
      _failure = null;
    });
    try {
      final detail = await widget.reader(widget.summary.id);
      if (!_current) return;
      setState(() {
        _detail = detail;
        _selection
          ..clear()
          ..addAll(detail.myChoice);
        _reading = false;
      });
    } on Object catch (error) {
      if (!_current) return;
      setState(() {
        _failure = _failureOf(error);
        _reading = false;
      });
    }
  }

  Future<void> _submitChoice(List<int> choice) async {
    final vote = widget.vote;
    if (vote == null || _busy || !_current) return;
    setState(() {
      _busy = true;
      _writeError = null;
    });
    try {
      final detail = await vote(widget.summary.id, choice);
      if (!_current) return;
      setState(() {
        _detail = detail;
        _selection
          ..clear()
          ..addAll(detail.myChoice);
      });
      widget.onChanged(detail);
    } on Object catch (error) {
      if (!_current) return;
      setState(() {
        _writeError = _writeMessage(error);
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _retract() async {
    final retract = widget.retractVote;
    if (retract == null || _busy || !_current) return;
    setState(() {
      _busy = true;
      _writeError = null;
    });
    try {
      final detail = await retract(widget.summary.id);
      if (!_current) return;
      setState(() {
        _detail = detail;
        _selection.clear();
      });
      widget.onChanged(detail);
    } on Object catch (error) {
      if (!_current) return;
      setState(() {
        _writeError = _writeMessage(error);
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _closePoll() async {
    final close = widget.closePoll;
    if (close == null || _busy || !_current) return;
    setState(() {
      _busy = true;
      _writeError = null;
    });
    try {
      final detail = await close(widget.summary.id);
      if (!_current) return;
      setState(() => _detail = detail);
      widget.onChanged(detail);
    } on Object catch (error) {
      if (!_current) return;
      setState(() {
        _writeError = _writeMessage(error);
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  String _writeMessage(Object error) {
    final failure = classifyGroupToolFailure(error);
    return switch (failure) {
      GroupToolFailure.conflict => '投票已结束或状态已变更，请刷新后重试',
      _ => groupToolFailureMessage(failure),
    };
  }

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    final poll = _summary;
    final voters = _detail?.voters ?? const <PollVoter>[];
    final closed = poll.closed;
    final canVote = widget.vote != null && !closed && !_busy;
    return Dialog(
      key: const Key('poll-detail'),
      insetPadding: const EdgeInsets.all(JySpace.lg),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 560, maxHeight: 640),
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(JySpace.xl),
          child: !widget.sessionCurrent()
              ? StatusPanel(
                  key: const Key('poll-detail-session-invalidated'),
                  icon: Icons.lock_outline_rounded,
                  title: '会话已变化，投票内容已隐藏',
                  detail: '请关闭后重新打开群工具。',
                  tone: StatusTone.offline,
                )
              : Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Expanded(
                          child: Text(
                            poll.question,
                            style: text.titleLarge?.copyWith(
                              color: palette.text1,
                            ),
                          ),
                        ),
                        const SizedBox(width: JySpace.sm),
                        _StatusPill(closed: closed),
                        IconButton(
                          key: const Key('poll-detail-close'),
                          tooltip: '关闭',
                          icon: const Icon(Icons.close),
                          onPressed: () => Navigator.of(context).pop(),
                        ),
                      ],
                    ),
                    const SizedBox(height: JySpace.xs),
                    Wrap(
                      spacing: JySpace.md,
                      runSpacing: JySpace.xs,
                      children: [
                        _Meta(label: '共 ${poll.totalVotes} 票'),
                        if (poll.multiSelect) const _Meta(label: '多选'),
                        if (poll.anonymous) const _Meta(label: '匿名投票'),
                        if (poll.closesAt case final DateTime closesAt)
                          _Meta(label: '截止 ${_formatUtc(closesAt)} UTC'),
                      ],
                    ),
                    if (_failure case final _PollFailure failure) ...[
                      const SizedBox(height: JySpace.md),
                      StatusPanel(
                        key: Key('poll-detail-${failure.name}'),
                        icon: Icons.cloud_off_rounded,
                        title: switch (failure) {
                          _PollFailure.denied => '无权读取该投票',
                          _PollFailure.malformed => '投票详情响应无效',
                          _PollFailure.unavailable => '暂时无法读取投票详情',
                        },
                        detail: '本页不采用部分数据，可重新读取。',
                        tone: failure == _PollFailure.unavailable
                            ? StatusTone.offline
                            : StatusTone.error,
                        action: FilledButton.tonal(
                          key: const Key('poll-detail-retry'),
                          onPressed: _reading ? null : _load,
                          child: const Text('重新读取'),
                        ),
                      ),
                    ] else if (_reading && _detail == null)
                      const Padding(
                        padding: EdgeInsets.symmetric(vertical: JySpace.lg),
                        child: JyBusyIndicator(label: '正在读取投票详情'),
                      )
                    else ...[
                      const SizedBox(height: JySpace.md),
                      for (var index = 0; index < poll.options.length; index++)
                        Padding(
                          padding: const EdgeInsets.only(bottom: JySpace.sm),
                          child: _PollOptionRow(
                            index: index,
                            option: poll.options[index],
                            count: index < poll.counts.length
                                ? poll.counts[index]
                                : 0,
                            total: poll.totalVotes,
                            selected: _selection.contains(index),
                            closed: closed,
                            busy: _busy,
                            canVote: canVote,
                            multiSelect: poll.multiSelect,
                            onVote: () {
                              final detail = _detail;
                              if (detail == null) return;
                              if (detail.multiSelect) {
                                setState(() {
                                  if (!_selection.add(index)) {
                                    _selection.remove(index);
                                  }
                                });
                              } else {
                                unawaited(_submitChoice([index]));
                              }
                            },
                          ),
                        ),
                      if (poll.multiSelect && canVote) ...[
                        const SizedBox(height: JySpace.sm),
                        Align(
                          alignment: AlignmentDirectional.centerEnd,
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              if (widget.retractVote != null && poll.voted)
                                TextButton(
                                  key: const Key('poll-retract'),
                                  onPressed: _busy ? null : _retract,
                                  child: const Text('撤销投票'),
                                ),
                              const SizedBox(width: JySpace.sm),
                              FilledButton(
                                key: const Key('poll-vote-submit'),
                                onPressed: _selection.isEmpty
                                    ? null
                                    : () => _submitChoice(
                                        _selection.toList()..sort(),
                                      ),
                                child: const Text('提交选择'),
                              ),
                            ],
                          ),
                        ),
                      ] else if (widget.retractVote != null && poll.voted)
                        Align(
                          alignment: AlignmentDirectional.centerEnd,
                          child: TextButton(
                            key: const Key('poll-retract'),
                            onPressed: _busy || closed ? null : _retract,
                            child: const Text('撤销投票'),
                          ),
                        ),
                      if (voters.isNotEmpty) ...[
                        const SizedBox(height: JySpace.md),
                        JySectionHeader(title: '投票人（${voters.length}）'),
                        for (final voter in voters)
                          Padding(
                            padding: const EdgeInsets.only(
                              top: JySpace.xs,
                            ),
                            child: Text(
                              '${voter.accountId} · '
                              '${voter.choice.map((i) => poll.options[i]).join('、')}',
                              style: text.bodySmall?.copyWith(
                                color: palette.text2,
                              ),
                            ),
                          ),
                      ],
                      if (widget.closePoll != null && !closed) ...[
                        const SizedBox(height: JySpace.md),
                        Align(
                          alignment: AlignmentDirectional.centerEnd,
                          child: OutlinedButton(
                            key: const Key('poll-close'),
                            onPressed: _busy ? null : _closePoll,
                            child: const Text('结束投票'),
                          ),
                        ),
                        Text(
                          '仅创建者或群主可结束投票，由宿主判定。',
                          style: text.labelSmall?.copyWith(
                            color: palette.text3,
                          ),
                        ),
                      ],
                      if (_writeError case final String message) ...[
                        const SizedBox(height: JySpace.md),
                        JyBanner(
                          key: const Key('poll-write-error'),
                          kind: JyBannerKind.error,
                          message: message,
                          messageKey: const Key('poll-write-error-message'),
                        ),
                      ],
                    ],
                  ],
                ),
        ),
      ),
    );
  }
}

class _PollOptionRow extends StatelessWidget {
  const _PollOptionRow({
    required this.index,
    required this.option,
    required this.count,
    required this.total,
    required this.selected,
    required this.closed,
    required this.busy,
    required this.canVote,
    required this.multiSelect,
    required this.onVote,
  });

  final int index;
  final String option;
  final int count;
  final int total;
  final bool selected;
  final bool closed;
  final bool busy;
  final bool canVote;
  final bool multiSelect;
  final VoidCallback onVote;

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    final share = total <= 0 ? 0.0 : (count / total).clamp(0.0, 1.0);
    final percent = (share * 100).round();
    return JySlab(
      tone: JyTone.raised,
      padding: const EdgeInsets.all(JySpace.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  option,
                  style: text.bodyMedium?.copyWith(
                    color: selected ? palette.signal : palette.text1,
                    fontWeight: selected ? FontWeight.w600 : null,
                  ),
                ),
              ),
              const SizedBox(width: JySpace.sm),
              Text(
                '$count 票 · $percent%',
                key: Key('poll-result-$index'),
                style: text.labelMedium?.copyWith(
                  color: palette.text2,
                  fontFeatures: JyTypography.tabularFigures,
                ),
              ),
            ],
          ),
          const SizedBox(height: JySpace.sm),
          ClipRRect(
            borderRadius: BorderRadius.circular(JyRadius.pill),
            child: LinearProgressIndicator(
              value: share,
              minHeight: 6,
              backgroundColor: palette.hairline,
              valueColor: AlwaysStoppedAnimation<Color>(
                selected ? palette.signal : palette.text3,
              ),
            ),
          ),
          if (canVote) ...[
            const SizedBox(height: JySpace.xs),
            Align(
              alignment: AlignmentDirectional.centerEnd,
              child: TextButton(
                key: Key('poll-vote-$index'),
                onPressed: busy ? null : onVote,
                child: Text(
                  selected
                      ? '已选'
                      : multiSelect
                      ? '选择'
                      : closed
                      ? '已结束'
                      : '投票',
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 创建
// ---------------------------------------------------------------------------

class _PollCreateDialog extends StatefulWidget {
  const _PollCreateDialog({
    required this.createPoll,
    required this.sessionCurrent,
    this.now,
  });

  final PollCreator createPoll;
  final bool Function() sessionCurrent;
  final DateTime Function()? now;

  @override
  State<_PollCreateDialog> createState() => _PollCreateDialogState();
}

class _PollCreateDialogState extends State<_PollCreateDialog> {
  static const int _maxOptions = 10;
  final TextEditingController _question = TextEditingController();
  final List<TextEditingController> _options = [
    TextEditingController(),
    TextEditingController(),
  ];
  bool _multiSelect = false;
  bool _anonymous = false;
  DateTime? _closesAt;
  bool _busy = false;
  String? _error;

  bool get _current => mounted && widget.sessionCurrent();

  @override
  void dispose() {
    _question.dispose();
    for (final controller in _options) {
      controller.dispose();
    }
    super.dispose();
  }

  void _addOption() {
    if (_options.length >= _maxOptions) return;
    setState(() => _options.add(TextEditingController()));
  }

  Future<void> _pickDeadline() async {
    final now = (widget.now?.call() ?? DateTime.now()).toLocal();
    final date = await showDatePicker(
      context: context,
      initialDate: now.add(const Duration(days: 1)),
      firstDate: now,
      lastDate: now.add(const Duration(days: 365)),
      helpText: '选择截止日期',
    );
    if (!mounted || date == null) return;
    final time = await showTimePicker(
      context: context,
      initialTime: const TimeOfDay(hour: 20, minute: 0),
      helpText: '选择截止时间',
    );
    if (!mounted) return;
    final local = DateTime(
      date.year,
      date.month,
      date.day,
      time?.hour ?? 20,
      time?.minute ?? 0,
    );
    setState(() => _closesAt = local.toUtc());
  }

  Future<void> _submit() async {
    if (_busy || !_current) return;
    final question = _question.text.trim();
    final options = _options
        .map((controller) => controller.text.trim())
        .where((option) => option.isNotEmpty)
        .toList(growable: false);
    if (question.isEmpty || question.length > 200) {
      setState(() => _error = '问题须为 1–200 个字符');
      return;
    }
    if (options.length < 2) {
      setState(() => _error = '至少需要 2 个选项');
      return;
    }
    if (options.toSet().length != options.length) {
      setState(() => _error = '选项不能重复');
      return;
    }
    if (_closesAt case final DateTime closesAt
        when !closesAt.isAfter(DateTime.now())) {
      setState(() => _error = '截止时间必须晚于当前时间');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final detail = await widget.createPoll(
        question: question,
        options: options,
        multiSelect: _multiSelect,
        anonymous: _anonymous,
        closesAt: _closesAt,
      );
      if (!_current) return;
      if (mounted) Navigator.of(context).pop(detail);
    } on Object catch (error) {
      if (!_current) return;
      setState(() {
        _error = switch (classifyGroupToolFailure(error)) {
          GroupToolFailure.unavailable =>
            '宿主未连接或响应未知，投票可能已创建，请刷新确认',
          GroupToolFailure.rateLimited => '请求过于频繁，请稍后重试',
          GroupToolFailure.budgetExhausted => '额度不足',
          GroupToolFailure.internal => '宿主内部错误，请稍后重试',
          GroupToolFailure.conflict => '宿主拒绝：该投票状态冲突',
          GroupToolFailure.invalid => '宿主拒绝：投票参数无效',
          GroupToolFailure.denied => '宿主拒绝：当前账号无权发起投票',
          GroupToolFailure.malformed => '宿主响应无效，未采用任何结果',
        };
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    return Dialog(
      key: const Key('poll-create-dialog'),
      insetPadding: const EdgeInsets.all(JySpace.lg),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 560, maxHeight: 640),
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(JySpace.xl),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text('发起投票', style: text.titleLarge),
              const SizedBox(height: JySpace.md),
              TextField(
                key: const Key('poll-question'),
                controller: _question,
                maxLength: 200,
                maxLines: 2,
                minLines: 1,
                decoration: const InputDecoration(
                  labelText: '问题',
                  hintText: '例如：周末去哪里',
                ),
              ),
              const SizedBox(height: JySpace.sm),
              Text('选项（2–10 个）', style: text.labelMedium),
              const SizedBox(height: JySpace.sm),
              for (var index = 0; index < _options.length; index++)
                Padding(
                  padding: const EdgeInsets.only(bottom: JySpace.sm),
                  child: TextField(
                    key: Key('poll-option-$index'),
                    controller: _options[index],
                    maxLength: 100,
                    decoration: InputDecoration(
                      labelText: '选项 ${index + 1}',
                      counterText: '',
                    ),
                  ),
                ),
              if (_options.length < _maxOptions)
                Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: TextButton.icon(
                    key: const Key('poll-option-add'),
                    onPressed: _busy ? null : _addOption,
                    icon: const Icon(Icons.add, size: 18),
                    label: const Text('添加选项'),
                  ),
                ),
              SwitchListTile(
                key: const Key('poll-multi'),
                contentPadding: EdgeInsets.zero,
                value: _multiSelect,
                onChanged: _busy
                    ? null
                    : (value) => setState(() => _multiSelect = value),
                title: const Text('允许多选'),
              ),
              SwitchListTile(
                key: const Key('poll-anonymous'),
                contentPadding: EdgeInsets.zero,
                value: _anonymous,
                onChanged: _busy
                    ? null
                    : (value) => setState(() => _anonymous = value),
                title: const Text('匿名投票'),
                subtitle: const Text('匿名投票不返回投票人名单'),
              ),
              Row(
                children: [
                  Expanded(
                    child: Text(
                      _closesAt == null
                          ? '截止时间：不设置'
                          : '截止时间：${_formatUtc(_closesAt!)} UTC',
                      style: text.bodySmall?.copyWith(color: palette.text2),
                    ),
                  ),
                  TextButton(
                    key: const Key('poll-deadline'),
                    onPressed: _busy ? null : _pickDeadline,
                    child: const Text('选择截止'),
                  ),
                ],
              ),
              if (_error case final String message) ...[
                const SizedBox(height: JySpace.sm),
                JyBanner(
                  key: const Key('poll-form-error'),
                  message: message,
                  messageKey: const Key('poll-form-error-message'),
                ),
              ],
              const SizedBox(height: JySpace.lg),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton(
                    key: const Key('poll-cancel'),
                    onPressed: _busy
                        ? null
                        : () => Navigator.of(context).pop(),
                    child: const Text('取消'),
                  ),
                  const SizedBox(width: JySpace.sm),
                  FilledButton(
                    key: const Key('poll-submit'),
                    onPressed: _busy ? null : _submit,
                    child: Text(_busy ? '发布中…' : '发布投票'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
