import 'package:material_ui/material_ui.dart';

import '../../app/status_panel.dart';
import '../../net/owner_history_backfill_api.dart';
import '../../ui/ui.dart';
import 'companion_common.dart';

enum _RangeChoice { last7, custom, all }

/// 一次性、有界的历史回填授权页。
///
/// 默认不选：没有授权行就没有任何回填资格。页面只登记范围/上限与接收方
/// 快照，并披露条数/字节/量级与费用风险；不读取、不展示、不发送任何正文。
/// 真正的历史加载由后续切片在同一事务内领取一次性授权。
class HistoryBackfillScreen extends StatefulWidget {
  const HistoryBackfillScreen({
    super.key,
    this.api,
    this.aiAccountId,
    this.aiDisplayName,
    this.sessionContext,
    this.sessionChanges,
  });

  final OwnerHistoryBackfillApi? api;
  final String? aiAccountId;
  final String? aiDisplayName;
  final Object? Function()? sessionContext;
  final Listenable? sessionChanges;

  @override
  State<HistoryBackfillScreen> createState() => _HistoryBackfillScreenState();
}

class _HistoryBackfillScreenState extends State<HistoryBackfillScreen> {
  static const int _defaultMaxMessages = 50;
  static const int _defaultMaxBytes = 4096;

  HistoryBackfillStatus? _status;
  HistoryBackfillEstimate? _estimate;
  bool _loading = false;
  bool _failed = false;
  bool _busy = false;
  bool _sessionInvalid = false;
  String? _notice;
  _RangeChoice _choice = _RangeChoice.last7;
  int _revision = 0;
  final TextEditingController _customDays = TextEditingController(text: '7');
  late final Object? _openingContext;
  late final Listenable? _sessionChanges;

  @override
  void initState() {
    super.initState();
    _openingContext = widget.sessionContext?.call();
    _sessionChanges = widget.sessionChanges;
    _sessionChanges?.addListener(_onSessionChanged);
    _load();
  }

  @override
  void didUpdateWidget(HistoryBackfillScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(_sessionChanges, widget.sessionChanges) ||
        !_sessionMatches) {
      _invalidateSession();
    }
  }

  @override
  void dispose() {
    _sessionChanges?.removeListener(_onSessionChanged);
    _customDays.dispose();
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
      _status = null;
      _estimate = null;
      _loading = false;
      _failed = false;
      _notice = null;
    });
  }

  void _onSessionChanged() {
    if (mounted && !_sessionMatches) _invalidateSession();
  }

  int? get _selectedRange => switch (_choice) {
    _RangeChoice.last7 => 7,
    _RangeChoice.custom => int.tryParse(_customDays.text.trim()),
    _RangeChoice.all => null,
  };

  bool get _rangeValid =>
      _choice != _RangeChoice.custom ||
      (_selectedRange != null && _selectedRange! > 0 && _selectedRange! <= 3650);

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
      _notice = null;
    });
    try {
      final status = await api.read(aiId);
      if (!mounted || !_sessionMatches) return;
      setState(() {
        _status = status;
        _revision = status.revision;
        _loading = false;
      });
      await _refreshEstimate();
    } catch (_) {
      if (!mounted || !_sessionMatches) return;
      setState(() {
        _loading = false;
        _failed = true;
      });
    }
  }

  Future<void> _refreshEstimate() async {
    final api = widget.api;
    final aiId = widget.aiAccountId;
    if (api == null || aiId == null || !mounted || !_sessionMatches) return;
    if (!_rangeValid) {
      setState(() => _estimate = null);
      return;
    }
    try {
      final estimate = await api.estimate(
        aiId,
        rangeDays: _selectedRange,
        maxMessages: _defaultMaxMessages,
        maxBytes: _defaultMaxBytes,
      );
      if (!mounted || !_sessionMatches) return;
      setState(() => _estimate = estimate);
    } catch (_) {
      if (!mounted || !_sessionMatches) return;
      setState(() => _estimate = null);
    }
  }

  Future<void> _confirmCreate() async {
    final api = widget.api;
    final aiId = widget.aiAccountId;
    final estimate = _estimate;
    if (api == null || aiId == null || estimate == null || _busy ||
        !_sessionMatches || !_rangeValid) {
      return;
    }
    final approved = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        key: const Key('history-backfill-disclosure'),
        title: const Text('授权一次性历史回填？'),
        content: Text(
          '范围：${_rangeLabel(_selectedRange)}。\n'
          '候选 ${estimate.messages} 条，约 ${_size(estimate.approxBytes)}'
          '（量级 ${_magnitudeLabel(estimate.magnitude)}）。\n'
          '本次上限 $_defaultMaxMessages 条 / ${_size(_defaultMaxBytes)}。\n\n'
          '执行后授权立即用尽；历史内容会交给当前文本模型，可能产生费用。'
          '已外发内容不可追回。',
        ),
        actions: [
          TextButton(
            key: const Key('history-backfill-disclosure-cancel'),
            onPressed: () => Navigator.pop(dialog, false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const Key('history-backfill-disclosure-confirm'),
            onPressed: () => Navigator.pop(dialog, true),
            child: const Text('确认授权'),
          ),
        ],
      ),
    );
    if (approved != true || !mounted || !_sessionMatches) return;
    if (_choice == _RangeChoice.all) {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (dialog) => AlertDialog(
          key: const Key('history-backfill-all-confirm'),
          title: const Text('再次确认：全部历史'),
          content: Text(
            '你选择的是全部历史（不限天数）。\n'
            '候选 ${estimate.messages} 条，约 ${_size(estimate.approxBytes)}'
            '（量级 ${_magnitudeLabel(estimate.magnitude)}）。\n'
            '全部历史可能很多，费用与暴露面随之增加。仍要授权吗？',
          ),
          actions: [
            TextButton(
              key: const Key('history-backfill-all-cancel'),
              onPressed: () => Navigator.pop(dialog, false),
              child: const Text('取消'),
            ),
            FilledButton(
              key: const Key('history-backfill-all-confirm-button'),
              onPressed: () => Navigator.pop(dialog, true),
              child: const Text('确认全部历史'),
            ),
          ],
        ),
      );
      if (confirmed != true || !mounted || !_sessionMatches) return;
    }
    await _write(
      () => api.create(
        aiId,
        expectedRevision: _revision,
        rangeDays: _selectedRange,
        maxMessages: _defaultMaxMessages,
        maxBytes: _defaultMaxBytes,
        confirmAllHistory: _choice == _RangeChoice.all,
      ),
      '已授权：执行一次即用尽。',
    );
  }

  Future<void> _consume() async {
    final api = widget.api;
    final aiId = widget.aiAccountId;
    final status = _status;
    if (api == null || aiId == null || status == null || _busy ||
        !_sessionMatches || status.consumed || !status.targetMatches) {
      return;
    }
    final approved = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        key: const Key('history-backfill-consume-disclosure'),
        title: const Text('执行一次性授权？'),
        content: const Text(
          '执行后授权立即用尽，不能再次使用。\n\n'
          '本版本只登记一次性授权；历史加载接线后，会按这次授权执行一次。'
          '已外发内容不可追回。',
        ),
        actions: [
          TextButton(
            key: const Key('history-backfill-consume-cancel'),
            onPressed: () => Navigator.pop(dialog, false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const Key('history-backfill-consume-confirm'),
            onPressed: () => Navigator.pop(dialog, true),
            child: const Text('执行'),
          ),
        ],
      ),
    );
    if (approved != true || !mounted || !_sessionMatches) return;
    await _write(
      () => api.consume(aiId, expectedRevision: status.revision),
      '已执行：授权已用尽（一次性）。',
    );
  }

  Future<void> _revoke() async {
    final api = widget.api;
    final aiId = widget.aiAccountId;
    final status = _status;
    if (api == null || aiId == null || status == null || _busy ||
        !_sessionMatches || status.consumed) {
      return;
    }
    final approved = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        key: const Key('history-backfill-revoke-disclosure'),
        title: const Text('撤销这次授权？'),
        content: const Text('撤销后不会回填任何历史；已经执行的内容无法追回。'),
        actions: [
          TextButton(
            key: const Key('history-backfill-revoke-cancel'),
            onPressed: () => Navigator.pop(dialog, false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const Key('history-backfill-revoke-confirm'),
            onPressed: () => Navigator.pop(dialog, true),
            child: const Text('撤销'),
          ),
        ],
      ),
    );
    if (approved != true || !mounted || !_sessionMatches) return;
    setState(() => _busy = true);
    try {
      await api.revoke(aiId, expectedRevision: status.revision);
      if (!mounted || !_sessionMatches) return;
      setState(() {
        _status = null;
        _notice = '已撤销授权。';
      });
      await _refreshEstimate();
    } catch (_) {
      if (!mounted || !_sessionMatches) return;
      setState(
        () => _notice = '撤销失败或结果未知，请刷新后重试；不会自动重试。',
      );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _write(
    Future<HistoryBackfillStatus> Function() action,
    String success,
  ) async {
    setState(() => _busy = true);
    try {
      final saved = await action();
      if (!mounted || !_sessionMatches) return;
      setState(() {
        _status = saved;
        _revision = saved.revision;
        _notice = success;
      });
      await _refreshEstimate();
    } catch (_) {
      if (!mounted || !_sessionMatches) return;
      setState(
        () => _notice = '保存失败或结果未知，请刷新后重试；不会自动重试。',
      );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _resetForm() {
    setState(() {
      _status = null;
      _choice = _RangeChoice.last7;
      _notice = '上一次授权已用尽；重新选择范围后可再次授权。';
    });
    _refreshEstimate();
  }

  @override
  Widget build(BuildContext context) {
    final bound = widget.api != null && widget.aiAccountId != null;
    return Scaffold(
      appBar: AppBar(
        title: Text(
          widget.aiDisplayName == null
              ? '历史回填'
              : '历史回填 · ${widget.aiDisplayName}',
        ),
        actions: [
          IconButton(
            key: const Key('history-backfill-refresh'),
            tooltip: '刷新授权状态',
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
    panelKey: const Key('history-backfill-session-invalid'),
    icon: Icons.lock_outline_rounded,
    title: '授权状态已清除',
    detail: '登录、锁定或账号已变化；请重新打开页面。',
  );

  Widget _body(BuildContext context, bool bound) {
    if (_loading) {
      return const Center(
        key: ValueKey('history-backfill-loading'),
        child: Padding(
          padding: EdgeInsets.all(JySpace.xl),
          child: JyBusyIndicator(label: '正在读取授权状态'),
        ),
      );
    }
    if (!bound) {
      return CompanionStatusPanel(
        panelKey: const Key('history-backfill-unbound'),
        tone: StatusTone.offline,
        icon: Icons.link_off_rounded,
        title: '还没有连接宿主',
        detail: '历史回填授权需要接入宿主；离线时不授权、不回填。',
      );
    }
    if (_failed) {
      return CompanionStatusPanel(
        panelKey: const Key('history-backfill-failed'),
        tone: StatusTone.error,
        icon: Icons.cloud_off_rounded,
        title: '没能读取授权状态',
        detail: '读取失败，请稍后手动重试；不会自动重试。',
        action: FilledButton.tonal(
          key: const Key('history-backfill-retry'),
          onPressed: _load,
          child: const Text('手动重试'),
        ),
      );
    }
    final status = _status;
    return ListView(
      key: const Key('history-backfill-body'),
      padding: EdgeInsets.zero,
      children: [
        const CompanionHint(
          '默认不回填。只有你选择范围并确认后，才会给这个 AI 一次性历史授权；'
          '执行一次即用尽，已外发内容不可追回。',
        ),
        if (_notice != null)
          Padding(
            padding: const EdgeInsets.only(bottom: JySpace.sm),
            child: Text(
              _notice!,
              key: const Key('history-backfill-notice'),
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ),
        if (status == null || !status.configured)
          RadioGroup<_RangeChoice>(
            groupValue: _choice,
            onChanged: (next) {
              if (next == null || _busy) return;
              setState(() => _choice = next);
              _refreshEstimate();
            },
            child: Column(
              children: [
                _choiceTile(
                  _RangeChoice.last7,
                  '最近 7 天（推荐）',
                  'history-backfill-range-7',
                ),
                _choiceTile(
                  _RangeChoice.custom,
                  '自选天数',
                  'history-backfill-range-custom',
                ),
                if (_choice == _RangeChoice.custom)
                  Padding(
                    padding: const EdgeInsets.only(bottom: JySpace.sm),
                    child: TextField(
                      key: const Key('history-backfill-days'),
                      controller: _customDays,
                      keyboardType: TextInputType.number,
                      decoration: const InputDecoration(
                        labelText: '天数（1–3650）',
                        border: OutlineInputBorder(),
                      ),
                      onChanged: (_) => _refreshEstimate(),
                    ),
                  ),
                _choiceTile(
                  _RangeChoice.all,
                  '全部历史（需二次确认）',
                  'history-backfill-range-all',
                ),
                if (_estimate != null)
                  Padding(
                    key: const Key('history-backfill-estimate'),
                    padding: const EdgeInsets.only(bottom: JySpace.sm),
                    child: JySlab(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '候选 ${_estimate!.messages} 条 · 约 ${_size(_estimate!.approxBytes)}'
                            ' · 量级 ${_magnitudeLabel(_estimate!.magnitude)}',
                          ),
                          Text(
                            '本次上限 $_defaultMaxMessages 条 / ${_size(_defaultMaxBytes)}；'
                            '费用随条数增加；已外发不可追回。',
                            style: Theme.of(context).textTheme.bodySmall,
                          ),
                        ],
                      ),
                    ),
                  )
                else
                  const Padding(
                    padding: EdgeInsets.only(bottom: JySpace.sm),
                    child: Text('选择有效范围后显示条数/字节/量级估算。'),
                  ),
                FilledButton(
                  key: const Key('history-backfill-create'),
                  onPressed: _busy || _estimate == null || !_rangeValid
                      ? null
                      : _confirmCreate,
                  child: const Text('选择范围并授权'),
                ),
              ],
            ),
          )
        else ...[
          Padding(
            key: const Key('history-backfill-status'),
            padding: const EdgeInsets.only(bottom: JySpace.sm),
            child: JySlab(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    status.consumed
                        ? '已用（一次性）'
                        : '已授权，待执行',
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                  Text(
                    '范围：${_rangeLabel(status.rangeDays)}；'
                    '上限 ${status.maxMessages} 条 / ${_size(status.maxBytes ?? 0)}。',
                  ),
                  if (status.consumedAt != null)
                    Text('执行时间：${status.consumedAt}'),
                  if (!status.targetMatches)
                    Text(
                      '接收方已变化：需要重新授权后才能执行。',
                      key: const Key('history-backfill-target-warning'),
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                ],
              ),
            ),
          ),
          if (!status.consumed) ...[
            FilledButton(
              key: const Key('history-backfill-consume'),
              onPressed:
                  _busy || !status.targetMatches ? null : _consume,
              child: const Text('执行一次性授权'),
            ),
            const SizedBox(height: JySpace.sm),
            OutlinedButton(
              key: const Key('history-backfill-revoke'),
              onPressed: _busy ? null : _revoke,
              child: const Text('撤销授权'),
            ),
          ] else
            FilledButton.tonal(
              key: const Key('history-backfill-reset'),
              onPressed: _busy ? null : _resetForm,
              child: const Text('重新授权'),
            ),
        ],
        const SizedBox(height: JySpace.xxl),
      ],
    );
  }

  Widget _choiceTile(_RangeChoice value, String label, String key) =>
      RadioListTile<_RangeChoice>(
        key: Key(key),
        value: value,
        title: Text(label),
      );

  static String _rangeLabel(int? days) =>
      days == null ? '全部历史' : '最近 $days 天';

  static String _size(int bytes) =>
      bytes < 1024 ? '$bytes B' : '${(bytes / 1024).toStringAsFixed(1)} KB';

  static String _magnitudeLabel(String magnitude) => switch (magnitude) {
    'small' => '小',
    'medium' => '中',
    'large' => '大',
    _ => '很大',
  };
}
