import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/shell_view_model.dart';
import '../../net/ai_config_write_api.dart';
import '../../net/host_connection.dart';
import '../../net/model_diagnostics_api.dart';
import '../../net/owner_ai_direct_api.dart';
import '../../net/owner_ai_readiness_api.dart';
import '../../ui/ui.dart';

/// First FR-57 slice. Later capabilities must add tabs here instead of silently
/// routing their writes through one of these three bindings.
enum ModelHubTab { overview, text, imageGen }

/// Independent model-access page for one owner session.
///
/// All displayed values come from the injected host-facing readers. The page
/// never invents a provider, model, readiness state or credential. Saving a
/// binding is followed by an explicit binding-list read before it is reported
/// as confirmed.
class ModelHubScreen extends StatefulWidget {
  const ModelHubScreen({
    super.key,
    this.writer,
    this.resolveIdentity,
    this.readBindings,
    this.readProviders,
    this.session,
    this.ownedAiAccountIds = const <String>[],
    this.initialTab = ModelHubTab.overview,
  });

  final AiConfigWriter? writer;
  final Future<OwnedAiProfileIdentity> Function(String aiAccountId)?
  resolveIdentity;
  final Future<ConfigurationRead<List<OwnerModelBinding>>> Function(
    OwnedAiProfileIdentity identity,
  )?
  readBindings;
  final Future<DiagnosticsRead<List<ProviderConfigView>>> Function()?
  readProviders;

  /// The opening Settings route pins the original owner/session/connection.
  final ({ShellViewModel model, bool Function() isCurrent})? session;
  final List<String> ownedAiAccountIds;
  final ModelHubTab initialTab;

  @override
  State<ModelHubScreen> createState() => _ModelHubScreenState();
}

class _ModelHubScreenState extends State<ModelHubScreen>
    with SingleTickerProviderStateMixin {
  static final _modelControl = RegExp(r'[\x00-\x1f\x7f-\x9f]');

  late final TabController _tabs;
  late final ({ShellViewModel model, bool Function() isCurrent})? _session;
  final _textModel = TextEditingController();
  final _imageModel = TextEditingController();

  String? _selected;
  OwnedAiProfileIdentity? _identity;
  bool _resolving = false;
  int _identityGeneration = 0;
  String? _identityNotice;

  List<ProviderConfigView> _providers = const [];
  bool _providersLoading = false;
  bool _providersNoticeIsError = false;
  String? _providersNotice;
  int _providersGeneration = 0;

  List<OwnerModelBinding> _bindings = const [];
  bool _bindingsKnown = false;
  bool _bindingsLoading = false;
  String? _bindingsNotice;
  int _bindingsGeneration = 0;

  String _textCapability = 'chat';
  String? _textProviderId;
  String? _imageProviderId;
  bool _busy = false;
  String? _writeMessage;
  bool _writeError = false;
  bool _sessionLost = false;

  @override
  void initState() {
    super.initState();
    _session = widget.session;
    _session?.model.addListener(_onSessionChanged);
    _tabs = TabController(
      length: ModelHubTab.values.length,
      initialIndex: widget.initialTab.index,
      vsync: this,
    );
    if (widget.ownedAiAccountIds.isNotEmpty) {
      _selected = widget.ownedAiAccountIds.first;
    }
    if (!_sessionMatches) {
      _invalidateSession();
      return;
    }
    _loadProviders();
    if (_selected != null) _resolveIdentity();
  }

  @override
  void didUpdateWidget(covariant ModelHubScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!_sessionLost && !_sessionMatches) {
      setState(_invalidateSession);
    }
  }

  @override
  void dispose() {
    _session?.model.removeListener(_onSessionChanged);
    _tabs.dispose();
    _textModel.dispose();
    _imageModel.dispose();
    super.dispose();
  }

  bool get _sessionMatches {
    final session = _session;
    final selected = _selected;
    return widget.session == session &&
        (session == null ||
            (session.isCurrent() &&
                (selected == null ||
                    session.model.ownAiAccounts.any(
                      (ai) => ai.accountId == selected && !ai.disabled,
                    ))));
  }

  bool _checkSession() {
    _onSessionChanged();
    return mounted && !_sessionLost;
  }

  void _onSessionChanged() {
    if (mounted && !_sessionLost && !_sessionMatches) {
      setState(_invalidateSession);
    }
  }

  void _invalidateSession() {
    _sessionLost = true;
    _selected = null;
    _identity = null;
    _resolving = false;
    _identityGeneration++;
    _bindingsGeneration++;
    _providersGeneration++;
    _identityNotice = null;
    _bindingsNotice = null;
    _bindingsKnown = false;
    _providersNotice = null;
    _providersNoticeIsError = false;
    _providers = const [];
    _bindings = const [];
    _textProviderId = null;
    _imageProviderId = null;
    _textModel.clear();
    _imageModel.clear();
    _writeMessage = null;
    _busy = false;
  }

  Future<void> _loadProviders() async {
    if (!_checkSession() || _providersLoading) return;
    final read = widget.readProviders;
    if (read == null) {
      setState(() {
        _providers = const [];
        _providersNotice = '未连接宿主；无法读取提供商列表。';
        _providersNoticeIsError = true;
      });
      return;
    }
    final generation = ++_providersGeneration;
    setState(() {
      _providersLoading = true;
      _providersNotice = null;
      _providersNoticeIsError = false;
    });
    DiagnosticsRead<List<ProviderConfigView>> result;
    try {
      result = await read();
    } catch (_) {
      result = const DiagnosticsRead.unavailable();
    }
    if (!mounted ||
        _sessionLost ||
        generation != _providersGeneration ||
        !_sessionMatches) {
      return;
    }
    setState(() {
      _providersLoading = false;
      if (result.status == DiagnosticsReadStatus.loaded) {
        _providers = result.value ?? const [];
        _providersNotice = _providers.isEmpty ? '暂无已保存的 Provider。' : null;
        _providersNoticeIsError = false;
      } else {
        _providersNotice = _readFailureText(result.status, '提供商列表');
        _providersNoticeIsError = true;
      }
    });
  }

  void _selectAi(String? account) {
    if (!_checkSession() ||
        _busy ||
        account == null ||
        account == _selected ||
        !widget.ownedAiAccountIds.contains(account)) {
      return;
    }
    setState(() {
      _selected = account;
      _identity = null;
      _identityNotice = null;
      _bindings = const [];
      _bindingsKnown = false;
      _bindingsNotice = null;
      _bindingsGeneration++;
      _textProviderId = null;
      _imageProviderId = null;
      _textModel.clear();
      _imageModel.clear();
      _writeMessage = null;
    });
    _resolveIdentity();
  }

  Future<void> _resolveIdentity() async {
    if (!_checkSession()) return;
    final account = _selected;
    final resolve = widget.resolveIdentity;
    if (account == null || resolve == null) {
      setState(() {
        _identity = null;
        _identityNotice = account == null ? null : '未连接宿主；无法解析 AI 档案。';
      });
      return;
    }
    final generation = ++_identityGeneration;
    setState(() {
      _resolving = true;
      _identity = null;
      _identityNotice = null;
      _bindings = const [];
      _bindingsKnown = false;
      _bindingsNotice = null;
    });
    try {
      final identity = await resolve(account);
      if (!_checkSession() ||
          generation != _identityGeneration ||
          _selected != account) {
        return;
      }
      setState(() {
        _identity = identity;
        _resolving = false;
      });
      await _loadBindings();
    } catch (_) {
      if (!mounted ||
          _sessionLost ||
          generation != _identityGeneration ||
          _selected != account) {
        return;
      }
      setState(() {
        _resolving = false;
        _identityNotice = '无法解析该 AI 档案；请重新选择或稍后重试。';
      });
    }
  }

  Future<bool> _loadBindings({bool force = false}) async {
    if (!_checkSession() || (_bindingsLoading && !force)) return false;
    final read = widget.readBindings;
    final identity = _identity;
    if (identity == null) return false;
    if (read == null) {
      setState(() {
        _bindings = const [];
        _bindingsKnown = false;
        _bindingsLoading = false;
        _bindingsNotice = '未提供绑定读取能力；不能确认当前绑定。';
      });
      return false;
    }
    final generation = ++_bindingsGeneration;
    setState(() {
      _bindingsLoading = true;
      _bindingsNotice = null;
    });
    ConfigurationRead<List<OwnerModelBinding>> result;
    try {
      result = await read(identity);
    } catch (_) {
      if (!mounted ||
          _sessionLost ||
          generation != _bindingsGeneration ||
          !identical(identity, _identity) ||
          !_sessionMatches) {
        return false;
      }
      setState(() {
        _bindingsLoading = false;
        _bindings = const [];
        _bindingsKnown = false;
        _bindingsNotice = '当前绑定读取失败，请稍后重试。';
      });
      return false;
    }
    if (!mounted ||
        _sessionLost ||
        generation != _bindingsGeneration ||
        !identical(identity, _identity) ||
        !_sessionMatches) {
      return false;
    }
    var confirmed = false;
    setState(() {
      _bindingsLoading = false;
      if (result.status == ConfigurationReadStatus.configurationPresent) {
        _bindings = result.value ?? const [];
        _bindingsKnown = true;
        _bindingsNotice = _bindings.isEmpty ? '当前 AI 暂无已保存绑定。' : null;
        confirmed = true;
      } else if (result.status == ConfigurationReadStatus.unconfigured) {
        _bindings = const [];
        _bindingsKnown = true;
        _bindingsNotice = '当前 AI 暂无已保存绑定。';
        confirmed = true;
      } else {
        _bindings = const [];
        _bindingsKnown = false;
        _bindingsNotice = switch (result.status) {
          ConfigurationReadStatus.denied => '无权限读取当前绑定。',
          ConfigurationReadStatus.ownershipUnknown => 'AI 所属关系或绑定状态无法确认。',
          ConfigurationReadStatus.personaMissing => 'AI 档案状态异常，未能读取当前绑定。',
          _ => '当前绑定读取失败，请稍后重试。',
        };
      }
    });
    return confirmed;
  }

  String _readFailureText(DiagnosticsReadStatus status, String target) =>
      switch (status) {
        DiagnosticsReadStatus.notFound => '$target不存在或当前账号不可见。',
        DiagnosticsReadStatus.denied => '无权限读取$target。',
        DiagnosticsReadStatus.unavailable => '$target未能读取，请稍后重试。',
        DiagnosticsReadStatus.rateLimited => '$target读取受到限流，请稍后重试。',
        DiagnosticsReadStatus.unconfigured => '$target尚未配置。',
        DiagnosticsReadStatus.unknown => '$target读取失败，响应无法确认。',
        DiagnosticsReadStatus.loaded => '',
      };

  List<ProviderConfigView> _providersFor(String capability) => [
    for (final provider in _providers)
      if (provider.enabled && provider.capabilities.contains(capability))
        provider,
  ];

  bool _validModel(String value) =>
      value.isNotEmpty &&
      value.trim() == value &&
      !_modelControl.hasMatch(value);

  String? _modelError(TextEditingController controller) {
    final value = controller.text;
    if (value.isEmpty) return null;
    if (value.trim().isEmpty || value.trim() != value) {
      return '模型 ID 不能为空，且前后不能有空格。';
    }
    if (_modelControl.hasMatch(value)) return '模型 ID 不能包含控制字符。';
    return null;
  }

  bool _canSave(String capability, String? providerId, String model) {
    if (_busy ||
        _resolving ||
        _identity == null ||
        widget.writer == null ||
        providerId == null ||
        !_validModel(model)) {
      return false;
    }
    return _providersFor(capability)
        .any((provider) => provider.id == providerId);
  }

  String _failureText(HostRequestException error) =>
      switch (error.failure.code) {
        FailureCode.unauthenticated || FailureCode.forbidden => '未认证或无权限。',
        FailureCode.invalidArgument => '请求被拒绝：参数无效。',
        FailureCode.rateLimited => '请求过于频繁，请稍后再试。',
        FailureCode.conflict => '状态冲突，请重新读取后再保存。',
        FailureCode.modelUnavailable => 'Provider 已停用或不具备该能力。',
        FailureCode.notFound => 'AI 档案或 Provider 不存在。',
        _ => '保存失败或结果未知；请重新读取确认，未自动重试。',
      };

  Future<void> _saveBinding(String capability) async {
    if (!_checkSession()) return;
    final identity = _identity;
    final writer = widget.writer;
    final isText = capability == 'chat' || capability == 'chatFast';
    final providerId = isText ? _textProviderId : _imageProviderId;
    final controller = isText ? _textModel : _imageModel;
    if (identity == null ||
        writer == null ||
        !_canSave(capability, providerId, controller.text)) {
      return;
    }
    final account = _selected;
    final model = controller.text;
    bool current() =>
        mounted &&
        !_sessionLost &&
        _sessionMatches &&
        _selected == account &&
        identical(_identity, identity);
    setState(() {
      _busy = true;
      _writeMessage = null;
      _writeError = false;
    });
    try {
      switch (capability) {
        case 'chat':
          await writer.setChatBinding(
            identity.profileId,
            providerId: providerId!,
            model: model,
          );
        case 'chatFast':
          await writer.setChatFastBinding(
            identity.profileId,
            providerId: providerId!,
            model: model,
          );
        case 'imageGen':
          await writer.setImageBinding(
            identity.profileId,
            providerId: providerId!,
            model: model,
          );
      }
      if (!current()) return;
      final confirmed = await _loadBindings(force: true);
      if (!current()) return;
      setState(() {
        _busy = false;
        _writeError = !confirmed;
        _writeMessage = confirmed
            ? '$capability 绑定已保存；已重新读取。'
            : '$capability 绑定写入已提交，但确认读取失败；请刷新后核对。';
      });
    } catch (error) {
      if (!current()) return;
      setState(() {
        _busy = false;
        _writeError = true;
        _writeMessage = switch (error) {
          HostRequestException() => _failureText(error),
          FormatException() => error.message,
          _ => '保存失败或结果未知；请重新读取确认，未自动重试。',
        };
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_sessionLost) {
      return Scaffold(
        appBar: AppBar(title: const Text('模型接入')),
        body: const Padding(
          key: Key('model-hub-session-invalid'),
          padding: EdgeInsets.all(JySpace.lg),
          child: Text('登录状态或 AI 账户已变更。请返回设置后重新打开模型接入。'),
        ),
      );
    }
    return Scaffold(
      appBar: AppBar(title: const Text('模型接入')),
      body: SafeArea(
        child: Column(
          children: [
            _aiSelector(),
            TabBar(
              controller: _tabs,
              tabs: const [
                Tab(key: Key('model-hub-tab-overview'), text: '概览'),
                Tab(key: Key('model-hub-tab-text'), text: '文本对话'),
                Tab(key: Key('model-hub-tab-image'), text: '生图'),
              ],
            ),
            Expanded(
              child: TabBarView(
                controller: _tabs,
                children: [_overviewTab(), _textTab(), _imageTab()],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _aiSelector() {
    if (widget.ownedAiAccountIds.isEmpty) {
      return const Padding(
        padding: EdgeInsets.fromLTRB(
          JySpace.lg,
          JySpace.md,
          JySpace.lg,
          JySpace.sm,
        ),
        child: Text('没有可配置的自有 AI；请先在“我的 AI”刷新。'),
      );
    }
    final selected = widget.ownedAiAccountIds.contains(_selected)
        ? _selected
        : null;
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        JySpace.lg,
        JySpace.sm,
        JySpace.lg,
        JySpace.xs,
      ),
      child: InputDecorator(
        decoration: const InputDecoration(labelText: '当前自有 AI'),
        child: DropdownButton<String>(
          key: const Key('model-hub-ai-select'),
          value: selected,
          isExpanded: true,
          underline: const SizedBox.shrink(),
          items: [
            for (final id in widget.ownedAiAccountIds)
              DropdownMenuItem<String>(
                value: id,
                child: Text(_aiLabel(id), overflow: TextOverflow.ellipsis),
              ),
          ],
          onChanged: _busy ? null : _selectAi,
        ),
      ),
    );
  }

  String _aiLabel(String id) {
    final ai = _session?.model.ownAiAccounts
        .where((item) => item.accountId == id)
        .firstOrNull;
    return ai == null ? id : '${ai.displayName} · $id';
  }

  Widget _overviewTab() => ListView(
    key: const PageStorageKey('model-hub-overview'),
    padding: const EdgeInsets.all(JySpace.lg),
    children: [
      Text(
        '这里显示宿主已保存的配置，不代表模型已获授权或当前可用。密钥只显示宿主返回的掩码。',
        style: Theme.of(context).textTheme.bodySmall
            ?.copyWith(color: JyPalette.of(context).text2),
      ),
      const SizedBox(height: JySpace.lg),
      _sectionTitle('当前 AI 绑定'),
      const SizedBox(height: JySpace.sm),
      _bindingSummary(),
      const SizedBox(height: JySpace.xl),
      Row(
        children: [
          Expanded(child: _sectionTitle('已保存的 Provider')),
          IconButton(
            key: const Key('model-hub-providers-refresh'),
            tooltip: '刷新 Provider 列表',
            onPressed: _providersLoading || _busy ? null : _loadProviders,
            icon: _providersLoading
                ? const SizedBox.square(
                    dimension: 20,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.refresh),
          ),
        ],
      ),
      if (_providersNotice != null)
        Padding(
          key: const Key('model-hub-provider-status'),
          padding: const EdgeInsets.only(bottom: JySpace.sm),
          child: Text(
            _providersNotice!,
            style: TextStyle(
              color: _providersNoticeIsError
                  ? JyPalette.of(context).danger
                  : JyPalette.of(context).text2,
            ),
          ),
        ),
      if (_providers.isEmpty && !_providersLoading)
        const Text('保存 Provider 后，可在这里查看其能力与绑定。')
      else
        for (final provider in _providers) _providerCard(provider),
    ],
  );

  Widget _providerCard(ProviderConfigView provider) {
    final palette = JyPalette.of(context);
    return Card(
      key: ValueKey('model-hub-provider-${provider.id}'),
      margin: const EdgeInsets.only(bottom: JySpace.md),
      child: Padding(
        padding: const EdgeInsets.all(JySpace.lg),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    provider.name,
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                ),
                Chip(
                  visualDensity: VisualDensity.compact,
                  label: Text(provider.enabled ? '已启用' : '已停用'),
                ),
              ],
            ),
            const SizedBox(height: JySpace.xs),
            Text(provider.baseUrl, style: TextStyle(color: palette.text2)),
            const SizedBox(height: JySpace.xs),
            Text(
              provider.keyMask,
              key: ValueKey('provider-key-${provider.id}'),
            ),
            const SizedBox(height: JySpace.sm),
            Text(
              '能力：${provider.capabilities.join(' · ')}',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ],
        ),
      ),
    );
  }

  Widget _bindingSummary() {
    final children = <Widget>[];
    if (_resolving) {
      children.add(const Text('正在解析 AI 档案…'));
    } else if (_identityNotice != null) {
      children.add(Text(_identityNotice!));
      children.add(
        Align(
          alignment: AlignmentDirectional.centerStart,
          child: TextButton.icon(
            key: const Key('model-hub-identity-retry'),
            onPressed: _busy ? null : _resolveIdentity,
            icon: const Icon(Icons.refresh),
            label: const Text('重试解析档案'),
          ),
        ),
      );
    } else if (_identity == null) {
      children.add(const Text('尚未解析 AI 档案；无法读取绑定。'));
    } else {
      if (_bindingsKnown) {
        for (final capability in const ['chat', 'chatFast', 'imageGen']) {
          final binding = _bindings
              .where((item) => item.capability == capability)
              .firstOrNull;
          children.add(
            Padding(
              padding: const EdgeInsets.only(bottom: JySpace.md),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    capability,
                    style: Theme.of(context).textTheme.labelLarge,
                  ),
                  const SizedBox(height: JySpace.xs),
                  if (binding == null)
                    const Text('未绑定')
                  else ...[
                    Text(binding.model),
                    Text(
                      'Provider：${binding.providerId}',
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                  ],
                ],
              ),
            ),
          );
        }
      }
      if (_bindingsLoading) children.add(const Text('正在读取当前绑定…'));
      if (_bindingsNotice != null) {
        children.add(
          Text(_bindingsNotice!, key: const Key('model-hub-binding-status')),
        );
      }
      children.add(
        Align(
          alignment: AlignmentDirectional.centerStart,
          child: TextButton.icon(
            key: const Key('model-hub-bindings-refresh'),
            onPressed: _bindingsLoading || _busy ? null : _loadBindings,
            icon: const Icon(Icons.refresh),
            label: const Text('刷新当前绑定'),
          ),
        ),
      );
    }
    return Card(
      key: const Key('model-hub-binding-summary'),
      child: Padding(
        padding: const EdgeInsets.all(JySpace.lg),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: children,
        ),
      ),
    );
  }

  Widget _textTab() {
    final providers = _providersFor(_textCapability);
    final selected = providers.any((provider) => provider.id == _textProviderId)
        ? _textProviderId
        : null;
    return ListView(
      key: const PageStorageKey('model-hub-text'),
      padding: const EdgeInsets.all(JySpace.lg),
      children: [
        Text(
          'chat 用于主对话；chatFast 用于快速预判。两者是独立绑定，不会互相覆盖。',
          style: Theme.of(context).textTheme.bodyMedium,
        ),
        const SizedBox(height: JySpace.lg),
        InputDecorator(
          decoration: const InputDecoration(labelText: '绑定能力'),
          child: DropdownButton<String>(
            key: const Key('text-capability-select'),
            value: _textCapability,
            isExpanded: true,
            underline: const SizedBox.shrink(),
            items: const [
              DropdownMenuItem(value: 'chat', child: Text('chat')),
              DropdownMenuItem(value: 'chatFast', child: Text('chatFast')),
            ],
            onChanged: _busy
                ? null
                : (value) {
                    if (value == null || value == _textCapability) return;
                    setState(() {
                      _textCapability = value;
                      _textProviderId = null;
                      _textModel.clear();
                      _writeMessage = null;
                    });
                  },
          ),
        ),
        const SizedBox(height: JySpace.lg),
        _providerDropdown(
          key: const Key('text-binding-provider-select'),
          label: '文本 Provider',
          capability: _textCapability,
          providers: providers,
          selected: selected,
          onChanged: (value) => setState(() {
            _textProviderId = value;
            _writeMessage = null;
          }),
        ),
        const SizedBox(height: JySpace.lg),
        TextField(
          key: const Key('text-binding-model'),
          controller: _textModel,
          enabled: !_busy,
          decoration: InputDecoration(
            labelText: '模型 ID',
            hintText: '例如 gpt-4o-mini',
            helperText: '按 Provider 实际模型 ID 原样填写；不会自动补全或修剪。',
            errorText: _modelError(_textModel),
          ),
          onChanged: (_) => setState(() => _writeMessage = null),
        ),
        const SizedBox(height: JySpace.lg),
        _writeStatus(),
        Align(
          alignment: AlignmentDirectional.centerStart,
          child: FilledButton.icon(
            key: const Key('text-binding-save'),
            onPressed: _canSave(_textCapability, selected, _textModel.text)
                ? () => _saveBinding(_textCapability)
                : null,
            icon: _busy
                ? const SizedBox.square(
                    dimension: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.save_outlined),
            label: Text(_busy ? '保存中…' : '保存文本绑定'),
          ),
        ),
        if (_identityNotice != null) ...[
          const SizedBox(height: JySpace.md),
          Text(_identityNotice!),
        ],
      ],
    );
  }

  Widget _imageTab() {
    final providers = _providersFor('imageGen');
    final selected =
        providers.any((provider) => provider.id == _imageProviderId)
        ? _imageProviderId
        : null;
    return ListView(
      key: const PageStorageKey('model-hub-image'),
      padding: const EdgeInsets.all(JySpace.lg),
      children: [
        const Text('为当前 AI 单独绑定生图模型。保存绑定不会自动开启生图总开关。'),
        const SizedBox(height: JySpace.lg),
        _providerDropdown(
          key: const Key('image-binding-provider-select'),
          label: '生图 Provider',
          capability: 'imageGen',
          providers: providers,
          selected: selected,
          onChanged: (value) => setState(() {
            _imageProviderId = value;
            _writeMessage = null;
          }),
        ),
        const SizedBox(height: JySpace.lg),
        TextField(
          key: const Key('image-binding-model'),
          controller: _imageModel,
          enabled: !_busy,
          decoration: InputDecoration(
            labelText: '生图模型 ID',
            helperText: '仅提交模型 ID；API Key 不会在本页输入或回显。',
            errorText: _modelError(_imageModel),
          ),
          onChanged: (_) => setState(() => _writeMessage = null),
        ),
        const SizedBox(height: JySpace.lg),
        _writeStatus(),
        Align(
          alignment: AlignmentDirectional.centerStart,
          child: FilledButton.icon(
            key: const Key('image-binding-save'),
            onPressed: _canSave('imageGen', selected, _imageModel.text)
                ? () => _saveBinding('imageGen')
                : null,
            icon: const Icon(Icons.save_outlined),
            label: Text(_busy ? '保存中…' : '保存生图绑定'),
          ),
        ),
      ],
    );
  }

  Widget _providerDropdown({
    required Key key,
    required String label,
    required String capability,
    required List<ProviderConfigView> providers,
    required String? selected,
    required ValueChanged<String?> onChanged,
  }) {
    if (providers.isEmpty) {
      return Text(
        _providersLoading
            ? '正在读取 Provider…'
            : '暂无已启用且支持 $capability 的 Provider。',
        key: ValueKey('$key-empty'),
      );
    }
    return InputDecorator(
      decoration: InputDecoration(labelText: label),
      child: DropdownButton<String>(
        key: key,
        value: selected,
        isExpanded: true,
        underline: const SizedBox.shrink(),
        hint: const Text('选择已保存的 Provider'),
        items: [
          for (final provider in providers)
            DropdownMenuItem<String>(
              value: provider.id,
              child: Text(
                '${provider.name} · ${provider.id}',
                overflow: TextOverflow.ellipsis,
              ),
            ),
        ],
        onChanged: _busy ? null : onChanged,
      ),
    );
  }

  Widget _writeStatus() {
    final message = _writeMessage;
    if (message == null) return const SizedBox.shrink();
    final color = _writeError
        ? JyPalette.of(context).danger
        : JyPalette.of(context).success;
    return Semantics(
      container: true,
      liveRegion: true,
      child: Padding(
        key: const Key('model-hub-write-status'),
        padding: const EdgeInsets.only(bottom: JySpace.md),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(
              _writeError ? Icons.error_outline : Icons.check_circle_outline,
              color: color,
            ),
            const SizedBox(width: JySpace.sm),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    _writeError ? '失败/未知' : '成功',
                    key: const Key('model-hub-write-state'),
                    style: TextStyle(color: color),
                  ),
                  Text(message, style: TextStyle(color: color)),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _sectionTitle(String title) => Semantics(
    header: true,
    child: Text(title, style: Theme.of(context).textTheme.titleMedium),
  );
}
