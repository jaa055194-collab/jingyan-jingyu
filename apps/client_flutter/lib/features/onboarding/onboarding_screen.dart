import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../../app/runtime.dart';
import '../../app/shell_view_model.dart';
import '../../ui/ui.dart';
import '../official_agent/official_agent_host.dart';
import '../official_agent/official_local_agent_screen.dart';
import '../settings/runtime_diagnostics_screen.dart';
import 'insecure_http_consent.dart';
import 'room_presets.dart';

class OnboardingScreen extends StatefulWidget {
  const OnboardingScreen({
    super.key,
    required this.model,
    this.initialStep = 0,
    this.onClose,
    this.localAgentHostBuilder = OfficialAgentHost.create,
  });
  final ShellViewModel model;

  /// R3/G7: host builder for the standalone local-only Agent page. Defaults to
  /// the production factory; tests/evidence may inject a fake host instead.
  final OfficialAgentHost? Function(ShellViewModel model) localAgentHostBuilder;

  /// Character/room setup can be reopened later at step 1 while keeping the
  /// same screens; zero retains the initial connect step.
  final int initialStep;

  /// Set when this screen is pushed as optional world setup; enables back.
  final VoidCallback? onClose;
  @override
  State<OnboardingScreen> createState() => _OnboardingScreenState();
}

class _OnboardingScreenState extends State<OnboardingScreen> {
  final address = TextEditingController();
  final invite = TextEditingController();
  final displayName = TextEditingController();
  final accountId = TextEditingController();
  final deviceName = TextEditingController();
  final password = TextEditingController();
  bool existingAccount = false;
  bool useHttp = false;
  bool loginFailed = false;
  late int step = widget.initialStep.clamp(0, 2);
  String? sessionAccount;

  @override
  void initState() {
    super.initState();
    sessionAccount = widget.model.connectedAccountId;
    useHttp = widget.model.allowInsecureHttp;
  }

  @override
  void didUpdateWidget(covariant OnboardingScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    final current = widget.model.connectedAccountId;
    if (sessionAccount != null && current != sessionAccount) {
      step = current == null ? 0 : widget.initialStep.clamp(0, 2);
      previewPreset = null;
      validation = null;
    }
    sessionAccount = current;
  }

  String character = 'whale';
  String preset = 'quiet';
  String? previewPreset;
  String? validation;
  @override
  void dispose() {
    address.dispose();
    invite.dispose();
    displayName.dispose();
    accountId.dispose();
    deviceName.dispose();
    password.dispose();
    super.dispose();
  }

  bool _isLoopback(Uri uri) {
    final ip = InternetAddress.tryParse(uri.host);
    return uri.host == 'localhost' || (ip?.isLoopback ?? false);
  }

  Future<void> _setUseHttp(bool value) async {
    if (value && !await confirmInsecureHttpRisk(context)) return;
    setState(() {
      useHttp = value;
      final current = address.text.trim();
      if (current.startsWith('http://') || current.startsWith('https://')) {
        final rest = current.substring(current.indexOf('://') + 3);
        address.text = '${value ? 'http' : 'https'}://$rest';
        address.selection = TextSelection.collapsed(
          offset: address.text.length,
        );
      }
    });
    await widget.model.setAllowInsecureHttp(value);
  }

  Future<void> connect() async {
    if (widget.model.busy) return;
    final uri = Uri.tryParse(address.text.trim());
    String? problem;
    if (uri == null ||
        !uri.hasAuthority ||
        uri.host.isEmpty ||
        !['http', 'https'].contains(uri.scheme)) {
      problem = '请输入完整的 http(s) 宿主地址';
    } else if (!useHttp && uri.scheme == 'http' && !_isLoopback(uri)) {
      problem = '使用 HTTP 请先打开下面的「使用 HTTP」开关，或把地址改成 https://';
    } else if (useHttp && uri.scheme == 'https') {
      problem = '已打开 HTTP 开关，请把地址改成 http://，或关闭开关使用 HTTPS';
    } else if (existingAccount && accountId.text.trim().isEmpty) {
      problem = '请输入已有账户 ID';
    } else if (!existingAccount &&
        (invite.text.trim().isEmpty || displayName.text.trim().isEmpty)) {
      problem = '创建新账户需要邀请码和显示名称';
    } else if (!existingAccount && displayName.text.trim().length > 100) {
      problem = '显示名称不能超过 100 个字符';
    } else if (deviceName.text.trim().isEmpty) {
      problem = '请输入设备名称';
    } else if (deviceName.text.trim().length > 100) {
      problem = '设备名称不能超过 100 个字符';
    } else if (password.text.isEmpty) {
      problem = '请输入账户密码';
    } else if (password.text.length > 1024 ||
        (!existingAccount && password.text.length < 12)) {
      problem = existingAccount ? '账户密码不能超过 1024 个字符' : '新账户密码需要 12–1024 个字符';
    }
    setState(() => validation = problem);
    if (problem != null) return;
    widget.model.clearError();
    await widget.model.connectHost(
      address.text.trim(),
      existingAccount ? '' : invite.text.trim(),
      displayName: existingAccount ? '' : displayName.text.trim(),
      password: password.text,
      deviceName: deviceName.text.trim(),
      accountId: existingAccount ? accountId.text.trim() : '',
      allowInsecureHttp: useHttp,
    );
    if (!mounted) return;
    if (widget.model.error != null) {
      setState(() => loginFailed = true);
      return;
    }
    password.clear();
    setState(() {
      loginFailed = false;
      step = 1;
    });
  }

  /// R3/G7: opens the standalone local-only Agent page (no host login).
  Future<void> _openLocalAgent() async {
    final host = widget.localAgentHostBuilder(widget.model);
    if (host == null) {
      // Honest absence only (e.g. a view-model that cannot run the runtime).
      setState(() => validation = '本机 Agent 暂不可用，请稍后重试。');
      return;
    }
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => OfficialLocalAgentScreen(host: host),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final model = widget.model;
    return Scaffold(
      appBar: AppBar(
        title: const Text('鲸言鲸语'),
        actions: [
          if (model case ClientRuntime(diagnostics: final diagnostics?))
            TextButton(
              key: const Key('onboarding-runtime-diagnostics'),
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) =>
                      RuntimeDiagnosticsScreen(diagnostics: diagnostics),
                ),
              ),
              child: const Text('运行日志'),
            ),
        ],
        leading: widget.onClose == null
            ? null
            : IconButton(
                tooltip: '返回',
                onPressed: widget.onClose,
                icon: const Icon(Icons.arrow_back),
              ),
      ),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 520),
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(20, 12, 20, 24),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (step == 0 && model.officialLocalOnly) ...[
                    _LocalAgentEntry(
                      onOpen: model.busy ? null : _openLocalAgent,
                    ),
                    const SizedBox(height: JySpace.xl),
                  ],
                  Text(
                    '初次设置 · ${step + 1}/3',
                    style: Theme.of(context).textTheme.labelLarge
                        ?.copyWith(color: JyPalette.of(context).text3),
                  ),
                  const SizedBox(height: JySpace.md),
                  // Telegram 式三段步骤条：连接 → 形象 → 房间；不再有装饰光核。
                  _OnboardingSteps(step: step),
                  const SizedBox(height: JySpace.xl),
                  Text(
                    ['连接你的宿主', '选择你的形象', '创建你的房间'][step],
                    style: Theme.of(context).textTheme.headlineSmall,
                  ),
                  const SizedBox(height: JySpace.lg),
                  if (step >= 1 && model.connectedAccountId != null) ...[
                    SelectableText('账号 ID：${model.connectedAccountId}'),
                    const SizedBox(height: 8),
                    const Text('保存账号ID可用于已有账号登录'),
                    const SizedBox(height: 24),
                  ],
                  if (step == 0) ...[
                    Text(
                      '填写宿主地址，创建新账户或登录已有账户。',
                      style: Theme.of(context).textTheme.bodyMedium
                          ?.copyWith(color: JyPalette.of(context).text2),
                    ),
                    const SizedBox(height: 24),
                    TextField(
                      key: const Key('host-address'),
                      controller: address,
                      enabled: !model.busy,
                      keyboardType: TextInputType.url,
                      decoration: const InputDecoration(
                        labelText: '宿主地址',
                        hintText: 'https://IP 或 http://IP:8787',
                        border: OutlineInputBorder(),
                      ),
                    ),
                    SwitchListTile(
                      key: const Key('http-scheme-switch'),
                      contentPadding: EdgeInsets.zero,
                      value: useHttp,
                      onChanged: model.busy ? null : _setUseHttp,
                      title: const Text('使用 HTTP（明文）'),
                      subtitle: const Text('默认 HTTPS；开启前需确认风险，仅建议自用/可信网络'),
                    ),
                    const SizedBox(height: 16),
                    Wrap(
                      spacing: 8,
                      children: [
                        ChoiceChip(
                          label: const Text('新建账户'),
                          selected: !existingAccount,
                          onSelected: model.busy
                              ? null
                              : (_) => setState(() {
                                  existingAccount = false;
                                  validation = null;
                                }),
                        ),
                        ChoiceChip(
                          label: const Text('已有账户'),
                          selected: existingAccount,
                          onSelected: model.busy
                              ? null
                              : (_) => setState(() {
                                  existingAccount = true;
                                  validation = null;
                                }),
                        ),
                      ],
                    ),
                    const SizedBox(height: 16),
                    if (existingAccount)
                      TextField(
                        key: const Key('host-account-id'),
                        controller: accountId,
                        enabled: !model.busy,
                        decoration: const InputDecoration(
                          labelText: '账户 ID',
                          border: OutlineInputBorder(),
                        ),
                      )
                    else ...[
                      TextField(
                        key: const Key('host-invite'),
                        controller: invite,
                        enabled: !model.busy,
                        decoration: const InputDecoration(
                          labelText: '邀请码',
                          border: OutlineInputBorder(),
                        ),
                      ),
                      const SizedBox(height: 16),
                      TextField(
                        key: const Key('host-display-name'),
                        controller: displayName,
                        enabled: !model.busy,
                        decoration: const InputDecoration(
                          labelText: '显示名称',
                          helperText: '最多 100 个字符',
                          border: OutlineInputBorder(),
                        ),
                      ),
                    ],
                    const SizedBox(height: 16),
                    TextField(
                      key: const Key('host-device-name'),
                      controller: deviceName,
                      enabled: !model.busy,
                      decoration: const InputDecoration(
                        labelText: '设备名称',
                        helperText: '最多 100 个字符',
                        hintText: '例如：我的电脑',
                        border: OutlineInputBorder(),
                      ),
                    ),
                    const SizedBox(height: 16),
                    TextField(
                      key: const Key('host-password'),
                      controller: password,
                      enabled: !model.busy,
                      obscureText: true,
                      enableSuggestions: false,
                      autocorrect: false,
                      decoration: InputDecoration(
                        labelText: '账户密码',
                        helperText: existingAccount
                            ? '输入已有密码，最多 1024 个字符'
                            : '新账户密码需要 12–1024 个字符',
                        helperMaxLines: 2,
                        border: const OutlineInputBorder(),
                      ),
                    ),
                    if (validation != null)
                      Padding(
                        padding: const EdgeInsets.only(top: 16),
                        child: Text(
                          validation!,
                          style: TextStyle(
                            color: Theme.of(context).colorScheme.error,
                          ),
                        ),
                      ),
                    const SizedBox(height: 24),
                    FilledButton(
                      onPressed: model.busy ? null : connect,
                      child: const Text('连接宿主'),
                    ),
                  ],
                  if (step == 1) ...[
                    const Text('选择一个初始形象，之后可以在个人设置中调整。'),
                    const SizedBox(height: JySpace.md),
                    // 真实预览：当前选中形象的名字与 App 内普通圆形 AI 头像，随选择即时
                    // 更新，不是装饰插画或虚构模型截图。
                    _CharacterPreview(character: character),
                    const SizedBox(height: JySpace.md),
                    Wrap(
                      spacing: 8,
                      children: [
                        for (final item in const {
                          'whale': '小鲸',
                          'fox': '小狐',
                          'cat': '小猫',
                        }.entries)
                          ChoiceChip(
                            label: Text(item.value),
                            selected: character == item.key,
                            onSelected: model.busy
                                ? null
                                : (_) => setState(() => character = item.key),
                          ),
                      ],
                    ),
                    const SizedBox(height: JySpace.xl),
                    FilledButton(
                      onPressed: model.busy
                          ? null
                          : () async {
                              model.clearError();
                              await model.chooseCharacter(character);
                              if (mounted && model.error == null) {
                                setState(() => step = 2);
                              }
                            },
                      child: const Text('下一步'),
                    ),
                    const SizedBox(height: 12),
                    if (model.authenticated) ...[
                      OutlinedButton.icon(
                        key: const Key('defer-world-setup'),
                        onPressed: model.busy
                            ? null
                            : () async {
                                model.clearError();
                                await model.enterChat();
                                if (mounted &&
                                    model.error == null &&
                                    widget.onClose != null) {
                                  widget.onClose!();
                                }
                              },
                        icon: const Icon(Icons.chat_bubble_outline),
                        label: const Text('稍后设置，先进入聊天'),
                      ),
                      const SizedBox(height: 8),
                      const Text('形象和房间属于可选世界设置，之后可在“世界”里继续。'),
                    ],
                  ],
                  if (step == 2) ...[
                    const Text('选择 RoomBrief 预设，生成并检查预览后再确认。'),
                    const SizedBox(height: 16),
                    Wrap(
                      spacing: 8,
                      children: [
                        for (final item in onboardingRoomPresets.values)
                          ChoiceChip(
                            label: Text(item.label),
                            selected: preset == item.id,
                            onSelected: model.busy
                                ? null
                                : (_) => setState(() => preset = item.id),
                          ),
                      ],
                    ),
                    const SizedBox(height: 16),
                    OutlinedButton(
                      onPressed: model.busy
                          ? null
                          : () async {
                              model.clearError();
                              setState(() => previewPreset = null);
                              await model.generateRoom(preset);
                              if (mounted &&
                                  model.error == null &&
                                  model.roomPreview != null) {
                                setState(() => previewPreset = preset);
                              }
                            },
                      child: const Text('生成预览'),
                    ),
                    const SizedBox(height: 16),
                    if (model.roomPreview != null && previewPreset == preset)
                      Semantics(
                        liveRegion: true,
                        child: SelectableText(model.roomPreview!),
                      )
                    else
                      const Text('尚未生成预览。'),
                    const SizedBox(height: 24),
                    FilledButton(
                      onPressed:
                          model.busy ||
                              model.roomPreview == null ||
                              previewPreset != preset
                          ? null
                          : () async {
                              model.clearError();
                              await model.confirmRoom();
                              if (mounted &&
                                  model.error == null &&
                                  widget.onClose != null) {
                                widget.onClose!();
                              }
                            },
                      child: const Text('确认并进入'),
                    ),
                    const SizedBox(height: 12),
                    if (model.authenticated)
                      OutlinedButton.icon(
                        key: const Key('defer-world-setup-room'),
                        onPressed: model.busy
                            ? null
                            : () async {
                                model.clearError();
                                await model.enterChat();
                                if (mounted &&
                                    model.error == null &&
                                    widget.onClose != null) {
                                  widget.onClose!();
                                }
                              },
                        icon: const Icon(Icons.chat_bubble_outline),
                        label: const Text('稍后设置，先进入聊天'),
                      ),
                  ],
                  if (model.busy)
                    const Padding(
                      padding: EdgeInsets.only(top: JySpace.lg),
                      child: JyBusyIndicator(label: '正在连接', linear: true),
                    ),
                  if (model.error != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 16),
                      child: Semantics(
                        liveRegion: true,
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              model.error!,
                              style: TextStyle(
                                color: Theme.of(context).colorScheme.error,
                              ),
                            ),
                            if (loginFailed) ...[
                              const SizedBox(height: 8),
                              Text(
                                '忘记密码请联系宿主管理员重置；客户端不提供自助重置。',
                                key: const Key('login-password-reset-guidance'),
                                style: Theme.of(context).textTheme.bodySmall
                                    ?.copyWith(
                                      color: JyPalette.of(context).text2,
                                    ),
                              ),
                            ],
                          ],
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 形象选择的即时预览：普通圆形 AI 头像（`JyAvatarKind.ai`，无软体光核）
/// 加上当前选中项的真实名字；选择变化时立即更新。
class _CharacterPreview extends StatelessWidget {
  const _CharacterPreview({required this.character});

  final String character;

  static const Map<String, String> labels = {
    'whale': '小鲸',
    'fox': '小狐',
    'cat': '小猫',
  };

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    final label = labels[character] ?? labels['whale']!;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        JyAvatar(label: label, size: 48, kind: JyAvatarKind.ai),
        const SizedBox(width: JySpace.md),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                label,
                style: text.titleMedium?.copyWith(color: palette.text1),
              ),
              Text(
                '将作为初始形象；之后可在世界里继续调整。',
                style: text.bodySmall?.copyWith(color: palette.text3),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _OnboardingSteps extends StatelessWidget {
  const _OnboardingSteps({required this.step});

  final int step;

  static const List<String> labels = ['连接', '形象', '房间'];

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    return Semantics(
      container: true,
      label: '设置步骤 ${step + 1}/3',
      child: Row(
        children: [
          for (var index = 0; index < labels.length; index++) ...[
            if (index > 0)
              Expanded(
                child: Divider(
                  height: 1,
                  thickness: 1,
                  color: palette.hairline,
                ),
              ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: JySpace.sm),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 24,
                    height: 24,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: index <= step
                          ? palette.signalSoft
                          : palette.raised,
                    ),
                    child: Center(
                      child: index < step
                          ? Icon(
                              Icons.check,
                              size: 16,
                              color: palette.onSignalSoft,
                            )
                          : Text(
                              '${index + 1}',
                              style: text.labelMedium?.copyWith(
                                color: index == step
                                    ? palette.onSignalSoft
                                    : palette.text3,
                              ),
                            ),
                    ),
                  ),
                  const SizedBox(width: JySpace.xs),
                  Text(
                    labels[index],
                    style: text.bodySmall?.copyWith(
                      color: index == step ? palette.text1 : palette.text3,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// An offline entry stays visible above the form, without asking for a host.
class _LocalAgentEntry extends StatelessWidget {
  const _LocalAgentEntry({required this.onOpen});
  final VoidCallback? onOpen;

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    return Material(
      color: palette.slab,
      borderRadius: BorderRadius.circular(22),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        key: const Key('onboarding-local-agent-entry'),
        onTap: onOpen,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            ExcludeSemantics(
              child: Image.asset(
                'assets/redesign/sea.jpg',
                height: 108,
                alignment: const Alignment(0, .05),
                fit: BoxFit.cover,
                cacheWidth: 1000,
                errorBuilder: (_, _, _) => const SizedBox.shrink(),
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '本机 Agent（离线，无需登录）',
                          style: text.titleMedium?.copyWith(
                            color: palette.signal,
                          ),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          '不连接宿主，直接在本机创建和运行 Agent；不导入历史、不写回消息。',
                          style: text.bodySmall?.copyWith(color: palette.text2),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  Icon(Icons.arrow_forward_rounded, color: palette.signal),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
