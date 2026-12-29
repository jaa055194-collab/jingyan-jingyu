/// R3/G7: standalone local-only official Agent page.
///
/// Reachable without a signed-in account or a host connection config: it reuses
/// the real [OfficialAgentController] (synthetic local owner) and the official
/// web page overlay, so enabling / opening / returning / closing behaves exactly
/// like the shell's 「本机 Agent」 section. Host-bound behaviour is untouched.
///
/// Missing model: [OfficialAgentHost.modelConfigStatus] surfaces a typed
/// configuration entry instead of a crash or a fake success; the 「配置模型」
/// action opens the device-local model center by default (no host needed).
library;

import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../model_center/android_local_model_controller.dart';
import '../model_center/android_local_model_screen.dart';
import 'official_agent_host.dart';
import 'official_local_material.dart';
import 'official_model_router.dart';
import 'official_web_entry.dart';

class OfficialLocalAgentScreen extends StatefulWidget {
  const OfficialLocalAgentScreen({
    super.key,
    required this.host,
    this.onConfigureModel,
  });

  /// Shared host (production [OfficialAgentHost.create], or an injected one in
  /// tests/evidence captures).
  final OfficialAgentHost host;

  /// Optional override of the 「配置模型」 action (tests/evidence). Default:
  /// opens the device-local model center (`AndroidLocalModelScreen`), which
  /// needs no host connection.
  final VoidCallback? onConfigureModel;

  static const Key pageKey = Key('official-local-agent-page');
  static const Key switchKey = Key('official-local-agent-switch');
  static const Key statusKey = Key('official-local-agent-status');
  static const Key taskSummaryKey = Key('official-local-agent-task-summary');
  static const Key errorKey = Key('official-local-agent-error');
  static const Key retryKey = Key('official-local-agent-retry');
  static const Key openKey = Key('official-local-agent-open');
  static const Key localSessionKey = Key('official-local-agent-session');
  static const Key closeKey = Key('official-local-agent-close');
  static const Key modelConfigKey = Key('official-local-agent-model-config');
  static const Key modelHintKey = Key('official-local-agent-model-hint');
  static const Key profileCardKey = Key('official-local-agent-profile-card');
  static const Key createProfileKey = Key('official-local-agent-create-profile');
  static const Key profileStatusKey = Key('official-local-agent-profile-status');

  @override
  State<OfficialLocalAgentScreen> createState() =>
      _OfficialLocalAgentScreenState();
}

class _OfficialLocalAgentScreenState extends State<OfficialLocalAgentScreen> {
  late final OfficialAgentController _controller = widget.host.controller;
  OfficialModelConfigStatus? _configStatus;
  List<LocalAgentProfile> _profiles = const <LocalAgentProfile>[];
  bool _needsProfile = false;
  bool _creatingProfile = false;
  String? _profileError;
  bool _closed = false;

  @override
  void initState() {
    super.initState();
    _controller.addListener(_onControllerChanged);
    unawaited(_initialize());
  }

  Future<void> _initialize() async {
    await widget.host.initialize();
    if (!mounted || _closed) return;
    _refreshHostState();
  }

  void _refreshHostState() {
    if (!mounted || _closed) return;
    setState(() {
      _configStatus = widget.host.modelConfigStatus();
      _profiles = widget.host.localProfiles();
      _needsProfile = widget.host.needsLocalProfile;
    });
  }

  void _onControllerChanged() {
    if (!mounted || _closed) return;
    _refreshHostState();
  }

  /// R3/G7: first-run local-only onboarding. Creates the default local AI
  /// profile without any host call, then re-reads the archive so the binding,
  /// the model-config status and the switch all see it.
  Future<void> _createProfile() async {
    if (_creatingProfile || _closed) return;
    setState(() {
      _creatingProfile = true;
      _profileError = null;
    });
    final LocalAgentProfile? profile = await widget.host.createLocalProfile();
    if (!mounted || _closed) return;
    setState(() {
      _creatingProfile = false;
      _profileError = profile == null ? '创建本机 AI 失败，请重试。' : null;
    });
    _refreshHostState();
  }

  @override
  void dispose() {
    _closed = true;
    _controller.removeListener(_onControllerChanged);
    widget.host.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // _onControllerChanged rebuilds this screen. Keep the same platform view
    // mounted while returned: removing AndroidView destroys the native page
    // (and clears its origin) even though the controller still holds a surface.
    final Widget? overlay = _controller.buildOverlay(context);
    final bool visible = _controller.overlayVisible;
    return PopScope(
      canPop: !visible,
      onPopInvokedWithResult: (didPop, result) {
        if (!didPop && mounted && _controller.overlayVisible) {
          unawaited(_controller.controller.handleSystemBack());
        }
      },
      child: Stack(
        fit: StackFit.expand,
        children: <Widget>[
          Offstage(
            offstage: visible,
            child: ExcludeFocus(
              excluding: visible,
              child: Scaffold(
                key: OfficialLocalAgentScreen.pageKey,
                appBar: AppBar(
                  title: const Text('本机 Agent（离线）'),
                  leading: BackButton(
                    onPressed: () => Navigator.of(context).maybePop(),
                  ),
                ),
                body: SafeArea(child: _controlPanel(context)),
              ),
            ),
          ),
          if (overlay != null) ExcludeFocus(excluding: !visible, child: overlay),
        ],
      ),
    );
  }

  Widget _controlPanel(BuildContext context) {
    final TextTheme text = Theme.of(context).textTheme;
    final ColorScheme colors = Theme.of(context).colorScheme;
    final String? error = _controller.errorMessage;
    final String? taskSummary = _controller.taskSummary;
    final String? openLabel = _controller.openLabel;
    final config = _configStatus;
    final status = _controller.runtimeStatus;
    final standalone = widget.host.model.officialLocalOnly &&
        status != null &&
        status.standaloneHomeSupported &&
        status.standaloneHomeDataIsolated;
    return ListView(
      padding: const EdgeInsets.all(20),
      children: <Widget>[
        SwitchListTile(
          key: OfficialLocalAgentScreen.switchKey,
          title: const Text('本机 Agent'),
          subtitle: const Text('官方 DSH 界面（离线，不连接宿主）'),
          value: _controller.enabled,
          onChanged: _controller.canToggle
              ? (bool value) {
                  if (value) {
                    unawaited(_controller.requestEnable(context));
                  } else {
                    unawaited(_controller.requestClose(context));
                  }
                }
              : null,
        ),
        const SizedBox(height: 12),
        Row(
          children: <Widget>[
            Expanded(
              child: Text(
                _controller.statusText,
                key: OfficialLocalAgentScreen.statusKey,
                style: text.bodyMedium,
              ),
            ),
          ],
        ),
        if (taskSummary != null) ...<Widget>[
          const SizedBox(height: 6),
          Text(
            taskSummary,
            key: OfficialLocalAgentScreen.taskSummaryKey,
            style: text.bodySmall,
          ),
        ],
        const SizedBox(height: 8),
        Text(
          '离线运行：不向宿主导入历史，也不写回消息或任务。',
          style: text.bodySmall?.copyWith(color: colors.outline),
        ),
        if (widget.host.model.officialLocalOnly &&
            (_needsProfile || _profiles.isNotEmpty)) ...<Widget>[
          const SizedBox(height: 16),
          Card(
            key: OfficialLocalAgentScreen.profileCardKey,
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  if (_needsProfile) ...<Widget>[
                    Text('尚未创建本机 AI', style: text.bodyMedium),
                    const SizedBox(height: 8),
                    Text(
                      standalone
                          ? '可创建鲸言的本机档案，保存人格与本机授权。打开独立 DSH 首页无需先建档。'
                          : '本机模式需要一个本机档案（人格与本机授权）。创建过程不联网、不申请宿主授权，也不会写回消息。',
                      style: text.bodySmall?.copyWith(color: colors.outline),
                    ),
                    const SizedBox(height: 8),
                    FilledButton(
                      key: OfficialLocalAgentScreen.createProfileKey,
                      onPressed: _creatingProfile ? null : _createProfile,
                      child: Text(
                        _creatingProfile
                            ? '正在创建…'
                            : '创建本机 AI（${OfficialAgentHost.defaultLocalAiDisplayName}）',
                      ),
                    ),
                  ] else ...<Widget>[
                    Text(
                      _profiles.length > 1
                          ? '已创建 ${_profiles.length} 个本机 AI，使用最早创建的一个：${_profiles.first.aiDisplayName}'
                          : '本机 AI：${_profiles.first.aiDisplayName}',
                      key: OfficialLocalAgentScreen.profileStatusKey,
                      style: text.bodyMedium,
                    ),
                  ],
                  if (_profileError != null) ...<Widget>[
                    const SizedBox(height: 8),
                    Text(
                      _profileError!,
                      style: text.bodySmall?.copyWith(color: colors.error),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ],
        if (config != null && config.requiresConfig) ...<Widget>[
          const SizedBox(height: 16),
          Card(
            key: OfficialLocalAgentScreen.modelHintKey,
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    standalone
                        ? '独立 DSH 在官方界面中选择模型'
                        : '需要配置模型才能使用本机 Agent（${_reasonText(config, hasProfile: _profiles.isNotEmpty)}）。',
                    style: text.bodyMedium,
                  ),
                  const SizedBox(height: 8),
                  Text(
                    standalone
                        ? '本机模型中心用于下载或导入鲸言的离线模型，不会自动配置 DSH 的模型服务。'
                        : '请先在本机模型中心下载/导入模型，再开启 Agent。',
                    style: text.bodySmall?.copyWith(color: colors.outline),
                  ),
                  const SizedBox(height: 8),
                  FilledButton.tonal(
                    key: OfficialLocalAgentScreen.modelConfigKey,
                    onPressed: widget.onConfigureModel ??
                        () => _openModelCenter(context),
                    child: Text(standalone ? '本机模型中心' : '配置模型'),
                  ),
                ],
              ),
            ),
          ),
        ],
        if (error != null) ...<Widget>[
          const SizedBox(height: 16),
          Card(
            color: colors.errorContainer,
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Row(
                children: <Widget>[
                  Icon(Icons.error_outline, color: colors.onErrorContainer),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      error,
                      key: OfficialLocalAgentScreen.errorKey,
                      style: text.bodySmall?.copyWith(
                        color: colors.onErrorContainer,
                      ),
                    ),
                  ),
                  if (_controller.canRetry)
                    TextButton(
                      key: OfficialLocalAgentScreen.retryKey,
                      onPressed: () =>
                          unawaited(_controller.requestRetry(context)),
                      child: const Text('重试'),
                    ),
                ],
              ),
            ),
          ),
        ],
        const SizedBox(height: 20),
        Wrap(
          spacing: 12,
          runSpacing: 12,
          children: <Widget>[
            if (openLabel != null)
              FilledButton(
                key: OfficialLocalAgentScreen.openKey,
                onPressed: _controller.busy || _controller.opening
                    ? null
                    : () => unawaited(_controller.enterOfficialUi()),
                child: Text(openLabel),
              ),
            if (_profiles.isNotEmpty && _controller.supportsLocalSession)
              FilledButton.tonal(
                key: OfficialLocalAgentScreen.localSessionKey,
                onPressed: _controller.busy || _controller.opening
                    ? null
                    : () => unawaited(
                        _controller.enterOfficialUi(
                          localProfileId: _profiles.first.aiProfileId,
                        ),
                      ),
                child: const Text('打开本机 AI 会话'),
              ),
            if (_controller.running || _controller.stopping)
              OutlinedButton(
                key: OfficialLocalAgentScreen.closeKey,
                onPressed: () => unawaited(_controller.requestClose(context)),
                child: const Text('关闭本机 Agent'),
              ),
          ],
        ),
      ],
    );
  }

  void _openModelCenter(BuildContext context) {
    // Device-local llama.cpp model center: no host connection required.
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => AndroidLocalModelScreen(
          controller: AndroidLocalModelController.shared,
        ),
      ),
    );
  }

  static String _reasonText(
    OfficialModelConfigStatus status, {
    required bool hasProfile,
  }) {
    final reason = status.reason;
    if (reason == null) return '模型未就绪';
    return switch (reason) {
      // The router reports `profile_missing` for "no profile", and
      // `no_authorization` / `no_model_selected` for a profile whose model is
      // not configured yet; keep the copy honest about which.
      OfficialModelMissingReason.profileMissing ||
      OfficialModelMissingReason.noAuthorization ||
      OfficialModelMissingReason.noModelSelected =>
        hasProfile ? '已创建本机 AI，但尚未配置模型' : '尚未创建本机 AI，也未配置模型',
      OfficialModelMissingReason.modelNotAuthorized => '所选模型未获授权',
      OfficialModelMissingReason.bindingInactive => '模型绑定已失效',
      OfficialModelMissingReason.revoked => '模型授权已撤销',
      OfficialModelMissingReason.modelUnsupported => '模型不受支持',
    };
  }
}
