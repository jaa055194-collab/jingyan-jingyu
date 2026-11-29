import 'dart:async';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/status_panel.dart';
import '../../net/host_connection.dart';
import '../../net/own_ai_api.dart';
import '../../net/time_capsules_api.dart';
import '../../ui/ui.dart';

/// CR-02 时间胶囊页面（v2 设计系统）。
///
/// 真实语义：
/// * 列表只展示宿主返回的元数据，永不预取/展示正文；未到期行只显示锁定状态。
/// * “查看内容”是显式动作：先确认，再请求宿主；只有宿主回执后才显示正文。
/// * 取消仅在宿主回执成功后刷新；失败不假装成功、不自动重试。
/// * 无连接/读取失败/空列表都是诚实状态，不伪造胶囊。
class TimeCapsulesScreen extends StatefulWidget {
  const TimeCapsulesScreen({
    super.key,
    this.loadCapsules,
    this.createCapsule,
    this.cancelCapsule,
    this.readContent,
    this.listOwnedAi,
    this.sessionContext,
    this.sessionChanges,
  });

  /// 宿主读取器；为空时页面显示诚实不可用态。
  final Future<TimeCapsuleList> Function()? loadCapsules;
  final Future<TimeCapsuleSummary> Function({
    required String aiAccountId,
    required String content,
    required DateTime openAt,
  })?
  createCapsule;
  final Future<void> Function(String capsuleId)? cancelCapsule;
  final Future<TimeCapsuleContent> Function(String capsuleId)? readContent;

  /// 复用既有本人 AI 列表 API（[OwnAiApi.list]），不新建第二套读取。
  final Future<List<OwnedAiAccount>> Function()? listOwnedAi;

  /// 会话身份；锁定/切换账号后即使切回来也保持清除（同其它敏感页）。
  final Object? Function()? sessionContext;
  final Listenable? sessionChanges;

  @override
  State<TimeCapsulesScreen> createState() => _TimeCapsulesScreenState();
}

class _TimeCapsulesScreenState extends State<TimeCapsulesScreen> {
  List<TimeCapsuleSummary>? _capsules;
  DateTime? _serverNow;
  bool _loading = false;
  bool _failed = false;
  List<OwnedAiAccount>? _ownedAi;
  bool _aiLoadFailed = false;
  bool _aiLoading = false;
  String? _busyCapsuleId;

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
    _loadOwnedAi();
  }

  @override
  void didUpdateWidget(TimeCapsulesScreen oldWidget) {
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

  void _onSessionChanged() {
    if (mounted && !_sessionMatches) _invalidateSession();
  }

  void _invalidateSession() {
    if (_sessionInvalid) return;
    setState(() {
      _sessionInvalid = true;
      _capsules = null;
      _serverNow = null;
      _ownedAi = null;
      _loading = false;
      _failed = false;
      _aiLoadFailed = false;
      _busyCapsuleId = null;
    });
  }

  Future<void> _load() async {
    final loader = widget.loadCapsules;
    if (loader == null || !mounted || !_sessionMatches || _loading) return;
    setState(() {
      _loading = true;
      _failed = false;
    });
    try {
      final page = await loader();
      if (!mounted || !_sessionMatches) return;
      setState(() {
        _capsules = List.unmodifiable(page.capsules);
        _serverNow = page.serverNow;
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

  Future<void> _loadOwnedAi() async {
    final loader = widget.listOwnedAi;
    if (loader == null || _aiLoading) return;
    setState(() {
      _aiLoading = true;
      _aiLoadFailed = false;
    });
    try {
      final list = await loader();
      if (!mounted || !_sessionMatches) return;
      setState(() {
        _ownedAi = List.unmodifiable(list);
        _aiLoading = false;
      });
    } catch (_) {
      if (!mounted || !_sessionMatches) return;
      setState(() {
        _aiLoading = false;
        _aiLoadFailed = true;
      });
    }
  }

  DateTime get _now => _serverNow ?? DateTime.now().toUtc();

  String _aiLabel(String accountId) {
    for (final ai in _ownedAi ?? const <OwnedAiAccount>[]) {
      if (ai.accountId == accountId) return ai.displayName;
    }
    return accountId;
  }

  bool _locked(TimeCapsuleSummary capsule) =>
      capsule.status == 'sealed' && _now.isBefore(capsule.openAt);

  bool _canView(TimeCapsuleSummary capsule) =>
      capsule.status != 'cancelled' && !_now.isBefore(capsule.openAt);

  bool _canCancel(TimeCapsuleSummary capsule) =>
      capsule.status == 'sealed' && _now.isBefore(capsule.openAt);

  String _statusLabel(TimeCapsuleSummary capsule) {
    if (capsule.status == 'cancelled') return '已取消';
    if (capsule.status == 'delivered') return '已投递';
    if (_locked(capsule)) return '未到开启时间 · 内容已加密';
    return '已到期 · 等待投递';
  }

  IconData _statusIcon(TimeCapsuleSummary capsule) {
    if (capsule.status == 'cancelled') return Icons.block_outlined;
    if (capsule.status == 'delivered') return Icons.mark_email_read_outlined;
    return _locked(capsule)
        ? Icons.lock_outline_rounded
        : Icons.schedule_outlined;
  }

  static String _formatTime(DateTime value) {
    final local = value.toLocal();
    String two(int number) => number.toString().padLeft(2, '0');
    return '${local.year}-${two(local.month)}-${two(local.day)} '
        '${two(local.hour)}:${two(local.minute)}';
  }

  Future<void> _openCreate() async {
    final create = widget.createCapsule;
    if (create == null) return;
    if (_ownedAi == null && !_aiLoading) await _loadOwnedAi();
    if (!mounted) return;
    await showJySheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (_) => JySessionDismiss(
        changes: _sessionChanges,
        active: () => _sessionMatches,
        child: _CreateCapsuleSheet(
          create: create,
          ownedAi: _ownedAi ?? const <OwnedAiAccount>[],
          aiLoadFailed: _aiLoadFailed,
          now: _now,
          onCreated: _load,
        ),
      ),
    );
  }

  Future<void> _view(TimeCapsuleSummary capsule) async {
    final read = widget.readContent;
    if (read == null) return;
    await showJySheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (_) => JySessionDismiss(
        changes: _sessionChanges,
        active: () => _sessionMatches,
        child: _ViewCapsuleDialog(capsule: capsule, read: read),
      ),
    );
  }

  Future<void> _cancel(TimeCapsuleSummary capsule) async {
    final cancel = widget.cancelCapsule;
    if (cancel == null) return;
    final confirmed = await showJyDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        key: const Key('capsule-cancel-dialog'),
        title: const Text('取消这个时间胶囊？'),
        content: const Text('取消后不再投递，正文将保持加密且不可再读。仅未到期且未投递的胶囊可以取消。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('保留'),
          ),
          FilledButton(
            key: const Key('capsule-cancel-confirm'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('确认取消'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted || !_sessionMatches) return;
    setState(() => _busyCapsuleId = capsule.id);
    try {
      await cancel(capsule.id);
      if (!mounted || !_sessionMatches) return;
      await _load();
    } catch (_) {
      if (!mounted) return;
      // 写操作结果不确定：不重试、不假装成功，提示刷新核对。
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('取消未确认成功；请刷新核对当前状态，页面不会自动重试。')),
      );
    } finally {
      if (mounted) setState(() => _busyCapsuleId = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    if (!_sessionMatches) {
      return Scaffold(
        appBar: AppBar(title: const Text('时间胶囊')),
        body: SafeArea(
          child: StatusPanel(
            key: const Key('capsules-session-invalid'),
            icon: Icons.lock_outline_rounded,
            title: '胶囊信息已清除',
            detail: '登录、锁定或账号已变化；请重新打开时间胶囊。',
            fill: true,
          ),
        ),
      );
    }
    final bound = widget.loadCapsules != null;
    return Scaffold(
      appBar: AppBar(title: const Text('时间胶囊')),
      body: SafeArea(
        child: Padding(
          padding: EdgeInsets.symmetric(
            horizontal: MediaQuery.sizeOf(context).width < 720
                ? JySpace.pageNarrow
                : JySpace.pageWide,
          ),
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.symmetric(vertical: JySpace.sm),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        _loading ? '正在读取宿主胶囊…' : '正文只在服务端到期后解密；列表不含正文，本页不自动重试。',
                        style: Theme.of(context).textTheme.bodySmall
                            ?.copyWith(color: palette.text3),
                      ),
                    ),
                    TextButton.icon(
                      key: const Key('capsules-refresh'),
                      onPressed: _loading || !bound ? null : _load,
                      icon: const Icon(Icons.refresh_rounded, size: 18),
                      label: const Text('刷新'),
                    ),
                  ],
                ),
              ),
              if (_loading && _capsules != null)
                Padding(
                  padding: const EdgeInsets.only(bottom: JySpace.sm),
                  child: JyBusyIndicator(label: '正在刷新胶囊', linear: true),
                ),
              Expanded(child: _body(bound)),
            ],
          ),
        ),
      ),
      floatingActionButton: bound
          ? FloatingActionButton.extended(
              key: const Key('capsules-create'),
              onPressed: _openCreate,
              icon: const Icon(Icons.edit_outlined),
              label: const Text('写一封时间胶囊'),
            )
          : null,
    );
  }

  Widget _body(bool bound) {
    final Widget child;
    if (!bound) {
      child = StatusPanel(
        key: const Key('capsules-unbound'),
        tone: StatusTone.offline,
        icon: Icons.link_off_rounded,
        title: '还没有连接宿主',
        detail: '时间胶囊需要接入已认证的宿主连接后显示；本页不会在本地伪造胶囊。',
        fill: true,
      );
    } else if (_loading && _capsules == null) {
      child = Center(
        key: const ValueKey('capsules-loading'),
        child: const JyBusyIndicator(label: '正在读取时间胶囊'),
      );
    } else if (_failed && _capsules == null) {
      child = StatusPanel(
        key: const Key('capsules-failed'),
        tone: StatusTone.error,
        icon: Icons.cloud_off_rounded,
        title: '没能读取时间胶囊',
        detail: '读取失败，请稍后重试；不会自动重试。',
        fill: true,
        action: FilledButton.tonal(
          key: const Key('capsules-retry'),
          onPressed: _load,
          child: const Text('手动重试'),
        ),
      );
    } else {
      child = KeyedSubtree(
        key: const ValueKey('capsules-content'),
        child: _content(),
      );
    }
    return JySwitcher(child: child);
  }

  Widget _content() {
    final capsules = _capsules ?? const <TimeCapsuleSummary>[];
    final children = <Widget>[
      Padding(
        padding: const EdgeInsets.only(bottom: JySpace.sm),
        child: Text(
          _ownedAi == null
              ? 'AI 名称尚未加载，暂以账户标识显示；不影响胶囊状态。'
              : '目标 AI：从你的 AI 账户中选择；投递只在既有已同意的私聊中进行。',
          key: const Key('capsules-ai-note'),
          style: Theme.of(context).textTheme.bodySmall
              ?.copyWith(color: JyPalette.of(context).text3),
        ),
      ),
      if (capsules.isEmpty)
        Padding(
          key: const Key('capsules-empty'),
          padding: const EdgeInsets.only(top: JySpace.xl),
          child: StatusPanel(
            icon: Icons.hourglass_empty_rounded,
            title: '还没有时间胶囊',
            detail: '写一段话给未来某天的 AI；到期后若你们已有已同意的私聊，AI 会把这段话发给你。',
          ),
        )
      else
        for (var index = 0; index < capsules.length; index++)
          Padding(
            padding: const EdgeInsets.only(bottom: JySpace.md),
            child: JyEntrance(
              index: index,
              child: _capsuleCard(capsules[index]),
            ),
          ),
      const SizedBox(height: JySpace.xxl),
    ];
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

  Widget _capsuleCard(TimeCapsuleSummary capsule) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    final locked = _locked(capsule);
    final delivered = capsule.status == 'delivered';
    final statusColor = capsule.status == 'cancelled'
        ? palette.text3
        : delivered
        ? palette.success
        : locked
        ? palette.text3
        : palette.warning;
    final canView = _canView(capsule);
    final canCancel = _canCancel(capsule);
    final busy = _busyCapsuleId == capsule.id;
    return JySlab(
      key: Key('capsule-row-${capsule.id}'),
      padding: const EdgeInsets.all(JySpace.lg),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              JyIconTile(
                icon: delivered
                    ? Icons.mark_email_read_outlined
                    : locked
                    ? Icons.lock_outline_rounded
                    : Icons.hourglass_bottom_rounded,
                color: statusColor,
              ),
              const SizedBox(width: JySpace.md),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      '给 ${_aiLabel(capsule.aiAccountId)}',
                      style: text.titleMedium?.copyWith(color: palette.text1),
                    ),
                    Text(
                      '开启时间 ${_formatTime(capsule.openAt)}',
                      style: text.bodySmall?.copyWith(color: palette.text3),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: JySpace.sm),
          Row(
            key: Key('capsule-status-${capsule.id}'),
            children: [
              ExcludeSemantics(
                child: Icon(_statusIcon(capsule), size: 16, color: statusColor),
              ),
              const SizedBox(width: JySpace.xs),
              Expanded(
                child: Text(
                  _statusLabel(capsule),
                  style: text.bodyMedium?.copyWith(color: statusColor),
                ),
              ),
            ],
          ),
          if (canView || canCancel)
            Padding(
              padding: const EdgeInsets.only(top: JySpace.sm),
              child: Wrap(
                spacing: JySpace.sm,
                children: [
                  if (canView)
                    TextButton.icon(
                      key: Key('capsule-view-${capsule.id}'),
                      onPressed: busy ? null : () => _view(capsule),
                      icon: const Icon(Icons.visibility_outlined, size: 18),
                      label: const Text('查看内容'),
                    ),
                  if (canCancel)
                    TextButton.icon(
                      key: Key('capsule-cancel-${capsule.id}'),
                      onPressed: busy ? null : () => _cancel(capsule),
                      icon: const Icon(Icons.delete_outline, size: 18),
                      label: const Text('取消胶囊'),
                    ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

/// 创建 sheet：正文 ≤4000、开启日期时间选择、目标 AI 从既有本人 AI 列表选择。
class _CreateCapsuleSheet extends StatefulWidget {
  const _CreateCapsuleSheet({
    required this.create,
    required this.ownedAi,
    required this.aiLoadFailed,
    required this.now,
    required this.onCreated,
  });

  final Future<TimeCapsuleSummary> Function({
    required String aiAccountId,
    required String content,
    required DateTime openAt,
  })
  create;
  final List<OwnedAiAccount> ownedAi;
  final bool aiLoadFailed;
  final DateTime now;
  final Future<void> Function() onCreated;

  @override
  State<_CreateCapsuleSheet> createState() => _CreateCapsuleSheetState();
}

class _CreateCapsuleSheetState extends State<_CreateCapsuleSheet> {
  final _content = TextEditingController();
  String? _aiAccountId;
  late DateTime _openAt;
  String? _error;
  bool _submitting = false;

  @override
  void initState() {
    super.initState();
    final usable = widget.ownedAi.where((ai) => !ai.disabled).toList();
    _aiAccountId = usable.isEmpty ? null : usable.first.accountId;
    _openAt = _defaultOpenAt(widget.now);
  }

  static DateTime _defaultOpenAt(DateTime now) {
    final localNow = now.toLocal();
    var candidate = DateTime(
      localNow.year,
      localNow.month,
      localNow.day,
      20,
      0,
    );
    if (!candidate.isAfter(localNow.add(const Duration(hours: 1)))) {
      candidate = candidate.add(const Duration(days: 1));
    }
    return candidate;
  }

  @override
  void dispose() {
    _content.dispose();
    super.dispose();
  }

  Future<void> _pickOpenAt() async {
    final initial = _openAt;
    final date = await showDatePicker(
      context: context,
      initialDate: initial,
      firstDate: DateTime(widget.now.toLocal().year),
      lastDate: widget.now.toLocal().add(const Duration(days: 3650)),
      helpText: '选择开启日期',
    );
    if (date == null || !mounted) return;
    final time = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(initial),
      helpText: '选择开启时间',
    );
    if (time == null || !mounted) return;
    setState(() {
      _openAt = DateTime(
        date.year,
        date.month,
        date.day,
        time.hour,
        time.minute,
      );
    });
  }

  Future<void> _submit() async {
    if (_submitting) return;
    final content = _content.text;
    final aiAccountId = _aiAccountId;
    if (aiAccountId == null) {
      setState(() => _error = '请先创建并选择一个自己的 AI 账户。');
      return;
    }
    if (content.trim().isEmpty) {
      setState(() => _error = '正文不能为空。');
      return;
    }
    if (content.length > TimeCapsulesApi.maxContentLength) {
      setState(() => _error = '正文最多 4000 个字符。');
      return;
    }
    if (!_openAt.isAfter(widget.now.toLocal())) {
      setState(() => _error = '开启时间必须晚于现在（以宿主时间为准）。');
      return;
    }
    setState(() {
      _submitting = true;
      _error = null;
    });
    try {
      await widget.create(
        aiAccountId: aiAccountId,
        content: content,
        openAt: _openAt.toUtc(),
      );
      if (!mounted) return;
      Navigator.of(context).pop();
      await widget.onCreated();
    } catch (_) {
      if (!mounted) return;
      // 写操作结果不确定：不重试、不假装成功。
      setState(() {
        _submitting = false;
        _error = '创建未确认成功；请关闭后刷新核对，页面不会自动重试。';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    final usableAi = widget.ownedAi.where((ai) => !ai.disabled).toList();
    return Padding(
      padding: EdgeInsets.only(
        left: JySpace.lg,
        right: JySpace.lg,
        top: JySpace.sm,
        bottom: MediaQuery.viewInsetsOf(context).bottom + JySpace.lg,
      ),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              '写一封时间胶囊',
              style: text.titleLarge?.copyWith(color: palette.text1),
            ),
            const SizedBox(height: JySpace.xs),
            Text(
              '正文由宿主加密保存；开启时间到达前，任何路径都不会解密或显示正文。',
              style: text.bodySmall?.copyWith(color: palette.text3),
            ),
            const SizedBox(height: JySpace.lg),
            if (usableAi.isEmpty)
              Text(
                widget.aiLoadFailed
                    ? '没能读取你的 AI 列表；无法选择目标 AI。请稍后刷新重试。'
                    : '你还没有可用的 AI 账户；请先在设置中创建。',
                key: const Key('capsule-create-ai-empty'),
                style: text.bodyMedium?.copyWith(color: palette.warning),
              )
            else
              InputDecorator(
                decoration: const InputDecoration(labelText: '目标 AI'),
                child: DropdownButton<String>(
                  key: const Key('capsule-create-ai'),
                  value: _aiAccountId,
                  isExpanded: true,
                  underline: const SizedBox.shrink(),
                  items: [
                    for (final ai in usableAi)
                      DropdownMenuItem<String>(
                        value: ai.accountId,
                        child: Text('${ai.displayName} · ${ai.accountId}'),
                      ),
                  ],
                  onChanged: _submitting
                      ? null
                      : (value) => setState(() => _aiAccountId = value),
                ),
              ),
            const SizedBox(height: JySpace.md),
            TextField(
              key: const Key('capsule-create-content'),
              controller: _content,
              enabled: !_submitting,
              maxLines: 5,
              maxLength: TimeCapsulesApi.maxContentLength,
              decoration: const InputDecoration(
                labelText: '正文',
                hintText: '写给未来某天的 AI……',
                alignLabelWithHint: true,
              ),
            ),
            const SizedBox(height: JySpace.sm),
            InputDecorator(
              decoration: const InputDecoration(labelText: '开启时间'),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      _TimeCapsulesScreenState._formatTime(_openAt.toUtc()),
                      key: const Key('capsule-create-open-at-label'),
                      style: text.bodyMedium?.copyWith(color: palette.text1),
                    ),
                  ),
                  TextButton(
                    key: const Key('capsule-create-open-at'),
                    onPressed: _submitting ? null : _pickOpenAt,
                    child: const Text('选择日期时间'),
                  ),
                ],
              ),
            ),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.only(top: JySpace.sm),
                child: Text(
                  _error!,
                  key: const Key('capsule-create-error'),
                  style: text.bodyMedium?.copyWith(color: palette.danger),
                ),
              ),
            const SizedBox(height: JySpace.md),
            FilledButton(
              key: const Key('capsule-create-submit'),
              onPressed: _submitting ? null : _submit,
              child: Text(_submitting ? '正在创建…' : '密封保存'),
            ),
          ],
        ),
      ),
    );
  }
}

/// 到期查看：先确认，只有宿主回执的正文才展示。
class _ViewCapsuleDialog extends StatefulWidget {
  const _ViewCapsuleDialog({required this.capsule, required this.read});

  final TimeCapsuleSummary capsule;
  final Future<TimeCapsuleContent> Function(String capsuleId) read;

  @override
  State<_ViewCapsuleDialog> createState() => _ViewCapsuleDialogState();
}

class _ViewCapsuleDialogState extends State<_ViewCapsuleDialog> {
  String? _content;
  String? _note;
  bool _reading = false;

  Future<void> _read() async {
    if (_reading) return;
    setState(() {
      _reading = true;
      _note = null;
    });
    try {
      final result = await widget.read(widget.capsule.id);
      if (!mounted) return;
      setState(() {
        _content = result.content;
        _reading = false;
      });
    } on HostRequestException catch (error) {
      if (!mounted) return;
      setState(() {
        _reading = false;
        _note = error.failure.code == FailureCode.conflict
            ? '宿主拒绝解密：胶囊可能尚未到期或已取消。正文不会提前显示。'
            : '读取失败；没有自动重试。';
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _reading = false;
        _note = '读取失败；没有自动重试。';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    // v2 底部 sheet：与创建 sheet 同形态；确认前不请求正文。
    return Padding(
      key: const Key('capsule-view-dialog'),
      padding: const EdgeInsets.all(JySpace.lg),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              '查看时间胶囊内容',
              style: text.titleLarge?.copyWith(color: palette.text1),
            ),
            const SizedBox(height: JySpace.md),
            if (_content == null) ...[
              Text(
                '宿主将在本机解密，并经已认证连接返回正文。确认现在查看？',
                style: text.bodyMedium?.copyWith(color: palette.text2),
              ),
              const SizedBox(height: JySpace.sm),
              Text(
                '开启时间 ${_TimeCapsulesScreenState._formatTime(widget.capsule.openAt)}',
                style: text.bodySmall?.copyWith(color: palette.text3),
              ),
            ] else
              SelectableText(_content!, key: const Key('capsule-view-content')),
            if (_reading)
              const Padding(
                padding: EdgeInsets.only(top: 12),
                child: JyBusyIndicator(label: '正在向宿主确认并读取'),
              ),
            if (_note != null)
              Padding(
                padding: const EdgeInsets.only(top: 12),
                child: Text(
                  _note!,
                  key: const Key('capsule-view-error'),
                  style: text.bodyMedium?.copyWith(color: palette.danger),
                ),
              ),
            const SizedBox(height: JySpace.md),
            Row(
              children: [
                TextButton(
                  key: const Key('capsule-view-close'),
                  onPressed: () => Navigator.of(context).pop(),
                  child: Text(_content == null ? '取消' : '关闭'),
                ),
                const SizedBox(width: JySpace.md),
                if (_content == null)
                  Expanded(
                    child: FilledButton(
                      key: const Key('capsule-view-confirm'),
                      onPressed: _reading ? null : _read,
                      child: const Text('查看'),
                    ),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
