import 'package:material_ui/material_ui.dart';

import '../../app/status_panel.dart';
import '../../net/owner_visibility_api.dart';
import '../../ui/ui.dart';
import 'companion_common.dart';

/// 每 AI 只读「可见性与健康」页。
///
/// 只读：只发 GET，不产生写请求，也不做本机缓存；切换 AI、账号或锁屏后立即
/// 清空。未交付的层显示「未接入」，不显示 0；用量按字节，token 计数不可用时
/// 标「未接入」，无进度条、不暗示可达轮数。
class VisibilityScreen extends StatefulWidget {
  const VisibilityScreen({
    super.key,
    this.api,
    this.aiAccountId,
    this.aiDisplayName,
    this.sessionContext,
    this.sessionChanges,
  });

  final OwnerVisibilityApi? api;
  final String? aiAccountId;
  final String? aiDisplayName;
  final Object? Function()? sessionContext;
  final Listenable? sessionChanges;

  @override
  State<VisibilityScreen> createState() => _VisibilityScreenState();
}

class _VisibilityScreenState extends State<VisibilityScreen> {
  List<VisibilitySwitch>? _switches;
  VisibilityHealth? _health;
  bool _loading = false;
  bool _failed = false;
  bool _sessionInvalid = false;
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
    if (mounted && !_sessionMatches) {
      setState(() {
        _sessionInvalid = true;
        _switches = null;
        _health = null;
        _loading = false;
        _failed = false;
      });
    }
  }

  Future<void> _load() async {
    final api = widget.api;
    final aiId = widget.aiAccountId;
    if (api == null || aiId == null || !mounted || _loading || !_sessionMatches) {
      return;
    }
    setState(() {
      _switches = null;
      _health = null;
      _failed = false;
      _loading = true;
    });
    try {
      final switches = await api.switches(aiId);
      final health = await api.health(aiId);
      if (!mounted || !_sessionMatches) return;
      setState(() {
        _switches = switches;
        _health = health;
        _loading = false;
      });
    } catch (_) {
      if (!mounted || !_sessionMatches) return;
      setState(() {
        _switches = null;
        _health = null;
        _loading = false;
        _failed = true;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final bound = widget.api != null && widget.aiAccountId != null;
    return Scaffold(
      appBar: AppBar(
        title: Text(
          widget.aiDisplayName == null
              ? '可见性与健康'
              : '可见性与健康 · ${widget.aiDisplayName}',
        ),
        actions: [
          IconButton(
            key: const Key('visibility-refresh'),
            tooltip: '刷新',
            onPressed: _loading || !bound || !_sessionMatches ? null : _load,
            icon: const Icon(Icons.refresh_rounded),
          ),
        ],
      ),
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: JySpace.md),
          child: !_sessionMatches
              ? CompanionStatusPanel(
                  panelKey: const Key('visibility-session-invalid'),
                  icon: Icons.lock_outline_rounded,
                  title: '内容已清除',
                  detail: '登录、锁定或账号已变化；请重新打开页面。',
                )
              : _body(context, bound),
        ),
      ),
    );
  }

  Widget _body(BuildContext context, bool bound) {
    if (_loading) {
      return const Center(
        key: ValueKey('visibility-loading'),
        child: Padding(
          padding: EdgeInsets.all(JySpace.xl),
          child: JyBusyIndicator(label: '正在读取可见性'),
        ),
      );
    }
    if (!bound) {
      return CompanionStatusPanel(
        panelKey: const Key('visibility-unbound'),
        tone: StatusTone.offline,
        icon: Icons.link_off_rounded,
        title: '还没有连接宿主',
        detail: '可见性需要接入宿主连接；离线时不显示任何内容，也不做本机缓存。',
      );
    }
    if (_failed) {
      return CompanionStatusPanel(
        panelKey: const Key('visibility-failed'),
        tone: StatusTone.error,
        icon: Icons.cloud_off_rounded,
        title: '没能读取可见性',
        detail: '读取失败，请稍后手动重试；不会自动重试。',
        action: FilledButton.tonal(
          key: const Key('visibility-retry'),
          onPressed: _load,
          child: const Text('手动重试'),
        ),
      );
    }
    final switches = _switches;
    final health = _health;
    if (switches == null || health == null) return const SizedBox.shrink();
    return ListView(
      key: const Key('visibility-body'),
      padding: EdgeInsets.zero,
      children: [
        const CompanionHint(
          '只读页面：不产生任何写请求，也不做本机缓存。'
          '关闭开关仍请到各自设置页；未交付的层显示「未接入」。',
        ),
        JySlab(
          key: const Key('visibility-switches'),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('生效授权与开关', style: Theme.of(context).textTheme.titleSmall),
              for (final item in switches)
                Padding(
                  key: Key('visibility-switch-${item.id}'),
                  padding: const EdgeInsets.only(top: JySpace.xs),
                  child: Text(
                    '${_label(item.id)}：${_state(item.state)}（${item.reason}）'
                    ' · 关闭位置：${item.disableHint}',
                  ),
                ),
            ],
          ),
        ),
        const SizedBox(height: JySpace.sm),
        JySlab(
          key: const Key('visibility-health'),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('用量与健康', style: Theme.of(context).textTheme.titleSmall),
              Text(
                '近期消息 ${health.recentMessages} 条 · ${_size(health.recentBytes)}'
                '（口径 ${health.window}，按字节）。',
              ),
              Text(
                'token 计数：${health.tokenAccounting == 'unavailable' ? '未接入' : health.tokenAccounting}。',
                style: Theme.of(context).textTheme.bodySmall,
              ),
              Text(
                // R3/T2 起，待回应计数只作信息展示：未回复不再停发或降频，
                // 也不再自动暂停普通主动计划。这里绝不把它呈现为计划状态或
                // 跳过原因；宿主仍返回的 paused 项只可能是历史/手动暂停。
                health.unansweredAvailable
                    ? '待回应计数：${health.unansweredPending} 条（仅信息，不影响计划与停发）'
                          '${health.unansweredPaused == 0 ? '' : ' · 历史/手动暂停 ${health.unansweredPaused} 条'}。'
                    : '待回应计数：未接入${health.unansweredReason == null ? '' : '（${health.unansweredReason}）'}',
                key: const Key('visibility-unanswered'),
                style: Theme.of(context).textTheme.bodySmall,
              ),
              for (final gate in health.gates)
                Padding(
                  key: Key('visibility-gate-${gate.id}'),
                  padding: const EdgeInsets.only(top: JySpace.xs),
                  child: Text('${_label(gate.id)}：${_state(gate.state)}（${gate.reason}）'),
                ),
            ],
          ),
        ),
        const SizedBox(height: JySpace.xxl),
      ],
    );
  }

  static String _size(int bytes) =>
      bytes < 1024 ? '$bytes B' : '${(bytes / 1024).toStringAsFixed(1)} KB';

  static String _label(String id) => switch (id) {
    'direct_chat' => '私聊授权',
    'history_context' => '近期历史',
    'about_me_context' => '关于我',
    'auto_memory' => '自动记忆',
    'semantic_ranking' => '语义排序',
    'recall' => '召回',
    'summaries' => '摘要',
    'image_vision' => '图片视觉',
    _ => id,
  };

  static String _state(String state) => switch (state) {
    'granted' => '已生效',
    'denied' => '未开启',
    'not_connected' => '未接入',
    _ => state,
  };
}
