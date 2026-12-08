library;

import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../app/status_panel.dart';
import '../../net/group_collab_api.dart';
import '../../ui/ui.dart';
import 'group_open_list.dart';

/// 宿主返回的接龙列表读取（页面不直接依赖 `ClientRuntime`）。
typedef ChainListLoader = Future<List<ChainSummary>> Function();

/// 宿主返回的接龙详情（含按 position 升序的条目）。
typedef ChainReader = Future<ChainDetail> Function(String chainId);

/// 新建接龙：标题、说明与截止时间由宿主校验。
typedef ChainCreator =
    Future<ChainDetail> Function({
      required String title,
      String? note,
      DateTime? closesAt,
    });

/// 追加或替换本人的一条接龙内容（position 由宿主分配/保持）。
typedef ChainEntryWriter = Future<ChainDetail> Function(
  String chainId,
  String text,
);

/// 撤销本人条目（幂等，宿主返回当前详情）。
typedef ChainEntryDeleter = Future<ChainDetail> Function(String chainId);

/// 结束接龙（仅创建者或群主，宿主判定）。
typedef ChainCloser = Future<ChainDetail> Function(String chainId);

/// 删除整条接龙（仅创建者或群主，宿主判定）。
typedef ChainDeleter = Future<void> Function(String chainId);

enum _ChainFailure { denied, unavailable, malformed }

/// 群接龙页：列表 + 创建 + 详情（按序号列条目 / 参与 / 更新 / 撤销 / 关闭）。
///
/// 条目序号、是否已关闭、谁能关闭/删除全部由宿主决定；页面只在宿主回执后
/// 更新，失败时保留已输入内容并显示诚实状态。
class GroupChainsScreen extends StatefulWidget {
  const GroupChainsScreen({
    super.key,
    required this.conversationId,
    this.listChains,
    this.readChain,
    this.createChain,
    this.writeEntry,
    this.deleteEntry,
    this.closeChain,
    this.deleteChain,
    this.currentAccountId,
    this.sessionCurrent,
    this.sessionChanges,
    this.now,
  });

  final String conversationId;
  final ChainListLoader? listChains;
  final ChainReader? readChain;
  final ChainCreator? createChain;
  final ChainEntryWriter? writeEntry;
  final ChainEntryDeleter? deleteEntry;
  final ChainCloser? closeChain;
  final ChainDeleter? deleteChain;
  final String? currentAccountId;
  final bool Function()? sessionCurrent;
  final Listenable? sessionChanges;
  final DateTime Function()? now;

  @override
  State<GroupChainsScreen> createState() => _GroupChainsScreenState();
}

class _GroupChainsScreenState extends State<GroupChainsScreen> {
  List<ChainSummary> _chains = const [];
  bool _loaded = false;
  bool _reading = false;
  bool _sessionLost = false;
  _ChainFailure? _failure;

  bool get _current => mounted && !_sessionLost && _sessionGuard;

  bool get _sessionGuard => widget.sessionCurrent?.call() ?? true;

  @override
  void initState() {
    super.initState();
    widget.sessionChanges?.addListener(_onSessionChanged);
    if (widget.listChains != null && _sessionGuard) {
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
      _chains = const [];
      _loaded = false;
    });
  }

  Future<void> _refresh() async {
    final loader = widget.listChains;
    if (loader == null || _reading || !_current) return;
    setState(() {
      _reading = true;
      _failure = null;
    });
    try {
      final chains = await loader();
      if (!_current) return;
      setState(() {
        _chains = chains;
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

  void _applyDetail(ChainDetail detail) {
    if (!mounted || !_current) return;
    setState(() {
      final index = _chains.indexWhere((chain) => chain.id == detail.id);
      final next = List<ChainSummary>.of(_chains);
      if (index >= 0) {
        next[index] = detail;
      } else {
        next.insert(0, detail);
      }
      _chains = List.unmodifiable(next);
      _loaded = true;
    });
  }

  void _remove(String chainId) {
    if (!mounted || !_current) return;
    setState(() {
      _chains = List.unmodifiable(
        _chains.where((chain) => chain.id != chainId),
      );
    });
  }

  Future<void> _openCreate() async {
    final creator = widget.createChain;
    if (creator == null || !_current) return;
    final detail = await showJyDialog<ChainDetail>(
      context: context,
      barrierDismissible: false,
      builder: (_) => _ChainCreateDialog(
        createChain: creator,
        sessionCurrent: () => _current,
        now: widget.now,
      ),
    );
    if (!mounted || detail == null || !_current) return;
    _applyDetail(detail);
  }

  Future<void> _openDetail(ChainSummary chain) async {
    final reader = widget.readChain;
    if (reader == null || !_current) return;
    await showJyDialog<void>(
      context: context,
      builder: (_) => _ChainDetailDialog(
        summary: chain,
        reader: reader,
        writeEntry: widget.writeEntry,
        deleteEntry: widget.deleteEntry,
        closeChain: widget.closeChain,
        deleteChain: widget.deleteChain,
        currentAccountId: widget.currentAccountId,
        sessionCurrent: () => _current,
        onChanged: _applyDetail,
        onDeleted: _remove,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('群接龙'),
        actions: [
          IconButton(
            key: const Key('chains-refresh'),
            tooltip: '刷新',
            icon: const Icon(Icons.refresh_rounded),
            onPressed: widget.listChains == null || _reading || !_current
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
        key: 'chains-session-invalidated',
        icon: Icons.lock_outline_rounded,
        title: '会话已变化，接龙内容已隐藏',
        detail: '解锁或重新登录后请重新打开群工具。',
        tone: StatusTone.offline,
      );
    }
    if (widget.listChains == null) {
      return _status(
        key: 'chains-unbound',
        icon: Icons.cloud_off_rounded,
        title: '当前未连接宿主',
        detail: '群接龙需要连接宿主后使用，本页不会在本地生成任何条目。',
        tone: StatusTone.offline,
      );
    }
    if (_reading && !_loaded) {
      return const Center(
        key: ValueKey('chains-loading'),
        child: JyBusyIndicator(label: '正在读取群接龙'),
      );
    }
    if (_failure case final _ChainFailure failure) {
      return _status(
        key: 'chains-${failure.name}',
        icon: switch (failure) {
          _ChainFailure.denied => Icons.lock_outline_rounded,
          _ChainFailure.unavailable => Icons.cloud_off_rounded,
          _ChainFailure.malformed => Icons.error_outline_rounded,
        },
        title: switch (failure) {
          _ChainFailure.denied => '宿主拒绝或当前账号无权查看接龙',
          _ChainFailure.unavailable => '暂时无法读取群接龙',
          _ChainFailure.malformed => '接龙响应无效，未显示任何条目',
        },
        detail: switch (failure) {
          _ChainFailure.denied => '请确认登录状态与群成员身份后重试。',
          _ChainFailure.unavailable => '请检查宿主连接后重试，不会自动重试。',
          _ChainFailure.malformed => '宿主响应不符合契约，本页不采用部分数据。',
        },
        tone: failure == _ChainFailure.unavailable
            ? StatusTone.offline
            : StatusTone.error,
        action: FilledButton.tonal(
          key: const Key('chains-retry'),
          onPressed: _reading ? null : _refresh,
          child: const Text('重新读取'),
        ),
      );
    }
    if (!_loaded) {
      return _status(
        key: 'chains-not-loaded',
        icon: Icons.format_list_numbered_rounded,
        title: '尚未读取群接龙',
        detail: '点击下方按钮从宿主读取当前会话的接龙。',
        action: FilledButton(
          key: const Key('chains-load'),
          onPressed: _refresh,
          child: const Text('读取接龙'),
        ),
      );
    }
    if (_chains.isEmpty) {
      return _status(
        key: 'chains-empty',
        icon: Icons.format_list_numbered_rounded,
        title: '还没有接龙',
        detail: '发起一个接龙，让群成员按序号报名。',
        action: FilledButton.icon(
          key: const Key('chain-create'),
          onPressed: widget.createChain == null ? null : _openCreate,
          icon: const Icon(Icons.add),
          label: const Text('发起接龙'),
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
                  '共 ${_chains.length} 个接龙',
                  style: Theme.of(context).textTheme.titleSmall,
                ),
              ),
              FilledButton.tonalIcon(
                key: const Key('chain-create'),
                onPressed: widget.createChain == null ? null : _openCreate,
                icon: const Icon(Icons.add, size: 18),
                label: const Text('发起接龙'),
              ),
            ],
          ),
        ),
        Expanded(
          child: ListView.separated(
            key: const Key('chains-list'),
            padding: const EdgeInsets.fromLTRB(
              JySpace.lg,
              JySpace.sm,
              JySpace.lg,
              JySpace.xl,
            ),
            itemCount: _chains.length,
            separatorBuilder: (context, _) => groupOpenDivider(context),
            itemBuilder: (context, index) {
              final chain = _chains[index];
              return _ChainCard(
                key: ValueKey('chain-${chain.id}'),
                chain: chain,
                onOpen: widget.readChain == null
                    ? null
                    : () => _openDetail(chain),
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

class _ChainCard extends StatelessWidget {
  const _ChainCard({super.key, required this.chain, this.onOpen});

  final ChainSummary chain;
  final VoidCallback? onOpen;

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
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
                  chain.title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: text.titleMedium?.copyWith(color: palette.text1),
                ),
              ),
              const SizedBox(width: JySpace.sm),
              _StatusPill(closed: chain.closed),
            ],
          ),
          const SizedBox(height: JySpace.sm),
          Wrap(
            spacing: JySpace.md,
            runSpacing: JySpace.xs,
            children: [
              _Meta(label: '${chain.entryCount} 人参与'),
              if (chain.closesAt case final DateTime closesAt)
                _Meta(label: '截止 ${_formatUtc(closesAt)} UTC'),
            ],
          ),
          if (chain.note case final String note when note.trim().isNotEmpty) ...[
            const SizedBox(height: JySpace.xs),
            Text(
              note,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: text.bodySmall?.copyWith(color: palette.text2),
            ),
          ],
          if (chain.myEntry case final ChainEntrySummary entry) ...[
            const SizedBox(height: JySpace.sm),
            Text(
              '我的接龙：${entry.text}',
              style: text.bodySmall?.copyWith(color: palette.signal),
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

_ChainFailure _failureOf(Object error) => switch (classifyGroupToolFailure(
  error,
)) {
  GroupToolFailure.denied => _ChainFailure.denied,
  GroupToolFailure.malformed => _ChainFailure.malformed,
  _ => _ChainFailure.unavailable,
};

// ---------------------------------------------------------------------------
// 详情（条目 / 参与 / 更新 / 撤销 / 关闭 / 删除）
// ---------------------------------------------------------------------------

class _ChainDetailDialog extends StatefulWidget {
  const _ChainDetailDialog({
    required this.summary,
    required this.reader,
    required this.writeEntry,
    required this.deleteEntry,
    required this.closeChain,
    required this.deleteChain,
    required this.currentAccountId,
    required this.sessionCurrent,
    required this.onChanged,
    required this.onDeleted,
  });

  final ChainSummary summary;
  final ChainReader reader;
  final ChainEntryWriter? writeEntry;
  final ChainEntryDeleter? deleteEntry;
  final ChainCloser? closeChain;
  final ChainDeleter? deleteChain;
  final String? currentAccountId;
  final bool Function() sessionCurrent;
  final ValueChanged<ChainDetail> onChanged;
  final ValueChanged<String> onDeleted;

  @override
  State<_ChainDetailDialog> createState() => _ChainDetailDialogState();
}

class _ChainDetailDialogState extends State<_ChainDetailDialog> {
  final TextEditingController _entry = TextEditingController();
  ChainDetail? _detail;
  _ChainFailure? _failure;
  bool _reading = false;
  bool _busy = false;
  String? _writeError;

  bool get _current => mounted && widget.sessionCurrent();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_load());
    });
  }

  @override
  void dispose() {
    _entry.dispose();
    super.dispose();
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
        _entry.text = detail.myEntry?.text ?? '';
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

  Future<void> _writeEntry() async {
    final write = widget.writeEntry;
    if (write == null || _busy || !_current) return;
    final text = _entry.text.trim();
    if (text.isEmpty || text.length > 200) {
      setState(() => _writeError = '接龙内容须为 1–200 个字符');
      return;
    }
    setState(() {
      _busy = true;
      _writeError = null;
    });
    try {
      final detail = await write(widget.summary.id, text);
      if (!_current) return;
      setState(() {
        _detail = detail;
        _entry.text = detail.myEntry?.text ?? text;
      });
      widget.onChanged(detail);
    } on Object catch (error) {
      if (!_current) return;
      setState(() => _writeError = _writeMessage(error));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _deleteEntry() async {
    final remove = widget.deleteEntry;
    if (remove == null || _busy || !_current) return;
    setState(() {
      _busy = true;
      _writeError = null;
    });
    try {
      final detail = await remove(widget.summary.id);
      if (!_current) return;
      setState(() {
        _detail = detail;
        _entry.clear();
      });
      widget.onChanged(detail);
    } on Object catch (error) {
      if (!_current) return;
      setState(() => _writeError = _writeMessage(error));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _closeChain() async {
    final close = widget.closeChain;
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
      setState(() => _writeError = _writeMessage(error));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _deleteChain() async {
    final remove = widget.deleteChain;
    if (remove == null || _busy || !_current) return;
    setState(() {
      _busy = true;
      _writeError = null;
    });
    try {
      await remove(widget.summary.id);
      if (!_current) return;
      widget.onDeleted(widget.summary.id);
      if (mounted) Navigator.of(context).pop();
    } on Object catch (error) {
      if (!_current) return;
      setState(() => _writeError = _writeMessage(error));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  String _writeMessage(Object error) {
    final failure = classifyGroupToolFailure(error);
    return switch (failure) {
      GroupToolFailure.conflict => '接龙已结束或状态已变更，请刷新后重试',
      _ => groupToolFailureMessage(failure),
    };
  }

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    final chain = _detail ?? widget.summary;
    final closed = chain.closed;
    final detail = _detail;
    final myEntry = detail?.myEntry;
    return Dialog(
      key: const Key('chain-detail'),
      insetPadding: const EdgeInsets.all(JySpace.lg),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 560, maxHeight: 640),
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(JySpace.xl),
          child: !widget.sessionCurrent()
              ? StatusPanel(
                  key: const Key('chain-detail-session-invalidated'),
                  icon: Icons.lock_outline_rounded,
                  title: '会话已变化，接龙内容已隐藏',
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
                            chain.title,
                            style: text.titleLarge?.copyWith(
                              color: palette.text1,
                            ),
                          ),
                        ),
                        const SizedBox(width: JySpace.sm),
                        _StatusPill(closed: closed),
                        IconButton(
                          key: const Key('chain-detail-close'),
                          tooltip: '关闭',
                          icon: const Icon(Icons.close),
                          onPressed: () => Navigator.of(context).pop(),
                        ),
                      ],
                    ),
                    if (chain.note case final String note
                        when note.trim().isNotEmpty) ...[
                      const SizedBox(height: JySpace.xs),
                      Text(
                        note,
                        style: text.bodySmall?.copyWith(color: palette.text2),
                      ),
                    ],
                    const SizedBox(height: JySpace.xs),
                    Wrap(
                      spacing: JySpace.md,
                      runSpacing: JySpace.xs,
                      children: [
                        _Meta(label: '${chain.entryCount} 人参与'),
                        if (chain.closesAt case final DateTime closesAt)
                          _Meta(label: '截止 ${_formatUtc(closesAt)} UTC'),
                      ],
                    ),
                    if (_failure case final _ChainFailure failure) ...[
                      const SizedBox(height: JySpace.md),
                      StatusPanel(
                        key: Key('chain-detail-${failure.name}'),
                        icon: Icons.cloud_off_rounded,
                        title: switch (failure) {
                          _ChainFailure.denied => '无权读取该接龙',
                          _ChainFailure.malformed => '接龙详情响应无效',
                          _ChainFailure.unavailable => '暂时无法读取接龙详情',
                        },
                        detail: '本页不采用部分数据，可重新读取。',
                        tone: failure == _ChainFailure.unavailable
                            ? StatusTone.offline
                            : StatusTone.error,
                        action: FilledButton.tonal(
                          key: const Key('chain-detail-retry'),
                          onPressed: _reading ? null : _load,
                          child: const Text('重新读取'),
                        ),
                      ),
                    ] else if (_reading && detail == null)
                      const Padding(
                        padding: EdgeInsets.symmetric(vertical: JySpace.lg),
                        child: JyBusyIndicator(label: '正在读取接龙详情'),
                      )
                    else if (detail != null) ...[
                      const SizedBox(height: JySpace.md),
                      JySectionHeader(title: '接龙条目（${detail.entryCount}）'),
                      if (detail.entries.isEmpty)
                        Padding(
                          padding: const EdgeInsets.symmetric(
                            vertical: JySpace.md,
                          ),
                          child: Text(
                            '还没有人参与，成为第一个。',
                            style: text.bodySmall?.copyWith(
                              color: palette.text2,
                            ),
                          ),
                        ),
                      for (final entry in detail.entries)
                        Padding(
                          padding: const EdgeInsets.only(top: JySpace.sm),
                          child: JySlab(
                            key: ValueKey('chain-entry-${entry.position}'),
                            tone: JyTone.raised,
                            padding: const EdgeInsets.all(JySpace.md),
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                _PositionBadge(position: entry.position),
                                const SizedBox(width: JySpace.sm),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Text(
                                        entry.text,
                                        style: text.bodyMedium?.copyWith(
                                          color: palette.text1,
                                        ),
                                      ),
                                      const SizedBox(height: JySpace.xs),
                                      Text(
                                        entry.accountId ==
                                                widget.currentAccountId
                                            ? '我 · 第 ${entry.position} 位'
                                            : '${entry.accountId} · 第 ${entry.position} 位',
                                        style: text.labelSmall?.copyWith(
                                          color: palette.text3,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      const SizedBox(height: JySpace.md),
                      TextField(
                        key: const Key('chain-entry-text'),
                        controller: _entry,
                        maxLength: 200,
                        enabled: !closed && widget.writeEntry != null,
                        decoration: InputDecoration(
                          labelText: myEntry == null ? '我的接龙内容' : '修改我的接龙内容',
                          hintText: '例如：我参加',
                          counterText: '',
                        ),
                      ),
                      if (!closed &&
                          (widget.writeEntry != null ||
                              (myEntry != null &&
                                  widget.deleteEntry != null)))
                        Align(
                          alignment: AlignmentDirectional.centerEnd,
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              if (myEntry != null && widget.deleteEntry != null)
                                TextButton(
                                  key: const Key('chain-leave'),
                                  onPressed: _busy ? null : _deleteEntry,
                                  child: const Text('撤销我的条目'),
                                ),
                              if (widget.writeEntry != null) ...[
                                const SizedBox(width: JySpace.sm),
                                FilledButton(
                                  key: const Key('chain-join'),
                                  onPressed: _busy ? null : _writeEntry,
                                  child: Text(
                                    _busy
                                        ? '保存中…'
                                        : myEntry == null
                                        ? '参与接龙'
                                        : '更新我的条目',
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                      if (closed)
                        Text(
                          '该接龙已结束，不再接受新的条目。',
                          style: text.bodySmall?.copyWith(
                            color: palette.text2,
                          ),
                        ),
                      if (_writeError case final String message) ...[
                        const SizedBox(height: JySpace.md),
                        JyBanner(
                          key: const Key('chain-write-error'),
                          kind: JyBannerKind.error,
                          message: message,
                          messageKey: const Key('chain-write-error-message'),
                        ),
                      ],
                      if (!closed &&
                          (widget.closeChain != null ||
                              widget.deleteChain != null)) ...[
                        const SizedBox(height: JySpace.lg),
                        Row(
                          mainAxisAlignment: MainAxisAlignment.end,
                          children: [
                            if (widget.deleteChain != null)
                              TextButton(
                                key: const Key('chain-delete'),
                                onPressed: _busy ? null : _deleteChain,
                                child: const Text('删除接龙'),
                              ),
                            if (widget.closeChain != null) ...[
                              const SizedBox(width: JySpace.sm),
                              OutlinedButton(
                                key: const Key('chain-close'),
                                onPressed: _busy ? null : _closeChain,
                                child: const Text('结束接龙'),
                              ),
                            ],
                          ],
                        ),
                        Text(
                          '关闭/删除仅创建者或群主可执行，由宿主判定。',
                          style: text.labelSmall?.copyWith(
                            color: palette.text3,
                          ),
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

class _PositionBadge extends StatelessWidget {
  const _PositionBadge({required this.position});

  final int position;

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    return ExcludeSemantics(
      child: DecoratedBox(
        decoration: ShapeDecoration(
          color: palette.signalSoft,
          shape: JyShapes.pill,
        ),
        child: SizedBox(
          width: 28,
          height: 28,
          child: Center(
            child: Text(
              '$position',
              style: Theme.of(context).textTheme.labelMedium?.copyWith(
                color: palette.onSignalSoft,
                fontFeatures: JyTypography.tabularFigures,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 创建
// ---------------------------------------------------------------------------

class _ChainCreateDialog extends StatefulWidget {
  const _ChainCreateDialog({
    required this.createChain,
    required this.sessionCurrent,
    this.now,
  });

  final ChainCreator createChain;
  final bool Function() sessionCurrent;
  final DateTime Function()? now;

  @override
  State<_ChainCreateDialog> createState() => _ChainCreateDialogState();
}

class _ChainCreateDialogState extends State<_ChainCreateDialog> {
  final TextEditingController _title = TextEditingController();
  final TextEditingController _note = TextEditingController();
  DateTime? _closesAt;
  bool _busy = false;
  String? _error;

  bool get _current => mounted && widget.sessionCurrent();

  @override
  void dispose() {
    _title.dispose();
    _note.dispose();
    super.dispose();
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
    setState(
      () => _closesAt = DateTime(
        date.year,
        date.month,
        date.day,
        time?.hour ?? 20,
        time?.minute ?? 0,
      ).toUtc(),
    );
  }

  Future<void> _submit() async {
    if (_busy || !_current) return;
    final title = _title.text.trim();
    final note = _note.text.trim();
    if (title.isEmpty || title.length > 100) {
      setState(() => _error = '标题须为 1–100 个字符');
      return;
    }
    if (note.length > 500) {
      setState(() => _error = '说明不能超过 500 个字符');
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
      final detail = await widget.createChain(
        title: title,
        note: note.isEmpty ? null : note,
        closesAt: _closesAt,
      );
      if (!_current) return;
      if (mounted) Navigator.of(context).pop(detail);
    } on Object catch (error) {
      if (!_current) return;
      setState(() {
        _error = switch (classifyGroupToolFailure(error)) {
          GroupToolFailure.unavailable =>
            '宿主未连接或响应未知，接龙可能已创建，请刷新确认',
          GroupToolFailure.rateLimited => '请求过于频繁，请稍后重试',
          GroupToolFailure.budgetExhausted => '额度不足',
          GroupToolFailure.internal => '宿主内部错误，请稍后重试',
          GroupToolFailure.conflict => '宿主拒绝：该接龙状态冲突',
          GroupToolFailure.invalid => '宿主拒绝：接龙参数无效',
          GroupToolFailure.denied => '宿主拒绝：当前账号无权发起接龙',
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
      key: const Key('chain-create-dialog'),
      insetPadding: const EdgeInsets.all(JySpace.lg),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 560, maxHeight: 640),
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(JySpace.xl),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text('发起接龙', style: text.titleLarge),
              const SizedBox(height: JySpace.md),
              TextField(
                key: const Key('chain-title'),
                controller: _title,
                maxLength: 100,
                decoration: const InputDecoration(
                  labelText: '标题',
                  hintText: '例如：周末爬山报名',
                ),
              ),
              const SizedBox(height: JySpace.sm),
              TextField(
                key: const Key('chain-note'),
                controller: _note,
                maxLength: 500,
                minLines: 1,
                maxLines: 3,
                decoration: const InputDecoration(
                  labelText: '说明（可选）',
                  hintText: '例如：早上八点集合',
                ),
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
                    key: const Key('chain-deadline'),
                    onPressed: _busy ? null : _pickDeadline,
                    child: const Text('选择截止'),
                  ),
                ],
              ),
              if (_error case final String message) ...[
                const SizedBox(height: JySpace.sm),
                JyBanner(
                  key: const Key('chain-form-error'),
                  message: message,
                  messageKey: const Key('chain-form-error-message'),
                ),
              ],
              const SizedBox(height: JySpace.lg),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton(
                    key: const Key('chain-cancel'),
                    onPressed: _busy
                        ? null
                        : () => Navigator.of(context).pop(),
                    child: const Text('取消'),
                  ),
                  const SizedBox(width: JySpace.sm),
                  FilledButton(
                    key: const Key('chain-submit'),
                    onPressed: _busy ? null : _submit,
                    child: Text(_busy ? '创建中…' : '创建接龙'),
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
