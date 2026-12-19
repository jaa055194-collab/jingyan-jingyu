import 'dart:async';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/status_panel.dart';
import '../../net/ai_config_write_api.dart';
import '../../net/host_connection.dart';
import '../../net/model_access_api.dart';
import '../../net/usage_attempts_api.dart';
import '../../ui/ui.dart';
import 'usage_reconciliation_screen.dart';

enum ModelAccessTab {
  overview,
  text,
  vision,
  image,
  tts,
  asr,
  embedding,
  matrix;

  String get key => switch (this) {
    overview => 'overview',
    text => 'text',
    vision => 'vision',
    image => 'image',
    tts => 'tts',
    asr => 'asr',
    embedding => 'embedding',
    matrix => 'matrix',
  };

  String get label => switch (this) {
    overview => '概览',
    text => '文本对话',
    vision => '视觉理解',
    image => '生图',
    tts => '语音合成',
    asr => '语音识别',
    embedding => '嵌入',
    matrix => '绑定矩阵',
  };
}

/// FR-57/58 model access page. Every capability now has a real host consumer
/// (chat/chatFast/imageGen, call vision, voice TTS/ASR, semantic-memory
/// embedding), so all tabs expose account defaults and per-AI bindings.
/// Unconfigured or disabled providers are shown honestly, never as working.
class ModelAccessScreen extends StatefulWidget {
  const ModelAccessScreen({
    super.key,
    required this.api,
    this.budgetWriter,
    this.usageAttemptsApi,
    this.isSessionCurrent,
  });

  final ModelAccessPort api;

  /// Optional budget write port. Null keeps the page's honest read-only
  /// budget state; non-null enables the inline「配置预算」editor on each
  /// usage card so budget editing no longer lives only in the AI run-config
  /// editor. Callers that already fence this route inject
  /// `AiConfigWriteApi(connection, retryAuthentication: false)`.
  final AiConfigWriter? budgetWriter;

  /// Optional read-only usage attempt reader (R3/T4 用量与对账). Null leaves
  /// the entry visible but honestly inert; a fenced caller injects
  /// `UsageAttemptsClient(connection)`.
  final UsageAttemptsApi? usageAttemptsApi;

  /// Optional session fence. A write started after lock/logout/account switch
  /// must not continue; the wiring owner can supply the runtime's current check.
  final bool Function()? isSessionCurrent;

  @override
  State<ModelAccessScreen> createState() => _ModelAccessScreenState();
}

final class _ProfileData {
  _ProfileData({
    required this.bindings,
    required this.fallbacks,
    required this.usage,
    this.problem,
    this.usageProblem,
  });

  final Map<ModelCapability, AiModelBinding> bindings;
  final List<ChatFallback> fallbacks;
  final ModelUsageOverview? usage;
  final String? problem;
  final String? usageProblem;
}

class _ModelAccessScreenState extends State<ModelAccessScreen> {
  ModelAccessTab _tab = ModelAccessTab.overview;
  bool _loading = true;
  bool _refreshing = false;
  String? _error;
  List<ModelProviderView> _providers = const [];
  Map<ModelCapability, AccountDefaultBinding> _defaults = const {};
  String? _defaultsProblem;
  List<AiProfileTarget> _profiles = const [];
  Map<String, _ProfileData> _profileData = const {};
  Map<String, ProviderCatalog> _catalogs = const {};
  Map<String, String> _catalogProblems = const {};
  Map<String, String> _connectionChecks = const {};
  Map<String, List<String>> _discoveredModels = const {};
  final Set<String> _testing = <String>{};

  ModelAccessPort get api => widget.api;

  bool get _canWrite => widget.isSessionCurrent?.call() ?? true;

  @override
  void initState() {
    super.initState();
    unawaited(_load(initial: true));
  }

  Future<void> _load({bool initial = false, bool force = false}) async {
    if (!initial && _refreshing && !force) return;
    setState(() {
      if (initial) {
        _loading = true;
      } else {
        _refreshing = true;
      }
      _error = null;
    });
    try {
      final providers = await api.loadProviders();
      // One unreadable section must not hide the whole page: account defaults
      // are optional inheritance, while per-AI bindings stay configurable.
      Map<ModelCapability, AccountDefaultBinding> defaults;
      String? defaultsProblem;
      try {
        defaults = await api.loadAccountDefaults();
      } catch (error) {
        defaults = const {};
        final reason = _friendly(error).replaceFirst(RegExp(r'。$'), '');
        defaultsProblem = '账号默认模型暂不可读：$reason；每个 AI 的显式绑定仍可单独配置。';
      }
      final profiles = await api.loadAiProfiles();
      final catalogs = <String, ProviderCatalog>{};
      final catalogProblems = <String, String>{};
      for (final provider in providers) {
        try {
          catalogs[provider.id] = await api.loadProviderCatalog(provider.id);
        } catch (_) {
          catalogProblems[provider.id] = '模型目录暂不可读';
        }
      }
      final profileData = <String, _ProfileData>{};
      for (final profile in profiles) {
        Map<ModelCapability, AiModelBinding> bindings = const {};
        List<ChatFallback> fallbacks = const [];
        String? problem;
        try {
          bindings = await api.loadBindings(profile.profileId);
        } catch (_) {
          problem = '绑定暂不可读';
        }
        try {
          fallbacks = await api.loadChatFallbacks(profile.profileId);
        } catch (_) {
          problem ??= 'fallback 链暂不可读';
        }
        ModelUsageOverview? usage;
        String? usageProblem;
        try {
          usage = await api.loadUsage(profile.profileId);
        } catch (_) {
          usageProblem = '用量/预算暂不可读';
        }
        profileData[profile.profileId] = _ProfileData(
          bindings: bindings,
          fallbacks: fallbacks,
          usage: usage,
          problem: problem,
          usageProblem: usageProblem,
        );
      }
      if (!mounted) return;
      setState(() {
        _providers = providers;
        _defaults = defaults;
        _defaultsProblem = defaultsProblem;
        _profiles = profiles;
        _catalogs = catalogs;
        _catalogProblems = catalogProblems;
        _profileData = profileData;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() => _error = _friendly(error));
    } finally {
      if (mounted) {
        setState(() {
          _loading = false;
          _refreshing = false;
        });
      }
    }
  }

  String _friendly(Object error) {
    if (error is HostRequestException) {
      return switch (error.failure.code) {
        FailureCode.unauthenticated ||
        FailureCode.forbidden => '当前会话无权完成该操作，请解锁或重新登录。',
        FailureCode.conflict => '配置冲突：Provider 可能仍被绑定，请先解除绑定。',
        FailureCode.notFound => '目标已不存在，请刷新后重试。',
        FailureCode.modelUnavailable => 'Provider 不可用，请检查地址、密钥与启用状态。',
        FailureCode.rateLimited => 'Provider 请求过于频繁，请稍后再试。',
        _ => '宿主暂不可用，请稍后重试。',
      };
    }
    if (error is FormatException) return '宿主返回的数据无法识别，已停止解释。';
    return '无法读取模型接入：请检查宿主连接后重试。';
  }

  void _notice(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _mutate(
    Future<void> Function() action, {
    required String success,
  }) async {
    if (!_canWrite) {
      _notice('登录、解锁或账号状态已变更，请重新打开此页。');
      return;
    }
    if (_refreshing) return;
    setState(() => _refreshing = true);
    try {
      await action();
      if (!mounted) return;
      _notice(success);
      await _load(force: true);
    } catch (error) {
      if (mounted) _notice(_friendly(error));
    } finally {
      if (mounted) setState(() => _refreshing = false);
    }
  }

  Future<void> _testProvider(ModelProviderView provider) async {
    if (_testing.contains(provider.id)) return;
    setState(() => _testing.add(provider.id));
    try {
      final models = await api.discoverModels(provider.id);
      if (!mounted) return;
      setState(() {
        _connectionChecks = {
          ..._connectionChecks,
          provider.id: '本次目录连接正常 · ${models.length} 个模型',
        };
        _discoveredModels = {..._discoveredModels, provider.id: models};
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _connectionChecks = {
          ..._connectionChecks,
          provider.id: '连接失败：${_friendly(error)}',
        };
      });
    } finally {
      if (mounted) setState(() => _testing.remove(provider.id));
    }
  }

  Future<void> _addProvider() async {
    final draft = await showDialog<_ProviderDraft>(
      context: context,
      builder: (_) => const _ProviderEditorDialog(),
    );
    if (draft == null || !mounted) return;
    await _mutate(
      () => api.createProvider(
        name: draft.name,
        baseUrl: draft.baseUrl,
        apiKey: draft.apiKey!,
        capabilities: draft.capabilities,
        enabled: draft.enabled,
      ),
      success: 'Provider 已添加',
    );
  }

  Future<void> _editProvider(ModelProviderView provider) async {
    final draft = await showDialog<_ProviderDraft>(
      context: context,
      builder: (_) => _ProviderEditorDialog(provider: provider),
    );
    if (draft == null || !mounted) return;
    await _mutate(
      () => api.updateProvider(
        provider.id,
        name: draft.name,
        baseUrl: draft.baseUrl,
        apiKey: draft.apiKey,
        capabilities: draft.capabilities,
        enabled: draft.enabled,
      ),
      success: 'Provider 已更新',
    );
  }

  Future<void> _deleteProvider(ModelProviderView provider) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: const Text('删除 Provider？'),
        content: Text(
          '将删除「${provider.name}」。宿主会在仍有 AI 绑定时拒绝删除；'
          '删除不会自动改绑，也不会删除已记录用量。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog, false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const Key('provider-delete-confirm'),
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(dialog).colorScheme.error,
              foregroundColor: Theme.of(dialog).colorScheme.onError,
            ),
            onPressed: () => Navigator.pop(dialog, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    await _mutate(
      () => api.deleteProvider(provider.id),
      success: 'Provider 已删除',
    );
  }

  /// Opens the budget editor for one AI profile. The dialog only drafts
  /// values; the write goes through the page's session-fenced [_mutate] and
  /// refreshes the card on success. Unconfigured budgets get editable
  /// suggestions (never silently saved): the user must confirm every field.
  Future<void> _editBudget(AiProfileTarget profile) async {
    final writer = widget.budgetWriter;
    if (writer == null || !_canWrite) return;
    final draft = await showDialog<_BudgetDraft>(
      context: context,
      builder: (_) => _BudgetEditorDialog(
        profileName: profile.displayName,
        initial: _profileData[profile.profileId]?.usage,
      ),
    );
    if (draft == null || !mounted) return;
    await _mutate(
      () => writer.configureBudget(
        profile.profileId,
        dailyTokens: draft.dailyTokens,
        layerLimits: draft.layerLimits,
        capabilityLimits: draft.capabilityLimits,
        offsetMinutes: draft.offsetMinutes,
      ),
      success: '预算已保存',
    );
  }

  Future<void> _editCatalog(ModelProviderView provider) async {
    final catalog =
        _catalogs[provider.id] ??
        ProviderCatalog(models: const [], features: const {});
    final result = await showDialog<_CatalogDraft>(
      context: context,
      builder: (_) => _CatalogEditorDialog(catalog: catalog),
    );
    if (result == null || !mounted) return;
    await _mutate(
      () => api.saveProviderCatalog(
        provider.id,
        models: result.models,
        features: result.features,
      ),
      success: '模型目录已保存',
    );
  }

  Future<void> _editDefault(ModelCapability capability) async {
    final current = _defaults[capability];
    final draft = await showDialog<_BindingDraft>(
      context: context,
      builder: (_) => _BindingEditorDialog(
        title: '账号默认 · ${capability.label}',
        keyName: 'default-editor',
        fieldKey: 'default-model',
        saveKey: 'default-save',
        initialProviderId: current?.providerId,
        initialModel: current?.model,
        providers: _eligibleProviders(capability),
        requireSelection: true,
      ),
    );
    if (draft == null || !mounted) return;
    await _mutate(
      () => api.saveAccountDefault(
        capability,
        providerId: draft.providerId,
        model: draft.model,
      ),
      success: '账号默认已保存',
    );
  }

  Future<void> _clearDefault(ModelCapability capability) async {
    await _mutate(
      () => api.clearAccountDefault(capability),
      success: '账号默认已清除',
    );
  }

  Future<void> _editBinding(
    AiProfileTarget profile,
    ModelCapability capability,
  ) async {
    final current = _profileData[profile.profileId]?.bindings[capability];
    final inherited = _defaults[capability];
    final draft = await showDialog<_BindingDraft>(
      context: context,
      builder: (_) => _BindingEditorDialog(
        title: '${profile.displayName} · ${capability.label}',
        keyName: 'binding-editor',
        fieldKey: 'binding-model',
        saveKey: 'binding-save',
        initialProviderId: current?.providerId ?? inherited?.providerId,
        initialModel: current?.model ?? inherited?.model,
        providers: _eligibleProviders(capability),
        requireSelection: true,
      ),
    );
    if (draft == null || !mounted) return;
    await _mutate(
      () => api.saveBinding(
        profile.profileId,
        capability,
        providerId: draft.providerId,
        model: draft.model,
      ),
      success: '${profile.displayName} 的${capability.label}绑定已保存',
    );
  }

  Future<void> _clearBinding(
    AiProfileTarget profile,
    ModelCapability capability,
  ) async {
    await _mutate(
      () => api.clearBinding(profile.profileId, capability),
      success: '已清除显式绑定；若有账号默认将自动继承',
    );
  }

  Future<void> _editFallbacks(AiProfileTarget profile) async {
    final current = _profileData[profile.profileId]?.fallbacks ?? const [];
    final result = await showDialog<List<ChatFallbackDraft>>(
      context: context,
      builder: (_) => _FallbackEditorDialog(
        initial: current,
        providers: _eligibleProviders(ModelCapability.chat),
      ),
    );
    if (result == null || !mounted) return;
    await _mutate(
      () => api.saveChatFallbacks(profile.profileId, result),
      success: 'fallback 链已保存',
    );
  }

  List<ModelProviderView> _eligibleProviders(ModelCapability capability) => [
    for (final provider in _providers)
      if (provider.enabled && provider.capabilities.contains(capability))
        provider,
  ];

  String _providerName(String id) {
    for (final provider in _providers) {
      if (provider.id == id) return provider.name;
    }
    return '未知 Provider';
  }

  bool _providerEnabled(String id) {
    for (final provider in _providers) {
      if (provider.id == id) return provider.enabled;
    }
    return false;
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      key: const Key('model-access-screen'),
      appBar: AppBar(
        title: const Text('模型接入'),
        actions: [
          if (_refreshing)
            const Padding(
              padding: EdgeInsets.symmetric(horizontal: JySpace.md),
              child: Center(
                child: SizedBox.square(
                  dimension: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
              ),
            ),
          IconButton(
            key: const Key('model-access-refresh'),
            tooltip: '刷新',
            onPressed: _loading || _refreshing ? null : () => _load(),
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: SafeArea(
        child: _loading
            ? const Center(
                key: Key('model-access-loading'),
                child: CircularProgressIndicator(),
              )
            : _error != null
            ? _ErrorPanel(message: _error!, onRetry: () => _load(initial: true))
            : Column(
                children: [
                  _tabBar(),
                  Expanded(child: _tabContent()),
                ],
              ),
      ),
      floatingActionButton: _loading || _error != null
          ? null
          : FloatingActionButton.extended(
              key: const Key('model-access-add-provider'),
              onPressed: _refreshing ? null : _addProvider,
              icon: const Icon(Icons.add),
              label: const Text('添加 Provider'),
            ),
    );
  }

  Widget _tabBar() {
    return DecoratedBox(
      decoration: BoxDecoration(
        border: Border(
          bottom: BorderSide(color: JyPalette.of(context).hairline),
        ),
      ),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(
          horizontal: JySpace.pageNarrow,
          vertical: JySpace.sm,
        ),
        child: Row(
          children: [
            for (final tab in ModelAccessTab.values)
              Padding(
                padding: const EdgeInsets.only(right: JySpace.sm),
                child: ChoiceChip(
                  key: Key('model-access-tab-${tab.key}'),
                  label: Text(tab.label),
                  selected: _tab == tab,
                  onSelected: (_) => setState(() => _tab = tab),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _tabContent() => switch (_tab) {
    ModelAccessTab.overview => _overview(),
    ModelAccessTab.text => _textTab(),
    ModelAccessTab.vision => _capabilityTab(
      ModelCapability.vision,
      icon: Icons.visibility_outlined,
      detail:
          '通话“让她看”的画面理解读取此绑定：未绑定或厂商失败时通话保持纯语音，'
          '并如实标注画面不可用；描述只作本轮临时上下文，不落历史。',
    ),
    ModelAccessTab.image => _imageTab(),
    ModelAccessTab.tts => _capabilityTab(
      ModelCapability.tts,
      icon: Icons.record_voice_over_outlined,
      detail:
          '语音合成（通话、朗读、语音房点名）读取此绑定的 Provider 与模型；'
          '固定音色与参数仍在音色工作台管理。厂商失败只降文字，不跨厂商 fallback。',
    ),
    ModelAccessTab.asr => _capabilityTab(
      ModelCapability.asr,
      icon: Icons.hearing_outlined,
      detail: '通话语音转写读取此绑定；未绑定时沿用本机语音厂商配置。',
    ),
    ModelAccessTab.embedding => _capabilityTab(
      ModelCapability.embedding,
      icon: Icons.hub_outlined,
      detail:
          '记忆语义检索读取此绑定（需在 AI 设置开启语义记忆）；'
          '未绑定或失败时回退内置本地排序，再不行保持最新优先。',
    ),
    ModelAccessTab.matrix => _matrix(),
  };

  Widget _pageBody(List<Widget> children) => SingleChildScrollView(
    padding: const EdgeInsets.fromLTRB(
      JySpace.pageNarrow,
      JySpace.md,
      JySpace.pageNarrow,
      96,
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: children,
    ),
  );

  Widget _overview() {
    final enabled = _providers.where((provider) => provider.enabled).length;
    return _pageBody([
      JySlab(
        tone: JyTone.raised,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const JyIconTile(icon: Icons.hub_outlined),
                const SizedBox(width: JySpace.md),
                Expanded(
                  child: Text(
                    '一个接入面，按能力分流',
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                ),
              ],
            ),
            const SizedBox(height: JySpace.sm),
            Text(
              '${_providers.length} 个 Provider（$enabled 个启用）· '
              '${_profiles.length} 个 AI。文本、生图、视觉、语音与嵌入均已接入宿主调用；'
              '未配置或 Provider 停用会如实标注，不伪造连接。',
              style: Theme.of(context).textTheme.bodyMedium
                  ?.copyWith(color: JyPalette.of(context).text2),
            ),
          ],
        ),
      ),
      const JySectionHeader(title: 'Provider 与目录'),
      if (_providers.isEmpty)
        StatusPanel(
          key: const Key('provider-empty'),
          icon: Icons.cloud_off_outlined,
          title: '还没有 Provider',
          detail: '先添加一个 OpenAI 兼容服务，再测试目录并给 AI 绑定模型。',
          action: FilledButton.icon(
            onPressed: _refreshing ? null : _addProvider,
            icon: const Icon(Icons.add),
            label: const Text('添加 Provider'),
          ),
        )
      else
        for (final provider in _providers) ...[
          _providerCard(provider),
          const SizedBox(height: JySpace.md),
        ],
      const JySectionHeader(title: '预算与用量'),
      if (_profiles.isEmpty)
        const _HonestNote(
          text:
              '没有可配置的 AI：已停用的 AI 不在此显示。'
              '创建后可在这里看到按 AI、能力和预算层的今日用量。',
        )
      else
        for (final profile in _profiles) _usageCard(profile),
      const SizedBox(height: JySpace.sm),
      const _HonestNote(
        text:
            '用量按 AI / 能力 / 预算层记录；Provider 维度没有独立计量，'
            '因此 Provider 卡片不展示伪造的调用量。审计由宿主记录元数据，'
            '当前宿主未提供模型配置审计的读取接口。',
      ),
    ]);
  }

  Widget _providerCard(ModelProviderView provider) {
    final palette = JyPalette.of(context);
    final catalog = _catalogs[provider.id];
    final discovered = _discoveredModels[provider.id];
    final models = discovered ?? catalog?.models ?? const <String>[];
    final check = _connectionChecks[provider.id];
    final testing = _testing.contains(provider.id);
    return JySlab(
      key: Key('provider-card-${provider.id}'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const JyIconTile(icon: Icons.dns_outlined),
              const SizedBox(width: JySpace.md),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Wrap(
                      spacing: JySpace.sm,
                      runSpacing: JySpace.xs,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text(
                          provider.name,
                          style: Theme.of(context).textTheme.titleMedium,
                        ),
                        _StatusPill(
                          label: provider.enabled ? '已启用' : '已停用',
                          warning: !provider.enabled,
                        ),
                        _StatusPill(label: provider.kind.name),
                      ],
                    ),
                    const SizedBox(height: JySpace.xs),
                    SelectableText(
                      provider.baseUrl,
                      style: Theme.of(context).textTheme.bodySmall
                          ?.copyWith(color: palette.text2),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      'Key ${provider.keyMask}',
                      style: Theme.of(context).textTheme.bodySmall
                          ?.copyWith(color: palette.text3),
                    ),
                  ],
                ),
              ),
              Switch(
                key: Key('provider-toggle-${provider.id}'),
                value: provider.enabled,
                onChanged: _refreshing
                    ? null
                    : (value) => _mutate(
                        () => api.updateProvider(provider.id, enabled: value),
                        success: value
                            ? 'Provider 已启用'
                            : 'Provider 已停用；绑定不会自动改绑',
                      ),
              ),
            ],
          ),
          const SizedBox(height: JySpace.sm),
          Wrap(
            spacing: JySpace.xs,
            runSpacing: JySpace.xs,
            children: [
              for (final capability in provider.capabilities)
                _CapabilityChip(
                  capability: capability,
                  connected: capability.connectedHere,
                ),
              for (final feature in catalog?.features ?? const <String>{})
                Chip(
                  avatar: const Icon(Icons.verified_outlined, size: 16),
                  label: Text(_featureLabel(feature)),
                ),
            ],
          ),
          const SizedBox(height: JySpace.sm),
          Text(
            models.isEmpty ? '模型目录为空，可手动添加或从 Provider 发现。' : '模型目录',
            style: Theme.of(context).textTheme.titleSmall,
          ),
          if (models.isNotEmpty) ...[
            const SizedBox(height: JySpace.xs),
            Wrap(
              spacing: JySpace.xs,
              runSpacing: JySpace.xs,
              children: [
                for (final model in models)
                  _ModelChip(label: model, discovered: discovered != null),
              ],
            ),
          ],
          if (_catalogProblems[provider.id] case final problem?)
            Padding(
              padding: const EdgeInsets.only(top: JySpace.xs),
              child: Text(problem, style: TextStyle(color: palette.warning)),
            ),
          if (check != null)
            Padding(
              padding: const EdgeInsets.only(top: JySpace.sm),
              child: Text(
                check,
                key: Key('provider-connection-${provider.id}'),
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  color: check.startsWith('本次目录连接正常')
                      ? palette.success
                      : palette.warning,
                ),
              ),
            ),
          const SizedBox(height: JySpace.sm),
          Text(
            '按 Provider 用量：宿主未按 provider 计量（只按 AI/能力汇总）。'
            '审计：宿主已记录元数据；此页未开放读取。',
            style: Theme.of(context).textTheme.bodySmall
                ?.copyWith(color: palette.text3),
          ),
          const SizedBox(height: JySpace.sm),
          Wrap(
            spacing: JySpace.sm,
            runSpacing: JySpace.xs,
            children: [
              OutlinedButton.icon(
                key: Key('provider-test-${provider.id}'),
                onPressed: testing || _refreshing
                    ? null
                    : () => _testProvider(provider),
                icon: testing
                    ? const SizedBox.square(
                        dimension: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.wifi_tethering),
                label: const Text('测试连接'),
              ),
              TextButton.icon(
                key: Key('provider-catalog-${provider.id}'),
                onPressed: _refreshing ? null : () => _editCatalog(provider),
                icon: const Icon(Icons.list_alt_outlined),
                label: const Text('模型目录'),
              ),
              TextButton.icon(
                key: Key('provider-edit-${provider.id}'),
                onPressed: _refreshing ? null : () => _editProvider(provider),
                icon: const Icon(Icons.edit_outlined),
                label: const Text('编辑'),
              ),
              TextButton.icon(
                key: Key('provider-delete-${provider.id}'),
                onPressed: _refreshing ? null : () => _deleteProvider(provider),
                icon: Icon(
                  Icons.delete_outline,
                  color: Theme.of(context).colorScheme.error,
                ),
                label: Text(
                  '删除',
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _usageCard(AiProfileTarget profile) {
    final data = _profileData[profile.profileId];
    final usage = data?.usage;
    return Padding(
      padding: const EdgeInsets.only(bottom: JySpace.md),
      child: JySlab(
        key: Key('usage-summary-${profile.profileId}'),
        tone: JyTone.raised,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              profile.displayName,
              style: Theme.of(context).textTheme.titleSmall,
            ),
            const SizedBox(height: JySpace.xs),
            if (data?.usageProblem case final problem?)
              Text(
                problem,
                style: TextStyle(color: JyPalette.of(context).warning),
              )
            else if (usage == null ||
                usage.usageStatus == ModelAccessReadStatus.unavailable)
              const Text('今日用量暂不可读；不会把它显示为 0。')
            else if (usage.usageStatus == ModelAccessReadStatus.unconfigured)
              const Text('尚未配置预算：宿主会拒绝模型调用，直到完成额度配置。')
            else ...[
              Text('已记录 ${usage.recordedTokens ?? BigInt.zero} tokens（今日）'),
              if (usage.hasUnknownUsage)
                Padding(
                  padding: const EdgeInsets.only(top: JySpace.xs),
                  child: Text(
                    '有未结算用量：'
                    '${usage.unknownCapabilities.map((value) => value.label).join('、')}'
                    '；这些能力不能当作 0。',
                    style: TextStyle(color: JyPalette.of(context).warning),
                  ),
                ),
              const SizedBox(height: JySpace.xs),
              if (usage.budgetStatus == ModelAccessReadStatus.loaded &&
                  usage.dailyTokens != null &&
                  usage.recordedTokens != null) ...[
                Text(
                  '日预算 ${usage.dailyTokens} tokens'
                  '${usage.capabilityLimits[ModelCapability.chat] == null ? '' : ' · 文本能力上限 ${usage.capabilityLimits[ModelCapability.chat]}'}',
                ),
                if (usage.dailyTokens! > 0)
                  Padding(
                    padding: const EdgeInsets.only(top: JySpace.xs),
                    child: Text(
                      '今日用量占日预算 ${_usagePercent(usage)}'
                      '${_usageAtWarning(usage) ? ' · 已到 80% 提示线' : ''}',
                      style: TextStyle(
                        color: _usageAtWarning(usage)
                            ? JyPalette.of(context).warning
                            : null,
                      ),
                    ),
                  ),
              ] else if (usage.budgetStatus == ModelAccessReadStatus.loaded)
                Text('日预算 ${usage.dailyTokens} tokens')
              else if (usage.unconfiguredBudget)
                const Text('预算未配置：模型调用会被宿主硬停。')
              else
                const Text('预算配置暂不可读。'),
            ],
            if (widget.budgetWriter != null && _canWrite)
              Padding(
                padding: const EdgeInsets.only(top: JySpace.xs),
                child: TextButton(
                  key: Key('budget-edit-${profile.profileId}'),
                  onPressed: _refreshing ? null : () => _editBudget(profile),
                  child: const Text('配置预算'),
                ),
              ),
            // The read-only 用量与对账 entry stays visible even when the
            // budget/usage card above could not be read: that page owns its own
            // honest states instead of hiding behind this card's summary.
            Padding(
              padding: const EdgeInsets.only(top: JySpace.xs),
              child: TextButton(
                key: Key('usage-reconciliation-${profile.profileId}'),
                onPressed: _refreshing
                    ? null
                    : () => _openUsageReconciliation(profile),
                child: const Text('用量与对账'),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// Opens the owner-scoped, read-only 用量与对账 page for one AI profile.
  ///
  /// It is guarded like the model-access route itself: a lock, logout or
  /// account switch after the tap invalidates the page's reads through the
  /// pinned session fence, and a caller that wired no reader gets an honest
  /// notice instead of a page that could only guess.
  void _openUsageReconciliation(AiProfileTarget profile) {
    if (!_canWrite) {
      _notice('登录、解锁或账号状态已变更，请重新打开此页。');
      return;
    }
    final attempts = widget.usageAttemptsApi;
    if (attempts == null) {
      _notice('连接宿主并解锁后才能查看用量与对账。');
      return;
    }
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => UsageReconciliationScreen(
          api: attempts,
          aiId: profile.profileId,
          aiLabel: profile.displayName,
          isSessionCurrent: widget.isSessionCurrent,
        ),
      ),
    );
  }

  String _usagePercent(ModelUsageOverview usage) {
    final used = usage.recordedTokens;
    final limit = usage.dailyTokens;
    if (used == null || limit == null || limit <= 0) return '未知';
    final percent = used * BigInt.from(100) ~/ BigInt.from(limit);
    return percent > BigInt.from(999) ? '999%+' : '$percent%';
  }

  bool _usageAtWarning(ModelUsageOverview usage) {
    final used = usage.recordedTokens;
    final limit = usage.dailyTokens;
    if (used == null || limit == null || limit <= 0) return false;
    return used * BigInt.from(5) >= BigInt.from(limit) * BigInt.from(4);
  }

  Widget _textTab() {
    return _pageBody([
      const _SectionIntro(
        icon: Icons.chat_outlined,
        title: '文本主对话（已接入）',
        detail:
            '账号默认提供新 AI 的起点，每个 AI 可单独覆盖；显式覆盖永远优先。'
            'fallback 只在主 Provider 于请求发出前不可用时切换，不自动改绑。',
      ),
      const JySectionHeader(title: '账号默认'),
      if (_defaultsProblem case final problem?) _HonestNote(text: problem),
      for (final capability in const [
        ModelCapability.chat,
        ModelCapability.chatFast,
      ])
        _defaultRow(capability),
      const JySectionHeader(title: '每个 AI 的文本绑定'),
      if (_profiles.isEmpty)
        const _HonestNote(text: '没有可配置的 AI：已停用的 AI 不在此显示。')
      else
        for (final profile in _profiles) ...[
          _bindingList(profile, [ModelCapability.chat]),
          _bindingList(profile, [ModelCapability.chatFast]),
          _fallbackCard(profile),
        ],
    ]);
  }

  Widget _defaultRow(ModelCapability capability) {
    final value = _defaults[capability];
    final provider = value == null ? null : _providerName(value.providerId);
    final enabled = value == null || _providerEnabled(value.providerId);
    return JySlab(
      key: Key('account-default-row-${capability.wire}'),
      tone: JyTone.raised,
      padding: const EdgeInsets.all(JySpace.sm),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(switch (capability) {
                  ModelCapability.chat => 'S2 主对话（chat）',
                  ModelCapability.chatFast => 'S1 快速分类（chat.fast）',
                  _ => capability.label,
                }, style: Theme.of(context).textTheme.titleSmall),
                const SizedBox(height: 2),
                Text(
                  value == null
                      ? '未配置账号默认'
                      : '$provider / ${value.model}${enabled ? '' : ' · Provider 已停用，模型不可用'}',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ],
            ),
          ),
          Wrap(
            spacing: JySpace.xs,
            children: [
              TextButton(
                key: Key('account-default-edit-${capability.wire}'),
                onPressed: _refreshing ? null : () => _editDefault(capability),
                child: Text(value == null ? '设置' : '修改'),
              ),
              if (value != null)
                IconButton(
                  key: Key('account-default-clear-${capability.wire}'),
                  tooltip: '清除账号默认',
                  onPressed: _refreshing
                      ? null
                      : () => _clearDefault(capability),
                  icon: const Icon(Icons.close),
                ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _bindingList(
    AiProfileTarget profile,
    List<ModelCapability> capabilities,
  ) {
    final data = _profileData[profile.profileId];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final capability in capabilities)
          _bindingRow(profile, capability, data),
      ],
    );
  }

  Widget _bindingRow(
    AiProfileTarget profile,
    ModelCapability capability,
    _ProfileData? data, {
    String? keyPrefix,
  }) {
    final explicit = data?.bindings[capability];
    final inherited = _defaults[capability];
    final providerId = explicit?.providerId ?? inherited?.providerId;
    final model = explicit?.model ?? inherited?.model;
    final enabled = providerId == null || _providerEnabled(providerId);
    final palette = JyPalette.of(context);
    final prefix = keyPrefix ?? 'binding-row';
    return Padding(
      padding: const EdgeInsets.only(bottom: JySpace.xs),
      child: JySlab(
        key: Key('$prefix-${profile.profileId}-${capability.wire}'),
        tone: JyTone.raised,
        padding: const EdgeInsets.all(JySpace.sm),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    capability.label,
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                  const SizedBox(height: 2),
                  Text(
                    providerId == null
                        ? '未配置'
                        : '${_providerName(providerId)} / $model'
                              '${explicit == null ? ' · 继承账号默认' : ''}'
                              '${enabled ? '' : ' · 模型不可用'}',
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: enabled ? palette.text2 : palette.warning,
                    ),
                  ),
                ],
              ),
            ),
            TextButton(
              key: Key('binding-edit-${profile.profileId}-${capability.wire}'),
              onPressed: _refreshing
                  ? null
                  : () => _editBinding(profile, capability),
              child: Text(
                explicit == null ? (model == null ? '设置' : '覆盖') : '修改',
              ),
            ),
            if (explicit != null)
              IconButton(
                tooltip: '清除显式绑定',
                onPressed: _refreshing
                    ? null
                    : () => _clearBinding(profile, capability),
                icon: const Icon(Icons.close),
              ),
          ],
        ),
      ),
    );
  }

  Widget _fallbackCard(AiProfileTarget profile) {
    final fallbacks = _profileData[profile.profileId]?.fallbacks ?? const [];
    return Padding(
      padding: const EdgeInsets.only(bottom: JySpace.md),
      child: JySlab(
        key: Key('chat-fallback-${profile.profileId}'),
        padding: const EdgeInsets.all(JySpace.md),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    '${profile.displayName} · 文本 fallback 链',
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                ),
                TextButton(
                  key: Key('chat-fallback-edit-${profile.profileId}'),
                  onPressed: _refreshing ? null : () => _editFallbacks(profile),
                  child: const Text('编辑'),
                ),
              ],
            ),
            const SizedBox(height: JySpace.xs),
            if (fallbacks.isEmpty)
              const Text('未配置 fallback：主 Provider 请求发出前不可用时直接显示模型不可用。')
            else
              for (final fallback in fallbacks)
                Padding(
                  padding: const EdgeInsets.only(bottom: 2),
                  child: Text(
                    '${fallback.position + 1}. '
                    '${_providerName(fallback.providerId)} / ${fallback.model}',
                  ),
                ),
            const SizedBox(height: JySpace.xs),
            Text(
              '主模型不可用时会按顺序尝试；只在请求发出前判断，不重试已发出的请求，'
              '语音永不走此链。',
              style: Theme.of(context).textTheme.bodySmall
                  ?.copyWith(color: JyPalette.of(context).text3),
            ),
          ],
        ),
      ),
    );
  }

  Widget _imageTab() {
    return _pageBody([
      const _SectionIntro(
        icon: Icons.image_outlined,
        title: '生图（已接入绑定）',
        detail:
            '这里只负责把生图能力绑定到 AI。生图总开关、每日上限和好友授权'
            '仍由现有生图设置管理；未绑定或未开启时工具保持不可见。',
      ),
      const JySectionHeader(title: '账号默认'),
      if (_defaultsProblem case final problem?) _HonestNote(text: problem),
      _defaultRow(ModelCapability.imageGen),
      const JySectionHeader(title: '每个 AI 的生图绑定'),
      if (_profiles.isEmpty)
        const _HonestNote(text: '没有可配置的 AI：已停用的 AI 不在此显示。')
      else
        for (final profile in _profiles)
          JySlab(
            key: Key('image-binding-${profile.profileId}'),
            tone: JyTone.raised,
            padding: const EdgeInsets.all(JySpace.sm),
            child: Row(
              children: [
                Expanded(
                  child: _bindingSummary(profile, ModelCapability.imageGen),
                ),
                TextButton(
                  key: Key('image-binding-edit-${profile.profileId}'),
                  onPressed: _refreshing
                      ? null
                      : () => _editBinding(profile, ModelCapability.imageGen),
                  child: const Text('设置'),
                ),
              ],
            ),
          ),
    ]);
  }

  Widget _bindingSummary(AiProfileTarget profile, ModelCapability capability) {
    final data = _profileData[profile.profileId];
    final explicit = data?.bindings[capability];
    final inherited = _defaults[capability];
    final provider = explicit?.providerId ?? inherited?.providerId;
    final model = explicit?.model ?? inherited?.model;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          profile.displayName,
          style: Theme.of(context).textTheme.titleSmall,
        ),
        const SizedBox(height: 2),
        Text(
          provider == null
              ? '未绑定生图模型：生成工具不可见'
              : '${_providerName(provider)} / $model'
                    '${explicit == null ? ' · 继承账号默认' : ''}'
                    '${_providerEnabled(provider) ? '' : ' · 模型不可用'}',
        ),
      ],
    );
  }

  Widget _capabilityTab(
    ModelCapability capability, {
    required IconData icon,
    required String detail,
  }) {
    return _pageBody([
      _SectionIntro(
        icon: icon,
        title: '${capability.label}（已接入）',
        detail: detail,
      ),
      const JySectionHeader(title: '账号默认'),
      if (_defaultsProblem case final problem?) _HonestNote(text: problem),
      _defaultRow(capability),
      JySectionHeader(title: '每个 AI 的${capability.label}绑定'),
      if (_profiles.isEmpty)
        const _HonestNote(text: '没有可配置的 AI：已停用的 AI 不在此显示。')
      else
        for (final profile in _profiles) _bindingList(profile, [capability]),
    ]);
  }

  Widget _matrix() {
    return _pageBody([
      const _SectionIntro(
        icon: Icons.grid_on_outlined,
        title: 'AI × 能力矩阵',
        detail:
            '行是 AI，列是能力。七类能力都有宿主消费者，均可写入；'
            '未配置显示“未配置”，Provider 停用显示“模型不可用”，不伪造连接。',
      ),
      const JySectionHeader(title: '账号默认'),
      if (_defaultsProblem case final problem?) _HonestNote(text: problem),
      JySlab(
        tone: JyTone.raised,
        child: Wrap(
          spacing: JySpace.sm,
          runSpacing: JySpace.sm,
          children: [
            for (final capability in ModelCapability.values)
              _MatrixCell(
                key: Key('matrix-account-default-${capability.wire}'),
                capability: capability,
                value: _defaults[capability] == null
                    ? '未配置'
                    : '${_providerName(_defaults[capability]!.providerId)} / '
                          '${_defaults[capability]!.model}',
                connected: true,
                onTap: () => _editDefault(capability),
              ),
          ],
        ),
      ),
      const JySectionHeader(title: '每个 AI'),
      if (_profiles.isEmpty)
        const _HonestNote(text: '没有可配置的 AI：已停用的 AI 不在此显示。')
      else
        for (final profile in _profiles) ...[
          JySlab(
            key: Key('matrix-row-${profile.profileId}'),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        profile.displayName,
                        style: Theme.of(context).textTheme.titleSmall,
                      ),
                    ),
                    if (profile.disabled)
                      const _StatusPill(label: '已停用', warning: true),
                  ],
                ),
                const SizedBox(height: JySpace.sm),
                Wrap(
                  spacing: JySpace.sm,
                  runSpacing: JySpace.sm,
                  children: [
                    for (final capability in ModelCapability.values)
                      _MatrixCell(
                        key: Key(
                          'matrix-cell-${profile.profileId}-${capability.wire}',
                        ),
                        capability: capability,
                        value: _matrixValue(profile, capability),
                        connected: capability.connectedHere,
                        warning:
                            capability.connectedHere &&
                            _matrixProvider(profile, capability) != null &&
                            !_providerEnabled(
                              _matrixProvider(profile, capability)!,
                            ),
                        onTap: capability.connectedHere
                            ? () => _editBinding(profile, capability)
                            : null,
                      ),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(height: JySpace.md),
        ],
    ]);
  }

  String? _matrixProvider(
    AiProfileTarget profile,
    ModelCapability capability,
  ) =>
      _profileData[profile.profileId]?.bindings[capability]?.providerId ??
      _defaults[capability]?.providerId;

  String _matrixValue(AiProfileTarget profile, ModelCapability capability) {
    final provider = _matrixProvider(profile, capability);
    if (provider == null) return '未配置';
    final explicit = _profileData[profile.profileId]?.bindings[capability];
    final model = explicit?.model ?? _defaults[capability]?.model ?? '';
    final unavailable = !_providerEnabled(provider) ? ' · 模型不可用' : '';
    return '${_providerName(provider)} / $model$unavailable';
  }

  static String _featureLabel(String feature) => switch (feature) {
    'stream' => '流式',
    'tool_calls' => '工具调用',
    'vision' => '视觉',
    'image_size' => '图像尺寸',
    'emotion' => '情绪参数',
    _ => feature,
  };
}

class _ErrorPanel extends StatelessWidget {
  const _ErrorPanel({required this.message, required this.onRetry});

  final String message;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) => Center(
    child: SingleChildScrollView(
      padding: const EdgeInsets.all(JySpace.xl),
      child: StatusPanel(
        key: const Key('model-access-error'),
        tone: StatusTone.error,
        icon: Icons.error_outline,
        title: '无法读取模型接入',
        detail: message,
        action: FilledButton(
          key: const Key('model-access-retry'),
          onPressed: onRetry,
          child: const Text('重试'),
        ),
      ),
    ),
  );
}

class _SectionIntro extends StatelessWidget {
  const _SectionIntro({
    required this.icon,
    required this.title,
    required this.detail,
  });

  final IconData icon;
  final String title;
  final String detail;

  @override
  Widget build(BuildContext context) => JySlab(
    tone: JyTone.raised,
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        JyIconTile(icon: icon),
        const SizedBox(width: JySpace.md),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(title, style: Theme.of(context).textTheme.titleMedium),
              const SizedBox(height: JySpace.xs),
              Text(detail),
            ],
          ),
        ),
      ],
    ),
  );
}

class _HonestNote extends StatelessWidget {
  const _HonestNote({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) => JySlab(
    tone: JyTone.raised,
    padding: const EdgeInsets.all(JySpace.md),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(Icons.info_outline, size: 18, color: JyPalette.of(context).text2),
        const SizedBox(width: JySpace.sm),
        Expanded(child: Text(text)),
      ],
    ),
  );
}

class _StatusPill extends StatelessWidget {
  const _StatusPill({required this.label, this.warning = false});

  final String label;
  final bool warning;

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    return DecoratedBox(
      decoration: ShapeDecoration(
        color: warning ? palette.dangerSoft : palette.signalSoft,
        shape: JyShapes.pill,
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: JySpace.sm,
          vertical: 2,
        ),
        child: Text(
          label,
          style: Theme.of(context).textTheme.labelSmall?.copyWith(
            color: warning ? palette.onDangerSoft : palette.onSignalSoft,
          ),
        ),
      ),
    );
  }
}

class _CapabilityChip extends StatelessWidget {
  const _CapabilityChip({required this.capability, required this.connected});

  final ModelCapability capability;
  final bool connected;

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    return Chip(
      avatar: Icon(
        connected ? Icons.check_circle_outline : Icons.link_off,
        size: 16,
        color: connected ? palette.success : palette.text3,
      ),
      label: Text(connected ? capability.label : '${capability.label} · 未接入'),
      side: BorderSide(color: palette.hairline),
    );
  }
}

class _ModelChip extends StatelessWidget {
  const _ModelChip({required this.label, this.discovered = false});

  final String label;
  final bool discovered;

  @override
  Widget build(BuildContext context) => Chip(
    label: Text(label),
    avatar: discovered
        ? const Icon(Icons.radar, size: 16)
        : const Icon(Icons.push_pin_outlined, size: 16),
  );
}

class _MatrixCell extends StatelessWidget {
  const _MatrixCell({
    super.key,
    required this.capability,
    required this.value,
    required this.connected,
    this.warning = false,
    this.onTap,
  });

  final ModelCapability capability;
  final String value;
  final bool connected;
  final bool warning;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    final cell = Container(
      width: 160,
      constraints: const BoxConstraints(minHeight: 64),
      padding: const EdgeInsets.all(JySpace.sm),
      decoration: ShapeDecoration(
        color: palette.slab,
        shape: JyShapes.rounded(JyRadius.sm),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            capability.label,
            style: Theme.of(context).textTheme.labelMedium,
          ),
          const SizedBox(height: 2),
          Text(
            value,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: Theme.of(context).textTheme.bodySmall?.copyWith(
              color: !connected || warning ? palette.warning : palette.text2,
            ),
          ),
        ],
      ),
    );
    if (onTap == null) return cell;
    return InkWell(
      borderRadius: BorderRadius.circular(JyRadius.sm),
      onTap: onTap,
      child: cell,
    );
  }
}

class _ProviderDraft {
  const _ProviderDraft({
    required this.name,
    required this.baseUrl,
    required this.apiKey,
    required this.capabilities,
    required this.enabled,
  });

  final String name;
  final String baseUrl;
  final String? apiKey;
  final Set<ModelCapability> capabilities;
  final bool enabled;
}

class _ProviderEditorDialog extends StatefulWidget {
  const _ProviderEditorDialog({this.provider});

  final ModelProviderView? provider;

  @override
  State<_ProviderEditorDialog> createState() => _ProviderEditorDialogState();
}

class _ProviderEditorDialogState extends State<_ProviderEditorDialog> {
  late final TextEditingController _name = TextEditingController(
    text: widget.provider?.name ?? '',
  );
  late final TextEditingController _baseUrl = TextEditingController(
    text: widget.provider?.baseUrl ?? '',
  );
  late final TextEditingController _apiKey = TextEditingController();
  late final Set<ModelCapability> _capabilities = {
    ...(widget.provider?.capabilities ??
        const {ModelCapability.chat, ModelCapability.chatFast}),
  };
  late bool _enabled = widget.provider?.enabled ?? true;
  String? _validation;

  @override
  void dispose() {
    _name.dispose();
    _baseUrl.dispose();
    _apiKey.dispose();
    super.dispose();
  }

  void _save() {
    final name = _name.text.trim();
    final baseUrl = _baseUrl.text.trim();
    final apiKey = _apiKey.text;
    if (name.isEmpty ||
        baseUrl.isEmpty ||
        _capabilities.isEmpty ||
        (widget.provider == null && apiKey.isEmpty)) {
      setState(() => _validation = '名称、Base URL、能力必填；新 Provider 还需要 Key。');
      return;
    }
    Navigator.pop(
      context,
      _ProviderDraft(
        name: name,
        baseUrl: baseUrl,
        apiKey: apiKey.isEmpty ? null : apiKey,
        capabilities: _capabilities,
        enabled: _enabled,
      ),
    );
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    key: const Key('provider-editor'),
    title: Text(widget.provider == null ? '添加 Provider' : '编辑 Provider'),
    content: SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TextField(
            key: const Key('provider-name'),
            controller: _name,
            decoration: const InputDecoration(labelText: '名称'),
          ),
          const SizedBox(height: JySpace.sm),
          TextField(
            key: const Key('provider-base-url'),
            controller: _baseUrl,
            keyboardType: TextInputType.url,
            decoration: const InputDecoration(
              labelText: 'Base URL',
              hintText: 'https://example.com/v1',
            ),
          ),
          const SizedBox(height: JySpace.sm),
          TextField(
            key: const Key('provider-api-key'),
            controller: _apiKey,
            obscureText: true,
            decoration: InputDecoration(
              labelText: widget.provider == null ? 'API Key' : 'API Key（留空不修改）',
            ),
          ),
          const SizedBox(height: JySpace.sm),
          Wrap(
            spacing: JySpace.xs,
            runSpacing: JySpace.xs,
            children: [
              for (final capability in ModelCapability.values)
                FilterChip(
                  key: Key('provider-capability-${capability.wire}'),
                  label: Text(
                    capability.connectedHere
                        ? capability.label
                        : '${capability.label}（未接入）',
                  ),
                  selected: _capabilities.contains(capability),
                  onSelected: (selected) => setState(() {
                    if (selected) {
                      _capabilities.add(capability);
                    } else {
                      _capabilities.remove(capability);
                    }
                  }),
                ),
            ],
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('启用'),
            value: _enabled,
            onChanged: (value) => setState(() => _enabled = value),
          ),
          if (_validation case final error?)
            Text(
              error,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          const SizedBox(height: JySpace.xs),
          const Text(
            '密钥只发送给宿主并以掩码保存；此页不会回读明文。Base URL 必须通过宿主出站安全校验。'
            '保存后请在 Provider 卡片上“测试连接”；当前宿主不接受未保存配置的预检，页面不假装能提前测试。',
          ),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      FilledButton(
        key: const Key('provider-save'),
        onPressed: _save,
        child: const Text('保存'),
      ),
    ],
  );
}

class _CatalogDraft {
  const _CatalogDraft({required this.models, required this.features});

  final List<String> models;
  final Set<String> features;
}

class _CatalogEditorDialog extends StatefulWidget {
  const _CatalogEditorDialog({required this.catalog});

  final ProviderCatalog catalog;

  @override
  State<_CatalogEditorDialog> createState() => _CatalogEditorDialogState();
}

class _CatalogEditorDialogState extends State<_CatalogEditorDialog> {
  late final TextEditingController _models = TextEditingController(
    text: widget.catalog.models.join('\n'),
  );
  late final Set<String> _features = {...widget.catalog.features};

  @override
  void dispose() {
    _models.dispose();
    super.dispose();
  }

  void _save() {
    final models = [
      for (final line in _models.text.split('\n'))
        if (line.trim().isNotEmpty) line.trim(),
    ];
    Navigator.pop(context, _CatalogDraft(models: models, features: _features));
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    key: const Key('catalog-editor'),
    title: const Text('模型目录与能力徽章'),
    content: SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Text('一行一个 model id。自动发现的结果可以先“测试连接”，再按需复制到这里。'),
          const SizedBox(height: JySpace.sm),
          TextField(
            key: const Key('catalog-models'),
            controller: _models,
            minLines: 4,
            maxLines: 10,
            decoration: const InputDecoration(labelText: '模型列表'),
          ),
          const SizedBox(height: JySpace.md),
          Text('能力徽章（操作者声明）', style: Theme.of(context).textTheme.titleSmall),
          const SizedBox(height: JySpace.xs),
          Wrap(
            spacing: JySpace.xs,
            runSpacing: JySpace.xs,
            children: [
              for (final feature in ProviderCatalog.knownFeatures)
                FilterChip(
                  key: Key('catalog-feature-$feature'),
                  label: Text(ModelAccessScreenStateLabels.feature(feature)),
                  selected: _features.contains(feature),
                  onSelected: (selected) => setState(() {
                    if (selected) {
                      _features.add(feature);
                    } else {
                      _features.remove(feature);
                    }
                  }),
                ),
            ],
          ),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      FilledButton(
        key: const Key('catalog-save'),
        onPressed: _save,
        child: const Text('保存目录'),
      ),
    ],
  );
}

abstract final class ModelAccessScreenStateLabels {
  static String feature(String value) => switch (value) {
    'stream' => '流式',
    'tool_calls' => '工具调用',
    'vision' => '视觉',
    'image_size' => '图像尺寸',
    'emotion' => '情绪参数',
    _ => value,
  };
}

class _BindingDraft {
  const _BindingDraft({required this.providerId, required this.model});

  final String providerId;
  final String model;
}

/// Validated budget draft handed back from [_BudgetEditorDialog].
class _BudgetDraft {
  const _BudgetDraft({
    required this.dailyTokens,
    required this.offsetMinutes,
    required this.layerLimits,
    required this.capabilityLimits,
  });

  final int dailyTokens;
  final int offsetMinutes;
  final Map<String, int> layerLimits;
  final Map<String, int> capabilityLimits;
}

class _BudgetEditorDialog extends StatefulWidget {
  const _BudgetEditorDialog({required this.profileName, this.initial});

  final String profileName;

  /// Current host-side budget overview. Loaded values prefill every field;
  /// an unconfigured/empty budget leaves the numbers blank and only the
  /// timezone offset gets a local default.
  final ModelUsageOverview? initial;

  @override
  State<_BudgetEditorDialog> createState() => _BudgetEditorDialogState();
}

class _BudgetEditorDialogState extends State<_BudgetEditorDialog> {
  late final TextEditingController _daily = TextEditingController(
    text: widget.initial?.dailyTokens?.toString() ?? '',
  );
  late final TextEditingController _offset = TextEditingController(
    text:
        (widget.initial?.offsetMinutes ??
        DateTime.now().timeZoneOffset.inMinutes)
        .toString(),
  );
  late final Map<BudgetLayer, TextEditingController> _layers = {
    for (final layer in BudgetLayer.values)
      layer: TextEditingController(
        text: widget.initial?.layerLimits[layer]?.toString() ?? '',
      ),
  };
  late final Map<ModelCapability, TextEditingController> _caps = {
    for (final capability in ModelCapability.values)
      capability: TextEditingController(
        text: widget.initial?.capabilityLimits[capability]?.toString() ?? '',
      ),
  };

  /// Fields the user typed into themselves; suggestions never overwrite them.
  final Set<String> _edited = <String>{};

  /// Fields currently holding an editable suggestion that may be replaced
  /// when the daily total changes. Prefilled host values are never here.
  final Set<String> _suggested = <String>{};
  String? _validation;

  @override
  void initState() {
    super.initState();
    _daily.addListener(_suggest);
  }

  @override
  void dispose() {
    _daily.dispose();
    _offset.dispose();
    for (final controller in _layers.values) {
      controller.dispose();
    }
    for (final controller in _caps.values) {
      controller.dispose();
    }
    super.dispose();
  }

  /// Fills untouched fields with editable suggestions derived from the daily
  /// total: the FR-48 default layer shares and chat = daily / others = 0.
  /// These are proposals only — nothing is saved without the user's confirm.
  void _suggest() {
    final daily = int.tryParse(_daily.text.trim());
    if (daily == null || daily < 0) return;
    void fill(TextEditingController controller, String key, String text) {
      if (_edited.contains(key)) return;
      if (controller.text.trim().isNotEmpty && !_suggested.contains(key)) {
        return;
      }
      controller.value = TextEditingValue(
        text: text,
        selection: TextSelection.collapsed(offset: text.length),
      );
      _suggested.add(key);
    }

    for (final entry in LayerBudget.defaultShares.entries) {
      fill(
        _layers[entry.key]!,
        'layer-${entry.key.name}',
        (daily * entry.value).floor().toString(),
      );
    }
    for (final capability in ModelCapability.values) {
      fill(
        _caps[capability]!,
        'cap-${capability.wire}',
        (capability == ModelCapability.chat ? daily : 0).toString(),
      );
    }
  }

  int? _intOf(TextEditingController controller) =>
      int.tryParse(controller.text.trim());

  void _save() {
    final daily = _intOf(_daily);
    final offset = _intOf(_offset);
    if (daily == null || daily < 0) {
      setState(() => _validation = '每日 token 上限需为不小于 0 的整数。');
      return;
    }
    if (offset == null || offset < -840 || offset > 840) {
      setState(() => _validation = '时区偏移需为 -840 到 840 之间的整数分钟。');
      return;
    }
    final layerLimits = <String, int>{};
    for (final entry in _layers.entries) {
      final value = _intOf(entry.value);
      if (value == null || value < 0) {
        setState(() => _validation = '五个预算层（B0–B4）都要填不小于 0 的整数。');
        return;
      }
      layerLimits[entry.key.name] = value;
    }
    final capabilityLimits = <String, int>{};
    for (final entry in _caps.entries) {
      final value = _intOf(entry.value);
      if (value == null || value < 0) {
        setState(() => _validation = '七个能力上限都要填不小于 0 的整数。');
        return;
      }
      capabilityLimits[entry.key.wire] = value;
    }
    Navigator.pop(
      context,
      _BudgetDraft(
        dailyTokens: daily,
        offsetMinutes: offset,
        layerLimits: layerLimits,
        capabilityLimits: capabilityLimits,
      ),
    );
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    key: const Key('budget-editor'),
    title: Text('配置预算 · ${widget.profileName}'),
    content: SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Text('数值只在本机校验后由宿主保存；空预算的分层/能力数字是按日总额给出的可编辑建议，确认前不会写入。'),
          const SizedBox(height: JySpace.sm),
          TextField(
            key: const Key('budget-editor-daily'),
            controller: _daily,
            keyboardType: TextInputType.number,
            decoration: const InputDecoration(
              labelText: '每日 token 上限',
              hintText: '例如 20000',
            ),
          ),
          const SizedBox(height: JySpace.sm),
          TextField(
            key: const Key('budget-editor-offset'),
            controller: _offset,
            keyboardType: TextInputType.number,
            decoration: const InputDecoration(
              labelText: '时区偏移（UTC±分钟，-840 到 840）',
              hintText: '例如 480',
            ),
          ),
          const SizedBox(height: JySpace.sm),
          const Text('分层限额（B0–B4）'),
          for (final layer in BudgetLayer.values)
            Padding(
              padding: const EdgeInsets.only(top: JySpace.xs),
              child: TextField(
                key: Key('budget-editor-layer-${layer.name}'),
                controller: _layers[layer],
                keyboardType: TextInputType.number,
                onChanged: (_) {
                  _edited.add('layer-${layer.name}');
                  _suggested.remove('layer-${layer.name}');
                },
                decoration: InputDecoration(
                  labelText: switch (layer) {
                    BudgetLayer.b0Life => 'B0 生活心跳（b0Life）',
                    BudgetLayer.b1FastBrain => 'B1 快脑（b1FastBrain）',
                    BudgetLayer.b2DeepChat => 'B2 深聊（b2DeepChat）',
                    BudgetLayer.b3Proactive => 'B3 主动社交（b3Proactive）',
                    BudgetLayer.b4Maintenance => 'B4 维护（b4Maintenance）',
                  },
                ),
              ),
            ),
          const SizedBox(height: JySpace.sm),
          const Text('能力上限（按日）'),
          for (final capability in ModelCapability.values)
            Padding(
              padding: const EdgeInsets.only(top: JySpace.xs),
              child: TextField(
                key: Key('budget-editor-cap-${capability.wire}'),
                controller: _caps[capability],
                keyboardType: TextInputType.number,
                onChanged: (_) {
                  _edited.add('cap-${capability.wire}');
                  _suggested.remove('cap-${capability.wire}');
                },
                decoration: InputDecoration(
                  labelText:
                      '${capability.label}（${capability.wire}）',
                ),
              ),
            ),
          if (_validation case final error?)
            Padding(
              padding: const EdgeInsets.only(top: JySpace.xs),
              child: Text(
                error,
                key: const Key('budget-editor-error'),
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            ),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      FilledButton(
        key: const Key('budget-editor-save'),
        onPressed: _save,
        child: const Text('保存预算'),
      ),
    ],
  );
}

class _BindingEditorDialog extends StatefulWidget {
  const _BindingEditorDialog({
    required this.title,
    required this.keyName,
    required this.fieldKey,
    required this.saveKey,
    required this.providers,
    required this.requireSelection,
    this.initialProviderId,
    this.initialModel,
  });

  final String title;
  final String keyName;
  final String fieldKey;
  final String saveKey;
  final List<ModelProviderView> providers;
  final bool requireSelection;
  final String? initialProviderId;
  final String? initialModel;

  @override
  State<_BindingEditorDialog> createState() => _BindingEditorDialogState();
}

class _BindingEditorDialogState extends State<_BindingEditorDialog> {
  late String? _providerId =
      widget.providers.any(
        (provider) => provider.id == widget.initialProviderId,
      )
      ? widget.initialProviderId
      : (widget.providers.isEmpty ? null : widget.providers.first.id);
  late final TextEditingController _model = TextEditingController(
    text: widget.initialModel ?? '',
  );
  String? _validation;

  @override
  void dispose() {
    _model.dispose();
    super.dispose();
  }

  void _save() {
    final provider = _providerId;
    final model = _model.text.trim();
    if ((widget.requireSelection && provider == null) || model.isEmpty) {
      setState(() => _validation = '选择 Provider 并填写 model id。');
      return;
    }
    Navigator.pop(context, _BindingDraft(providerId: provider!, model: model));
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    key: Key(widget.keyName),
    title: Text(widget.title),
    content: SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (widget.providers.isEmpty)
            const Text('没有已启用且支持该能力的 Provider。请先在 Provider 页启用或添加。')
          else
            DropdownButtonFormField<String>(
              key: const Key('binding-provider'),
              initialValue: _providerId,
              decoration: const InputDecoration(labelText: 'Provider'),
              items: [
                for (final provider in widget.providers)
                  DropdownMenuItem(
                    value: provider.id,
                    child: Text(provider.name),
                  ),
              ],
              onChanged: (value) => setState(() => _providerId = value),
            ),
          const SizedBox(height: JySpace.sm),
          TextField(
            key: Key(widget.fieldKey),
            controller: _model,
            decoration: const InputDecoration(
              labelText: 'model id',
              hintText: '例如 deepseek-chat',
            ),
          ),
          if (_validation case final error?)
            Padding(
              padding: const EdgeInsets.only(top: JySpace.xs),
              child: Text(
                error,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            ),
          const SizedBox(height: JySpace.xs),
          const Text('模型 id 只作为绑定目标；是否支持流式/工具/视觉等由 Provider 实际能力决定。'),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      FilledButton(
        key: Key(widget.saveKey),
        onPressed: _save,
        child: const Text('保存绑定'),
      ),
    ],
  );
}

class _FallbackEditorDialog extends StatefulWidget {
  const _FallbackEditorDialog({required this.initial, required this.providers});

  final List<ChatFallback> initial;
  final List<ModelProviderView> providers;

  @override
  State<_FallbackEditorDialog> createState() => _FallbackEditorDialogState();
}

class _FallbackEditorDialogState extends State<_FallbackEditorDialog> {
  late final List<(TextEditingController, String?)> _rows = [
    for (final fallback in widget.initial)
      (
        TextEditingController(text: fallback.model),
        widget.providers.any((provider) => provider.id == fallback.providerId)
            ? fallback.providerId
            : null,
      ),
  ];

  @override
  void dispose() {
    for (final row in _rows) {
      row.$1.dispose();
    }
    super.dispose();
  }

  void _save() {
    final result = <ChatFallbackDraft>[];
    for (final row in _rows) {
      final provider = row.$2;
      final model = row.$1.text.trim();
      if (provider == null || model.isEmpty) continue;
      result.add(ChatFallbackDraft(providerId: provider, model: model));
    }
    Navigator.pop(context, result);
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    key: const Key('fallback-editor'),
    title: const Text('文本 fallback 链'),
    content: SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Text('按顺序尝试，最多 8 个。主 Provider 正常时不会切换；语音永不走此链。'),
          const SizedBox(height: JySpace.sm),
          for (var i = 0; i < _rows.length; i++)
            Padding(
              padding: const EdgeInsets.only(bottom: JySpace.sm),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Text('${i + 1}.'),
                      const SizedBox(width: JySpace.sm),
                      Expanded(
                        child: DropdownButton<String>(
                          value: _rows[i].$2,
                          hint: const Text('选择 Provider'),
                          isExpanded: true,
                          items: [
                            for (final provider in widget.providers)
                              DropdownMenuItem(
                                value: provider.id,
                                child: Text(provider.name),
                              ),
                          ],
                          onChanged: (value) =>
                              setState(() => _rows[i] = (_rows[i].$1, value)),
                        ),
                      ),
                      IconButton(
                        tooltip: '移除',
                        onPressed: () => setState(() {
                          final removed = _rows.removeAt(i);
                          removed.$1.dispose();
                        }),
                        icon: const Icon(Icons.close),
                      ),
                    ],
                  ),
                  TextField(
                    controller: _rows[i].$1,
                    decoration: const InputDecoration(labelText: 'model id'),
                  ),
                ],
              ),
            ),
          if (_rows.isEmpty) const Text('当前没有 fallback。'),
          TextButton.icon(
            onPressed: widget.providers.isEmpty || _rows.length >= 8
                ? null
                : () => setState(
                    () => _rows.add((
                      TextEditingController(),
                      widget.providers.first.id,
                    )),
                  ),
            icon: const Icon(Icons.add),
            label: const Text('添加 fallback'),
          ),
          if (widget.providers.isEmpty) const Text('没有已启用且支持 chat 的 Provider。'),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      FilledButton(
        key: const Key('fallback-save'),
        onPressed: _save,
        child: const Text('保存 fallback'),
      ),
    ],
  );
}
