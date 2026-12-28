/// Agent / MCP 激活状态区块。
///
/// 区块只依赖窄接口 [PluginActivationView]，不直接持有控制器、不触发平台 IO；
/// 概览模式显示计数与工具箱边界，详情模式按插件包显示每个入口的激活状态、
/// 工具数量与无正文问题。页面插件（page runtime）只标记为页面入口，不被当作
/// 「Agent/MCP 已运行」。
///
/// 工具调用边界：
/// - 插件入口激活只更新插件运行状态，不等同于模型已获工具调用权限；
/// - 实际调用仍经过 `PluginActivationService.tools` / `callTool` 的权限检查；
/// - 工具说明与 inputSchema 来自插件，只作为不可信元数据。
library;

import 'package:material_ui/material_ui.dart';

import 'package:jingyu_plugin_runtime/plugin_activation.dart';

import '../../app/status_panel.dart';
import '../../ui/ui.dart';

/// 激活区块需要的只读视图与批量操作。
abstract interface class PluginActivationView {
  /// 当前激活快照（bundle / 入口 / 工具计数）。
  PluginActivationSnapshot get activation;

  /// 是否有激活/停用操作进行中。
  bool get activationBusy;

  /// 工具箱中当前可调用的工具（Host 扩展工具与 MCP 工具同一边界）。
  List<PluginAgentTool> get agentTools;

  /// 激活所有已启用插件包；页面插件只会被标记为 page runtime。
  Future<void> activateAll();

  /// 停用所有已激活的 Agent/MCP 贡献并关闭 MCP 会话。
  Future<void> deactivateAll();
}

/// 激活区块：`bundleId == null` 为概览，否则为单个插件包的入口详情。
class PluginActivationSection extends StatelessWidget {
  const PluginActivationSection({
    super.key,
    required this.view,
    this.bundleId,
  });

  /// 只读视图。
  final PluginActivationView view;

  /// 为空时显示全局概览；否则显示该插件包的入口详情。
  final String? bundleId;

  /// 稳定的根节点 Key。
  static const Key sectionKey = Key('plugin-activation-section');

  @override
  Widget build(BuildContext context) {
    final String? bundleId = this.bundleId;
    return Padding(
      key: sectionKey,
      padding: const EdgeInsets.symmetric(vertical: JySpace.sm),
      child: bundleId == null
          ? _ActivationOverview(view: view)
          : _BundleActivation(view: view, bundleId: bundleId),
    );
  }
}

class _ActivationOverview extends StatelessWidget {
  const _ActivationOverview({required this.view});

  final PluginActivationView view;

  @override
  Widget build(BuildContext context) {
    final JyPalette palette = JyPalette.of(context);
    final TextTheme text = Theme.of(context).textTheme;
    final PluginActivationSnapshot activation = view.activation;
    final bool busy = view.activationBusy;
    final List<PluginAgentTool> tools = view.agentTools;
    final int failed = activation.failedBundleCount;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        const JySectionHeader(title: 'Agent / MCP 激活'),
        // 开放区块：计数、诚实说明与真实批量操作，不再包一层板。
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Wrap(
                spacing: JySpace.xl,
                runSpacing: JySpace.sm,
                children: <Widget>[
                  _CountText(
                    key: const Key('plugin-activation-count-active'),
                    label: '已激活 bundle',
                    value: activation.activeBundleCount,
                    palette: palette,
                    text: text,
                  ),
                  _CountText(
                    key: const Key('plugin-activation-count-failed'),
                    label: '失败',
                    value: failed,
                    palette: palette,
                    text: text,
                  ),
                  _CountText(
                    key: const Key('plugin-activation-count-page'),
                    label: 'page runtime',
                    value: activation.pageRuntimeEntryCount,
                    palette: palette,
                    text: text,
                  ),
                  _CountText(
                    key: const Key('plugin-activation-count-tools'),
                    label: '工具',
                    value: activation.toolCount,
                    palette: palette,
                    text: text,
                  ),
                ],
              ),
              const SizedBox(height: JySpace.sm),
              Text(
                '当前客户端不提供模型工具调用开关；'
                '插件入口激活不代表模型已获得工具调用权限；'
                '工具调用仍须经过宿主权限检查；'
                '页面插件（page runtime）不等于 Agent/MCP 已运行。',
                key: const Key('plugin-activation-honest-note'),
                style: text.bodySmall?.copyWith(color: palette.text3),
              ),
              if (failed > 0) ...<Widget>[
                const SizedBox(height: JySpace.sm),
                JyBanner(
                  key: const Key('plugin-activation-error'),
                  message:
                      '有 $failed 个插件包激活失败；'
                      '失败原因在对应插件包的入口详情中查看。',
                ),
              ],
              if (busy) ...<Widget>[
                const SizedBox(height: JySpace.md),
                const _BusyLine(),
              ],
              const SizedBox(height: JySpace.md),
              _ActionRow(
                view: view,
                busy: busy,
                activateLabel: '激活全部',
                deactivateLabel: '停用全部',
                activateKey: const Key('plugin-activation-activate-all'),
                deactivateKey: const Key('plugin-activation-deactivate-all'),
              ),
            ],
        ),
        if (tools.isEmpty)
          Padding(
            padding: const EdgeInsets.only(top: JySpace.sm),
            child: Text(
              '工具箱中还没有可调用的工具。',
              key: const Key('plugin-activation-tools-empty'),
              style: text.bodySmall?.copyWith(color: palette.text3),
            ),
          )
        else ...<Widget>[
          const SizedBox(height: JySpace.md),
          const JySectionHeader(title: '工具箱'),
          // 工具箱是开放列表，发丝线分隔，不再包卡片。
          Column(
            key: const Key('plugin-tool-list'),
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              for (var index = 0; index < tools.length; index++) ...<Widget>[
                if (index > 0)
                  Divider(
                    height: 1,
                    thickness: 1,
                    indent: JySpace.lg,
                    endIndent: JySpace.md,
                    color: palette.hairline,
                  ),
                _ToolRow(tool: tools[index]),
              ],
            ],
          ),
          Padding(
            padding: const EdgeInsets.only(top: JySpace.xs),
            child: Text(
              '工具名与 inputSchema 来自插件，只作为不可信元数据；'
              '当前客户端不提供模型工具调用开关，工具不会因插件激活自动提供给模型；'
              '调用仍须经过宿主权限检查。',
              style: text.bodySmall?.copyWith(color: palette.text3),
            ),
          ),
        ],
      ],
    );
  }
}

class _BundleActivation extends StatelessWidget {
  const _BundleActivation({required this.view, required this.bundleId});

  final PluginActivationView view;
  final String bundleId;

  @override
  Widget build(BuildContext context) {
    final JyPalette palette = JyPalette.of(context);
    final TextTheme text = Theme.of(context).textTheme;
    final PluginActivationSnapshot activation = view.activation;
    final PluginBundleActivationStatus? bundle = activation.forBundle(bundleId);
    if (bundle == null) {
      return StatusPanel(
        icon: Icons.extension_off_outlined,
        tone: StatusTone.offline,
        title: '没有可激活的 Agent/MCP 入口；页面插件不等于已运行',
        titleKey: const Key('plugin-activation-empty'),
        detail: '未找到该插件包（可能未安装、已停用或状态尚未加载）。',
      );
    }
    final bool busy = view.activationBusy;
    final bool hasAgentEntry = bundle.entries.any(
      (entry) =>
          entry.kind == PluginEntryActivationKind.hostExtension ||
          entry.kind == PluginEntryActivationKind.mcp,
    );
    final PluginActivationIssue? bundleIssue = bundle.issue;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        JySectionHeader(
          title: 'Agent / MCP 激活',
          trailing: Text(
            bundleId,
            style: text.labelSmall?.copyWith(color: palette.text3),
          ),
        ),
        // 入口列表开放呈现：每个入口的真实类型与状态都直接可读。
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            for (var index = 0; index < bundle.entries.length; index++)
              ...<Widget>[
                if (index > 0)
                  Divider(
                    height: 1,
                    thickness: 1,
                    indent: JySpace.lg,
                    endIndent: JySpace.md,
                    color: palette.hairline,
                  ),
                _EntryRow(entry: bundle.entries[index]),
              ],
          ],
        ),
        if (bundleIssue != null)
          Padding(
            padding: const EdgeInsets.only(top: JySpace.sm),
            child: JyBanner(
              key: const Key('plugin-activation-error'),
              message: '该插件包激活失败：${_issueDescription(bundleIssue)}',
            ),
          ),
        if (!hasAgentEntry) ...<Widget>[
          const SizedBox(height: JySpace.sm),
          Text(
            '没有可激活的 Agent/MCP 入口；页面插件不等于已运行',
            key: const Key('plugin-activation-empty'),
            style: text.bodySmall?.copyWith(color: palette.text3),
          ),
        ],
        if (busy) ...<Widget>[
          const SizedBox(height: JySpace.md),
          const _BusyLine(),
        ],
        if (hasAgentEntry) ...<Widget>[
          const SizedBox(height: JySpace.md),
          _ActionRow(
            view: view,
            busy: busy,
            // 这里复用全局激活入口：文案明确作用于全部已启用插件包，避免
            // 被误解为只操作当前详情页的这一个包。
            activateLabel: '全部重新激活',
            deactivateLabel: '全部停用',
            activateKey: const Key('plugin-activation-activate-all'),
            deactivateKey: const Key('plugin-activation-deactivate-all'),
          ),
        ],
        const SizedBox(height: JySpace.sm),
        Text(
          '当前客户端不提供模型工具调用开关；'
          '插件激活不代表模型已获得工具调用权限；'
          '工具调用仍须经过宿主权限检查。'
          '页面插件（page runtime）不等于 Agent/MCP 已运行。',
          style: text.bodySmall?.copyWith(color: palette.text3),
        ),
      ],
    );
  }
}

class _ActionRow extends StatelessWidget {
  const _ActionRow({
    required this.view,
    required this.busy,
    required this.activateLabel,
    required this.deactivateLabel,
    required this.activateKey,
    required this.deactivateKey,
  });

  final PluginActivationView view;
  final bool busy;
  final String activateLabel;
  final String deactivateLabel;
  final Key activateKey;
  final Key deactivateKey;

  @override
  Widget build(BuildContext context) {
    return OverflowBar(
      alignment: MainAxisAlignment.start,
      spacing: JySpace.sm,
      overflowSpacing: JySpace.sm,
      children: <Widget>[
        JyPressable(
          borderRadius: BorderRadius.circular(JyRadius.md),
          enabled: !busy,
          child: FilledButton.icon(
            key: activateKey,
            onPressed: busy ? null : view.activateAll,
            icon: const Icon(Icons.play_circle_outline, size: 18),
            label: Text(activateLabel),
          ),
        ),
        JyPressable(
          borderRadius: BorderRadius.circular(JyRadius.md),
          enabled: !busy,
          child: OutlinedButton.icon(
            key: deactivateKey,
            onPressed: busy ? null : view.deactivateAll,
            icon: const Icon(Icons.pause_circle_outline, size: 18),
            label: Text(deactivateLabel),
          ),
        ),
      ],
    );
  }
}

class _BusyLine extends StatelessWidget {
  const _BusyLine();

  @override
  Widget build(BuildContext context) {
    return Row(
      key: const Key('plugin-activation-busy'),
      children: <Widget>[
        SizedBox.square(
          dimension: JySpace.lg,
          child: const JyBusyIndicator(label: '正在更新激活状态…'),
        ),
        const SizedBox(width: JySpace.sm),
        Expanded(
          child: Text(
            '正在更新激活状态…',
            style: Theme.of(context).textTheme.bodySmall?.copyWith(
              color: JyPalette.of(context).text2,
            ),
          ),
        ),
      ],
    );
  }
}

class _CountText extends StatelessWidget {
  const _CountText({
    super.key,
    required this.label,
    required this.value,
    required this.palette,
    required this.text,
  });

  final String label;
  final int value;
  final JyPalette palette;
  final TextTheme text;

  @override
  Widget build(BuildContext context) {
    return Text(
      '$label $value',
      style: text.titleMedium?.copyWith(
        color: value > 0 ? palette.text1 : palette.text2,
        fontFeatures: JyTypography.tabularFigures,
      ),
    );
  }
}

class _EntryRow extends StatelessWidget {
  const _EntryRow({required this.entry});

  final PluginEntryActivationStatus entry;

  @override
  Widget build(BuildContext context) {
    final JyPalette palette = JyPalette.of(context);
    final TextTheme text = Theme.of(context).textTheme;
    final PluginActivationIssue? issue = entry.issue;
    return Padding(
      key: Key('plugin-activation-entry-${entry.pluginId}'),
      padding: const EdgeInsetsDirectional.fromSTEB(
        JySpace.lg,
        JySpace.sm,
        JySpace.md,
        JySpace.sm,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  entry.pluginId,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: text.bodyMedium?.copyWith(color: palette.text1),
                ),
              ),
              const SizedBox(width: JySpace.sm),
              _Tag(
                label: _kindLabel(entry.kind),
                emphasize: entry.kind != PluginEntryActivationKind.page,
              ),
              const SizedBox(width: JySpace.xs),
              _Tag(
                label: _stateLabel(entry.state),
                emphasize: entry.state == PluginActivationState.active,
                danger: entry.state == PluginActivationState.failed,
              ),
            ],
          ),
          const SizedBox(height: JySpace.xs),
          Text(
            entry.kind == PluginEntryActivationKind.page
                ? '页面入口：只表示可打开的页面，不是 Agent/MCP 运行。'
                : '工具 ${entry.toolCount} 个',
            style: text.bodySmall?.copyWith(color: palette.text2),
          ),
          if (issue != null)
            Padding(
              padding: const EdgeInsets.only(top: JySpace.xs),
              child: Text(
                '失败原因：${_issueDescription(issue)}',
                style: text.bodySmall?.copyWith(color: palette.danger),
              ),
            ),
        ],
      ),
    );
  }
}

class _ToolRow extends StatelessWidget {
  const _ToolRow({required this.tool});

  final PluginAgentTool tool;

  @override
  Widget build(BuildContext context) {
    final JyPalette palette = JyPalette.of(context);
    final TextTheme text = Theme.of(context).textTheme;
    return Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(
        JySpace.lg,
        JySpace.xs,
        JySpace.md,
        JySpace.xs,
      ),
      child: Row(
        children: <Widget>[
          Expanded(
            child: Text(
              tool.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: text.bodySmall?.copyWith(
                color: palette.text1,
                fontFeatures: JyTypography.tabularFigures,
              ),
            ),
          ),
          const SizedBox(width: JySpace.sm),
          Text(
            _toolKindLabel(tool.kind),
            style: text.labelSmall?.copyWith(color: palette.text2),
          ),
        ],
      ),
    );
  }
}

class _Tag extends StatelessWidget {
  const _Tag({
    required this.label,
    this.emphasize = false,
    this.danger = false,
  });

  final String label;
  final bool emphasize;
  final bool danger;

  @override
  Widget build(BuildContext context) {
    final JyPalette palette = JyPalette.of(context);
    final Color foreground = danger
        ? palette.onDangerSoft
        : emphasize
        ? palette.onSignalSoft
        : palette.text2;
    final Color background = danger
        ? palette.dangerSoft
        : emphasize
        ? palette.signalSoft
        : palette.raised;
    return DecoratedBox(
      decoration: ShapeDecoration(color: background, shape: JyShapes.pill),
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: JySpace.sm,
          vertical: 2,
        ),
        child: Text(
          label,
          style: Theme.of(
            context,
          ).textTheme.labelSmall?.copyWith(color: foreground),
        ),
      ),
    );
  }
}

String _kindLabel(PluginEntryActivationKind kind) {
  return switch (kind) {
    PluginEntryActivationKind.hostExtension => 'Agent 扩展',
    PluginEntryActivationKind.mcp => 'MCP',
    PluginEntryActivationKind.page => '页面',
  };
}

String _toolKindLabel(PluginAgentToolKind kind) {
  return switch (kind) {
    PluginAgentToolKind.hostExtension => 'Agent 扩展工具',
    PluginAgentToolKind.mcp => 'MCP 工具',
  };
}

String _stateLabel(PluginActivationState state) {
  return switch (state) {
    PluginActivationState.inactive => '未激活',
    PluginActivationState.activating => '激活中',
    PluginActivationState.active => '已激活',
    PluginActivationState.failed => '失败',
  };
}

/// 无正文的问题描述：中文类别 + 稳定问题码，不拼接异常正文。
String _issueDescription(PluginActivationIssue issue) {
  return '${_issueLabel(issue.code)}（${issue.code.name}）';
}

String _issueLabel(PluginActivationIssueCode code) {
  return switch (code) {
    PluginActivationIssueCode.disposed => '服务已释放',
    PluginActivationIssueCode.stateUnreadable => '插件状态不可读',
    PluginActivationIssueCode.notInstalled => '插件未安装',
    PluginActivationIssueCode.disabled => '插件已停用',
    PluginActivationIssueCode.packageMissing => '插件包文件缺失',
    PluginActivationIssueCode.packageInvalid => '插件包损坏或校验失败',
    PluginActivationIssueCode.sha256Mismatch => '插件包摘要不符',
    PluginActivationIssueCode.identityMismatch => '插件包身份不符',
    PluginActivationIssueCode.unsupportedRuntime => '不支持的运行类型',
    PluginActivationIssueCode.missingEntry => '缺少入口',
    PluginActivationIssueCode.factoryNotFound => '缺少宿主编译期可信工厂',
    PluginActivationIssueCode.permissionDenied => '权限不足',
    PluginActivationIssueCode.missingDependency => '缺少宿主服务依赖',
    PluginActivationIssueCode.activationFailed => '激活失败',
    PluginActivationIssueCode.callbackFailed => '回调失败',
    PluginActivationIssueCode.timeout => '激活超时',
    PluginActivationIssueCode.duplicateRegistration => '注册名冲突',
    PluginActivationIssueCode.invalidResult => '结果不是合法 JSON',
    PluginActivationIssueCode.mcpConfigInvalid => 'MCP 配置无效',
    PluginActivationIssueCode.mcpPermissionDenied => 'MCP 权限不足',
    PluginActivationIssueCode.mcpNetworkDenied => 'MCP 网络策略拒绝',
    PluginActivationIssueCode.mcpProcessDenied => 'MCP 进程策略拒绝',
    PluginActivationIssueCode.mcpUnsupportedPlatform => '当前平台不支持 MCP stdio',
    PluginActivationIssueCode.mcpTransport => 'MCP 连接失败',
    PluginActivationIssueCode.mcpConflict => 'MCP 工具名冲突',
    PluginActivationIssueCode.mcpClosed => 'MCP 会话已关闭',
    PluginActivationIssueCode.mcpLimitExceeded => 'MCP 超出资源上限',
    PluginActivationIssueCode.mcpMalformedResponse => 'MCP 响应无效',
    PluginActivationIssueCode.mcpRemoteError => 'MCP 服务器返回错误',
    PluginActivationIssueCode.mcpTimeout => 'MCP 请求超时',
    PluginActivationIssueCode.mcpUnknownTool => '未知的 MCP 工具',
    PluginActivationIssueCode.deactivationFailed => '停用失败',
  };
}
