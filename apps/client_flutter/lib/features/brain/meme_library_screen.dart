import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

import '../../net/host_connection.dart';
import '../../net/meme_api.dart';
import '../../ui/ui.dart';

/// One owned AI profile selectable in the meme manager.
final class MemeAiProfile {
  const MemeAiProfile({required this.id, required this.displayName});

  final String id;
  final String displayName;
}

/// FR-47 three-layer meme library manager.
///
/// The host remains the authority for every rule: built-in general entries are
/// read-only, circle entries are shared but creator-managed, and personal
/// entries are isolated to one owner/AI pair. AI proposals are shown only in a
/// separate pending section and cannot become memes without the owner's explicit
/// confirmation. Without host bindings the surface stays an honest unbound
/// state instead of inventing content. A failed read distinguishes a host that
/// predates the meme routes (update the host) from a transient outage and from
/// an invalid response; every case fails closed and retries only on an explicit
/// user action.
class MemeLibraryScreen extends StatefulWidget {
  const MemeLibraryScreen({
    super.key,
    this.loadProfiles,
    this.loadMemes,
    this.createMeme,
    this.updateMeme,
    this.deleteMeme,
    this.loadProposals,
    this.decideProposal,
    this.sessionContext,
    this.sessionChanges,
  });

  final Future<List<MemeAiProfile>> Function()? loadProfiles;
  final Future<List<MemeItem>> Function(String aiId)? loadMemes;
  final Future<MemeItem> Function(String aiId, MemeDraft draft)? createMeme;
  final Future<MemeItem> Function(String aiId, String memeId, MemeDraft draft)?
  updateMeme;
  final Future<void> Function(String aiId, String memeId)? deleteMeme;
  final Future<List<MemeProposal>> Function(String aiId)? loadProposals;
  final Future<MemeDecisionResult> Function(
    String aiId,
    String proposalId,
    MemeProposalDecision decision,
  )?
  decideProposal;

  /// Active runtime identity, used to discard stale state after relogin/lock.
  final Object? Function()? sessionContext;
  final Listenable? sessionChanges;

  @override
  State<MemeLibraryScreen> createState() => _MemeLibraryScreenState();
}

/// The honest flavours of a failed 梗库 read. The fail-closed contract is the
/// same for all of them: show no content, offer a manual retry, never retry
/// automatically. Only the diagnosis and the actionable copy differ.
enum _MemeLoadFailure { outdatedHost, unavailable, malformed }

class _MemeLibraryScreenState extends State<MemeLibraryScreen> {
  List<MemeAiProfile>? _profiles;
  String? _selectedProfile;
  List<MemeItem>? _items;
  List<MemeProposal>? _proposals;
  bool _loading = false;
  _MemeLoadFailure? _failure;
  bool _busy = false;
  bool _sessionInvalid = false;
  String? _notice;
  String _section = 'general';

  late final Object? _openingContext = widget.sessionContext?.call();
  late Listenable? _sessionChanges = widget.sessionChanges;

  bool get _sessionMatches =>
      !_sessionInvalid &&
      (widget.sessionContext == null
          ? true
          : _openingContext != null &&
                widget.sessionContext!() == _openingContext);

  bool get _bound => widget.loadProfiles != null && widget.loadMemes != null;

  @override
  void initState() {
    super.initState();
    _sessionChanges?.addListener(_sessionChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _load();
    });
  }

  @override
  void didUpdateWidget(MemeLibraryScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.sessionChanges, widget.sessionChanges)) {
      _sessionChanges?.removeListener(_sessionChanged);
      _sessionChanges = widget.sessionChanges;
      _sessionChanges?.addListener(_sessionChanged);
    }
    if (!_sessionMatches) _invalidateSession();
  }

  @override
  void dispose() {
    _sessionChanges?.removeListener(_sessionChanged);
    super.dispose();
  }

  void _sessionChanged() {
    if (mounted && !_sessionMatches) _invalidateSession();
  }

  void _invalidateSession() {
    if (_sessionInvalid) return;
    setState(() {
      _sessionInvalid = true;
      _profiles = null;
      _items = null;
      _proposals = null;
      _loading = false;
      _failure = null;
      _busy = false;
      _notice = null;
    });
  }

  /// Classifies one failed load into copy the owner can act on. The API layer
  /// already maps the host answer into [MemeLibraryReadException]; the raw
  /// types remain here because profile discovery (and any loader wired
  /// directly) can still surface them.
  _MemeLoadFailure _classify(Object error) {
    if (error is MemeLibraryReadException) {
      return switch (error.reason) {
        MemeLibraryReadFailure.outdatedHost => _MemeLoadFailure.outdatedHost,
        MemeLibraryReadFailure.unavailable => _MemeLoadFailure.unavailable,
        MemeLibraryReadFailure.malformed => _MemeLoadFailure.malformed,
      };
    }
    if (error is HostRequestException) {
      // A 404 from any owner/meme read is a missing capability; every other
      // host code is a transient failure, never a stale-host diagnosis.
      return error.failure.code == FailureCode.notFound
          ? _MemeLoadFailure.outdatedHost
          : _MemeLoadFailure.unavailable;
    }
    if (error is FormatException) return _MemeLoadFailure.malformed;
    // IOException/TimeoutException/StateError and unknown loader errors are
    // transient; the connection copy is the honest one for them.
    return _MemeLoadFailure.unavailable;
  }

  static String _failureTitle(_MemeLoadFailure failure) => switch (failure) {
    _MemeLoadFailure.outdatedHost => '宿主还没有梗库接口',
    _MemeLoadFailure.unavailable => '暂时无法读取梗库',
    _MemeLoadFailure.malformed => '梗库响应无效',
  };

  static String _failureDetail(_MemeLoadFailure failure) => switch (failure) {
    _MemeLoadFailure.outdatedHost => '当前宿主版本较旧，未提供梗库接口；请更新宿主后再试。',
    _MemeLoadFailure.unavailable => '读取宿主失败，不会自动重试。请检查连接后手动重试。',
    _MemeLoadFailure.malformed => '宿主返回的数据无法识别，未显示任何条目；不会自动重试，请稍后手动重试。',
  };

  Future<void> _load() async {
    if (!_bound || !_sessionMatches || _loading) return;
    setState(() {
      _loading = true;
      _failure = null;
      _notice = null;
    });
    try {
      final profiles = _profiles ?? await widget.loadProfiles!();
      if (!mounted || !_sessionMatches) return;
      if (profiles.isEmpty) {
        setState(() {
          _profiles = const <MemeAiProfile>[];
          _selectedProfile = null;
          _items = const <MemeItem>[];
          _proposals = const <MemeProposal>[];
          _loading = false;
        });
        return;
      }
      var selected = _selectedProfile;
      if (selected == null ||
          !profiles.any((profile) => profile.id == selected)) {
        selected = profiles.first.id;
      }
      final items = await widget.loadMemes!(selected);
      if (!mounted || !_sessionMatches) return;
      final proposals = widget.loadProposals == null
          ? const <MemeProposal>[]
          : await widget.loadProposals!(selected);
      if (!mounted || !_sessionMatches) return;
      setState(() {
        _profiles = List<MemeAiProfile>.unmodifiable(profiles);
        _selectedProfile = selected;
        _items = List<MemeItem>.unmodifiable(items);
        _proposals = List<MemeProposal>.unmodifiable(proposals);
        _loading = false;
      });
    } catch (error) {
      if (!mounted || !_sessionMatches) return;
      setState(() {
        _loading = false;
        _failure = _classify(error);
        _items = null;
        _proposals = null;
      });
    }
  }

  Future<void> _selectProfile(String? id) async {
    if (id == null || id == _selectedProfile || _busy) return;
    _selectedProfile = id;
    setState(() {
      _items = null;
      _proposals = null;
    });
    await _load();
  }

  List<MemeItem> get _sectionItems => <MemeItem>[
    for (final item in _items ?? const <MemeItem>[])
      if (item.layer.name == _section) item,
  ];

  String? get _layersPurpose => switch (_section) {
    'general' => '内置梗随版本更新，所有 AI 共用且只读；这里不提供新增、编辑或删除。',
    'circle' => '圈内梗由你自定义并宿主圈子共享；只有创建者能编辑或删除。',
    'personal' => '个人梗仅你与这个 AI 可见，也是 AI 提议经你批准后进入的层。',
    _ => null,
  };

  Future<void> _create() async {
    final action = widget.createMeme;
    final profile = _selectedProfile;
    if (action == null || profile == null || _busy) return;
    final layer = _section == 'circle' ? MemeLayer.circle : MemeLayer.personal;
    final draft = await showDialog<MemeDraft>(
      context: context,
      builder: (_) => _MemeEditorDialog(layer: layer),
    );
    if (draft == null || !mounted) return;
    setState(() {
      _busy = true;
      _notice = null;
    });
    try {
      final saved = await action(profile, draft);
      if (!mounted || !_sessionMatches) return;
      setState(() {
        _items = List<MemeItem>.unmodifiable(<MemeItem>[...?_items, saved]);
        _notice = '宿主已保存「${saved.reply}」。';
      });
    } catch (_) {
      if (!mounted || !_sessionMatches) return;
      setState(() => _notice = '保存结果未知或失败，请重新读取后再试；不会自动重试。');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _edit(MemeItem item) async {
    final action = widget.updateMeme;
    final profile = _selectedProfile;
    if (action == null || profile == null || !item.canEdit || _busy) return;
    final draft = await showDialog<MemeDraft>(
      context: context,
      builder: (_) => _MemeEditorDialog(layer: item.layer, existing: item),
    );
    if (draft == null || !mounted) return;
    setState(() {
      _busy = true;
      _notice = null;
    });
    try {
      final saved = await action(profile, item.id, draft);
      if (!mounted || !_sessionMatches) return;
      setState(() {
        _items = List<MemeItem>.unmodifiable(<MemeItem>[
          for (final row in _items ?? const <MemeItem>[])
            if (row.id == item.id) saved else row,
        ]);
        _notice = '宿主已更新「${saved.reply}」。';
      });
    } catch (_) {
      if (!mounted || !_sessionMatches) return;
      setState(() => _notice = '更新结果未知或失败，请重新读取后再试；不会自动重试。');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _delete(MemeItem item) async {
    final action = widget.deleteMeme;
    final profile = _selectedProfile;
    if (action == null || profile == null || !item.canEdit || _busy) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('删除这条梗？'),
        content: Text('「${item.reply}」将从宿主的梗库删除，无法撤销。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const Key('meme-delete-confirm'),
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('确认删除'),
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
      await action(profile, item.id);
      if (!mounted || !_sessionMatches) return;
      setState(() {
        _items = List<MemeItem>.unmodifiable(<MemeItem>[
          for (final row in _items ?? const <MemeItem>[])
            if (row.id != item.id) row,
        ]);
        _notice = '宿主已删除该梗。';
      });
    } catch (_) {
      if (!mounted || !_sessionMatches) return;
      setState(() => _notice = '删除结果未知或失败，请重新读取后再试；不会自动重试。');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _decide(
    MemeProposal proposal,
    MemeProposalDecision decision,
  ) async {
    final action = widget.decideProposal;
    final profile = _selectedProfile;
    if (action == null || profile == null || _busy) return;
    final approving = decision == MemeProposalDecision.approve;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(approving ? '批准这条 AI 提议？' : '拒绝这条 AI 提议？'),
        content: Text(
          approving
              ? '批准后会进入个人梗；只有你与当前 AI 可见。未批准前它不会生效。'
              : '拒绝后不会创建梗，提议从待批准列表移除。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const Key('meme-decision-confirm'),
            onPressed: () => Navigator.pop(dialogContext, true),
            child: Text(approving ? '批准' : '拒绝'),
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
      final result = await action(profile, proposal.id, decision);
      if (!mounted || !_sessionMatches) return;
      setState(() {
        _proposals = List<MemeProposal>.unmodifiable(<MemeProposal>[
          for (final row in _proposals ?? const <MemeProposal>[])
            if (row.id != proposal.id) row,
        ]);
        final meme = result.meme;
        if (meme != null) {
          _items = List<MemeItem>.unmodifiable(<MemeItem>[...?_items, meme]);
        }
        _notice = approving ? '已批准，梗已加入个人层。' : '已拒绝，未创建任何梗。';
      });
    } catch (_) {
      if (!mounted || !_sessionMatches) return;
      setState(() => _notice = '处理结果未知或失败，请重新读取后再试；不会自动重试。');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final profiles = _profiles;
    final items = _items;
    final failure = _failure;
    return Scaffold(
      appBar: AppBar(
        title: const Text('梗库'),
        actions: [
          IconButton(
            key: const Key('meme-library-refresh'),
            tooltip: '重新读取梗库',
            onPressed: _bound && !_loading && !_busy
                ? () {
                    _profiles = null;
                    _load();
                  }
                : null,
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: !_bound
          ? const _MemeState(
              key: Key('meme-library-unbound'),
              icon: Icons.link_off,
              title: '梗库尚未接入宿主',
              detail: '梗库需要接入宿主连接后显示；此处不会展示本地编造的内容。',
            )
          : _sessionInvalid
          ? const _MemeState(
              key: Key('meme-library-session-invalid'),
              icon: Icons.lock_outline,
              title: '登录状态已变化',
              detail: '登录或锁定状态已变化，请返回设置后重新打开梗库。',
            )
          : failure != null && items == null
          ? _MemeState(
              key: const Key('meme-library-failed'),
              icon: Icons.cloud_off,
              title: _failureTitle(failure),
              detail: _failureDetail(failure),
              action: FilledButton.icon(
                key: const Key('meme-library-retry'),
                onPressed: _load,
                icon: const Icon(Icons.refresh),
                label: const Text('重试'),
              ),
            )
          : _loading && items == null
          ? const Center(
              key: Key('meme-library-loading'),
              child: CircularProgressIndicator(),
            )
          : profiles != null && profiles.isEmpty
          ? const _MemeState(
              key: Key('meme-library-no-ai'),
              icon: Icons.smart_toy_outlined,
              title: '还没有可管理的 AI',
              detail: '创建自己的 AI 后，才能查看它的圈内梗与个人梗。',
            )
          : ListView(
              padding: const EdgeInsets.all(16),
              children: [
                if (_loading)
                  const Padding(
                    padding: EdgeInsets.only(bottom: 12),
                    child: LinearProgressIndicator(),
                  ),
                if (profiles != null && profiles.length > 1)
                  DropdownButtonFormField<String>(
                    key: const Key('meme-library-ai'),
                    initialValue: _selectedProfile,
                    decoration: const InputDecoration(labelText: '选择 AI'),
                    items: [
                      for (final profile in profiles)
                        DropdownMenuItem(
                          value: profile.id,
                          child: Text(profile.displayName),
                        ),
                    ],
                    onChanged: _busy ? null : _selectProfile,
                  ),
                if (profiles != null && profiles.length == 1)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: Text(
                      '当前 AI：${profiles.single.displayName}',
                      style: theme.textTheme.titleSmall,
                    ),
                  ),
                SegmentedButton<String>(
                  key: const Key('meme-layer-tabs'),
                  segments: const [
                    ButtonSegment(value: 'general', label: Text('通用')),
                    ButtonSegment(value: 'circle', label: Text('圈内')),
                    ButtonSegment(value: 'personal', label: Text('个人')),
                    ButtonSegment(value: 'proposals', label: Text('待批准')),
                  ],
                  selected: {_section},
                  onSelectionChanged: _busy
                      ? null
                      : (selection) {
                          setState(() {
                            _section = selection.single;
                            _notice = null;
                          });
                        },
                ),
                const SizedBox(height: 12),
                if (_section == 'proposals')
                  Text(
                    'AI 会从对话中提议新梗，但未批准不会生效；批准后才进入个人梗。',
                    style: theme.textTheme.bodySmall,
                  )
                else
                  Text(_layersPurpose!, style: theme.textTheme.bodySmall),
                const SizedBox(height: 12),
                if (_notice case final notice?)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 12),
                    child: JyBanner(
                      key: const Key('meme-library-notice'),
                      message: notice,
                      kind: JyBannerKind.info,
                    ),
                  ),
                if (_section != 'proposals' &&
                    _section != 'general' &&
                    _canWrite)
                  Align(
                    alignment: Alignment.centerLeft,
                    child: FilledButton.icon(
                      key: const Key('meme-library-create'),
                      onPressed: _busy ? null : _create,
                      icon: const Icon(Icons.add),
                      label: Text(_section == 'circle' ? '新增圈内梗' : '新增个人梗'),
                    ),
                  ),
                if (_section == 'proposals')
                  ..._proposalSection(theme)
                else if (_sectionItems.isEmpty)
                  const _MemeState(
                    key: Key('meme-library-empty'),
                    icon: Icons.inbox_outlined,
                    title: '这一层还没有梗',
                    detail: '空状态就是当前事实；不会用本地示例填充。',
                  )
                else
                  for (final item in _sectionItems)
                    _MemeCard(
                      key: Key('meme-item-${item.id}'),
                      item: item,
                      onEdit: _canWrite && item.canEdit
                          ? () => _edit(item)
                          : null,
                      onDelete: _canWrite && item.canEdit
                          ? () => _delete(item)
                          : null,
                    ),
              ],
            ),
    );
  }

  bool get _canWrite =>
      widget.createMeme != null ||
      widget.updateMeme != null ||
      widget.deleteMeme != null;

  List<Widget> _proposalSection(ThemeData theme) {
    final proposals = _proposals ?? const <MemeProposal>[];
    if (proposals.isEmpty) {
      return const [
        _MemeState(
          key: Key('meme-library-empty'),
          icon: Icons.task_alt,
          title: '没有待批准的梗',
          detail: 'AI 提案会出现在这里；任何提议在批准前都不会生效。',
        ),
      ];
    }
    return [
      for (final proposal in proposals)
        Card(
          key: Key('meme-proposal-${proposal.id}'),
          margin: const EdgeInsets.only(bottom: 8),
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(proposal.reply, style: theme.textTheme.titleMedium),
                if (proposal.regexTriggers.isNotEmpty)
                  Text('触发模式：${proposal.regexTriggers.join('，')}'),
                if (proposal.reason case final reason?)
                  Text('理由：$reason', style: theme.textTheme.bodySmall),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  children: [
                    FilledButton(
                      key: Key('meme-approve-${proposal.id}'),
                      onPressed: _busy || widget.decideProposal == null
                          ? null
                          : () =>
                                _decide(proposal, MemeProposalDecision.approve),
                      child: const Text('批准并加入个人梗'),
                    ),
                    TextButton(
                      key: Key('meme-reject-${proposal.id}'),
                      onPressed: _busy || widget.decideProposal == null
                          ? null
                          : () =>
                                _decide(proposal, MemeProposalDecision.reject),
                      child: const Text('拒绝'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
    ];
  }
}

class _MemeCard extends StatelessWidget {
  const _MemeCard({
    super.key,
    required this.item,
    required this.onEdit,
    required this.onDelete,
  });

  final MemeItem item;
  final VoidCallback? onEdit;
  final VoidCallback? onDelete;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final details = <String>[
      if (item.keywords.isNotEmpty) '触发词：${item.keywords.join('，')}',
      if (item.regexTriggers.isNotEmpty) '触发模式：${item.regexTriggers.join('，')}',
      if (item.occasion case final occasion?) '场合：$occasion',
      if (item.expiresAt case final expiry?)
        '失效：${expiry.toLocal().toIso8601String().substring(0, 10)}',
      switch (item.source) {
        MemeSource.builtin => '内置只读',
        MemeSource.user => '你创建',
        MemeSource.aiApproved => 'AI 提议，已批准',
      },
    ];
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      child: ListTile(
        title: Text(item.reply, style: theme.textTheme.titleMedium),
        subtitle: Text(details.join('\n')),
        isThreeLine: details.length > 1,
        trailing: onEdit == null && onDelete == null
            ? null
            : Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (onEdit != null)
                    IconButton(
                      key: Key('meme-edit-${item.id}'),
                      tooltip: '编辑',
                      onPressed: onEdit,
                      icon: const Icon(Icons.edit_outlined),
                    ),
                  if (onDelete != null)
                    IconButton(
                      key: Key('meme-delete-${item.id}'),
                      tooltip: '删除',
                      onPressed: onDelete,
                      icon: const Icon(Icons.delete_outline),
                    ),
                ],
              ),
      ),
    );
  }
}

class _MemeState extends StatelessWidget {
  const _MemeState({
    super.key,
    required this.icon,
    required this.title,
    required this.detail,
    this.action,
  });

  final IconData icon;
  final String title;
  final String detail;
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 40, color: theme.colorScheme.onSurfaceVariant),
            const SizedBox(height: 12),
            Text(title, style: theme.textTheme.titleMedium),
            const SizedBox(height: 8),
            Text(detail, textAlign: TextAlign.center),
            if (action != null) ...[const SizedBox(height: 16), action!],
          ],
        ),
      ),
    );
  }
}

class _MemeEditorDialog extends StatefulWidget {
  const _MemeEditorDialog({required this.layer, this.existing});

  final MemeLayer layer;
  final MemeItem? existing;

  @override
  State<_MemeEditorDialog> createState() => _MemeEditorDialogState();
}

class _MemeEditorDialogState extends State<_MemeEditorDialog> {
  late final TextEditingController _reply = TextEditingController(
    text: widget.existing?.reply ?? '',
  );
  late final TextEditingController _triggers = TextEditingController(
    text: widget.existing?.regexTriggers.join('，') ?? '',
  );
  late final TextEditingController _keywords = TextEditingController(
    text: widget.existing?.keywords.join('，') ?? '',
  );
  late String _occasion = widget.existing?.occasion ?? '';
  late DateTime? _expiresAt = widget.existing?.expiresAt;
  String? _error;

  @override
  void dispose() {
    _reply.dispose();
    _triggers.dispose();
    _keywords.dispose();
    super.dispose();
  }

  List<String> _split(TextEditingController controller) => [
    for (final value in controller.text.split(RegExp(r'[,，]')))
      if (value.trim().isNotEmpty) value.trim(),
  ];

  void _save() {
    final reply = _reply.text.trim();
    if (reply.isEmpty) {
      setState(() => _error = '请填写梗的短回复。');
      return;
    }
    final triggers = _split(_triggers);
    for (final trigger in triggers) {
      try {
        RegExp(trigger);
      } on FormatException {
        setState(() => _error = '正则触发模式无效：$trigger');
        return;
      }
    }
    final draft = MemeDraft(
      layer: widget.layer,
      reply: reply,
      regexTriggers: triggers,
      keywords: _split(_keywords),
      occasion: _occasion.isEmpty ? null : _occasion,
      relationship: widget.existing?.relationship,
      expiresAt: _expiresAt,
    );
    try {
      draft.validate(update: widget.existing != null);
    } on FormatException catch (error) {
      setState(() => _error = error.message);
      return;
    }
    Navigator.pop(context, draft);
  }

  @override
  Widget build(BuildContext context) {
    final layerName = widget.layer == MemeLayer.circle ? '圈内' : '个人';
    return AlertDialog(
      title: Text(widget.existing == null ? '新增$layerName梗' : '编辑$layerName梗'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              key: const Key('meme-form-reply'),
              controller: _reply,
              autofocus: true,
              maxLength: 120,
              decoration: const InputDecoration(
                labelText: '回复',
                hintText: '命中时 S1 说的短句',
              ),
            ),
            TextField(
              key: const Key('meme-form-keywords'),
              controller: _keywords,
              decoration: const InputDecoration(labelText: '触发词（逗号分隔）'),
            ),
            TextField(
              key: const Key('meme-form-triggers'),
              controller: _triggers,
              decoration: const InputDecoration(labelText: '正则触发模式（可选，逗号分隔）'),
            ),
            DropdownButtonFormField<String>(
              key: const Key('meme-form-occasion'),
              initialValue: _occasion,
              decoration: const InputDecoration(labelText: '适用场合'),
              items: const [
                DropdownMenuItem(value: '', child: Text('不限')),
                DropdownMenuItem(value: 'private', child: Text('私聊')),
                DropdownMenuItem(value: 'group', child: Text('群聊')),
              ],
              onChanged: (value) => setState(() => _occasion = value ?? ''),
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: Text(
                    _expiresAt == null
                        ? '未设置失效时间'
                        : '失效：${_expiresAt!.toLocal().toIso8601String().substring(0, 10)}',
                  ),
                ),
                TextButton(
                  key: const Key('meme-form-expiry'),
                  onPressed: () async {
                    final now = DateTime.now();
                    final picked = await showDatePicker(
                      context: context,
                      initialDate: _expiresAt ?? now,
                      firstDate: now,
                      lastDate: now.add(const Duration(days: 3650)),
                    );
                    if (picked != null) {
                      setState(
                        () => _expiresAt = DateTime.utc(
                          picked.year,
                          picked.month,
                          picked.day,
                        ),
                      );
                    }
                  },
                  child: const Text('选择失效日期'),
                ),
              ],
            ),
            if (_error case final error?)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(
                  error,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              ),
          ],
        ),
      ),
      actions: [
        TextButton(
          key: const Key('meme-form-cancel'),
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const Key('meme-form-save'),
          onPressed: _save,
          child: const Text('保存'),
        ),
      ],
    );
  }
}
