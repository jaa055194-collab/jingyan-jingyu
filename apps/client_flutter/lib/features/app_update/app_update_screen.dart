import 'package:material_ui/material_ui.dart';

import '../../ui/ui.dart';
import '../ai_config/ai_config_problem_line.dart';
import 'app_update_controller.dart';

/// 应用内更新页：检查 → 从宿主下载安装包（校验 SHA-256）→ 调起系统安装程序。
///
/// 只依赖 [AppUpdatePort]；未注入时如实显示不可用，不伪造任何检查结果。
/// 页面自己持有控制器（[createPort]），路由重建不会换控制器、取消下载或把
/// 已下载状态重置回 idle；离开页面时才取消下载并释放控制器。
class AppUpdateScreen extends StatefulWidget {
  const AppUpdateScreen({super.key, this.port, this.createPort});

  /// 宿主 + Android 平台驱动的状态机；为空时本页只说明不可用。
  final AppUpdatePort? port;

  /// 只调用一次：本页第一次挂载时创建自己的控制器。
  /// 返回 null 时本页如实显示不可用（未连接/未解锁/非 Android）。
  final AppUpdatePort? Function()? createPort;

  @override
  State<AppUpdateScreen> createState() => _AppUpdateScreenState();
}

class _AppUpdateScreenState extends State<AppUpdateScreen>
    with WidgetsBindingObserver {
  AppUpdatePort? _port;
  bool _ownsPort = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _adopt(widget.port ?? widget.createPort?.call());
  }

  @override
  void didUpdateWidget(AppUpdateScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 只接受显式传入的 port 更换；createPort 不参与替换，避免路由重建时
    // 重新创建控制器把正在下载/已下载的状态清空。
    if (widget.port == null || identical(widget.port, _port)) {
      // 还没有控制器（进入本页时未连接/已上锁）时允许再试一次。
      if (_port == null && widget.port == null) _adopt(widget.createPort?.call());
      return;
    }
    final previous = _port;
    previous?.removeListener(_changed);
    previous?.cancelDownload();
    if (_ownsPort) {
      previous?.dispose();
      _ownsPort = false;
    }
    _adopt(widget.port);
  }

  void _adopt(AppUpdatePort? port) {
    _port = port;
    _ownsPort = widget.port == null && port != null;
    port?.addListener(_changed);
    port?.initialize();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    final port = _port;
    port?.removeListener(_changed);
    port?.cancelDownload();
    if (_ownsPort) port?.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // 从"安装未知应用"设置页返回时，重新读取授权状态。
    if (state == AppLifecycleState.resumed) {
      _port?.refreshInstallPermission();
    }
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final port = _port;
    return Scaffold(
      appBar: AppBar(title: const Text('应用更新')),
      body: SafeArea(
        child: port == null
            ? const Padding(
                padding: EdgeInsets.all(JySpace.lg),
                child: AiConfigProblemLine.warning(
                  '连接宿主并解锁后才能检查更新；应用内更新仅支持 Android 客户端。',
                  textKey: Key('app-update-unavailable'),
                ),
              )
            : _content(context, theme, port),
      ),
    );
  }

  Widget _content(BuildContext context, ThemeData theme, AppUpdatePort port) {
    final version = port.currentVersion;
    final release = port.release;
    final progress = port.totalBytes > 0 &&
            port.phase == AppUpdatePhase.downloading
        ? (port.downloadedBytes / port.totalBytes).clamp(0.0, 1.0)
        : null;
    return SingleChildScrollView(
      padding: const EdgeInsets.all(JySpace.lg),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('从服务器更新', style: theme.textTheme.titleLarge),
          const SizedBox(height: JySpace.xs),
          const Text(
            '安装包只来自你自己的宿主。下载后先校验 SHA-256，'
            '再交给系统安装程序确认，不会静默安装。',
          ),
          const SizedBox(height: JySpace.lg),
          JySlab(
            key: const Key('app-update-current'),
            tone: JyTone.raised,
            padding: const EdgeInsets.all(JySpace.md),
            child: Row(
              children: [
                Icon(Icons.phone_android, color: theme.colorScheme.primary),
                const SizedBox(width: JySpace.sm),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('当前版本', style: theme.textTheme.titleMedium),
                      const SizedBox(height: 4),
                      Text(
                        version == null ? '正在读取本机版本…' : version.label,
                        key: const Key('app-update-current-version'),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: JySpace.lg),
          JyGroup(
            header: '服务器安装包',
            footer: '宿主上的安装包目录有更新时，这里会显示最新版本；下载与安装都需要你确认。',
            children: [
              Padding(
                padding: const EdgeInsets.all(JySpace.lg),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    _statusLine(theme, port),
                    if (release != null &&
                        port.phase != AppUpdatePhase.upToDate) ...[
                      const SizedBox(height: JySpace.xs),
                      Text(
                        '${release.versionName} (${release.versionCode}) · '
                        '${_mib(release.sizeBytes)} MiB',
                        key: const Key('app-update-release'),
                        style: theme.textTheme.titleSmall,
                      ),
                    ],
                    if (progress != null) ...[
                      const SizedBox(height: JySpace.sm),
                      LinearProgressIndicator(
                        key: const Key('app-update-progress'),
                        value: progress,
                      ),
                      const SizedBox(height: JySpace.xs),
                      Text(
                        '已下载 ${_mib(port.downloadedBytes)} / '
                        '${_mib(port.totalBytes)} MiB',
                        key: const Key('app-update-progress-text'),
                      ),
                    ],
                    const SizedBox(height: JySpace.md),
                    ..._actions(theme, port),
                  ],
                ),
              ),
            ],
          ),
          if (port.error case final error?) ...[
            const SizedBox(height: JySpace.sm),
            AiConfigNoticeLine(
              error,
              textKey: const Key('app-update-error'),
              problem: true,
            ),
          ],
          if (port.notice case final notice?) ...[
            const SizedBox(height: JySpace.sm),
            AiConfigNoticeLine(
              notice,
              textKey: const Key('app-update-notice'),
              problem: false,
            ),
          ],
        ],
      ),
    );
  }

  Widget _statusLine(ThemeData theme, AppUpdatePort port) {
    return switch (port.phase) {
      AppUpdatePhase.idle => const Text(
        '点击"检查更新"，从服务器读取最新安装包。',
        key: Key('app-update-status'),
      ),
      AppUpdatePhase.checking => const Row(
        children: [
          SizedBox(
            width: 18,
            height: 18,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
          SizedBox(width: JySpace.sm),
          Flexible(
            child: Text('正在检查更新…', key: Key('app-update-status')),
          ),
        ],
      ),
      AppUpdatePhase.noRelease => const Text(
        '服务器还没有发布安装包。',
        key: Key('app-update-status'),
      ),
      AppUpdatePhase.upToDate => const Text(
        '已是最新版本。',
        key: Key('app-update-status'),
      ),
      AppUpdatePhase.available => Text(
        '发现新版本，可下载并安装。',
        key: const Key('app-update-status'),
        style: theme.textTheme.titleSmall,
      ),
      AppUpdatePhase.downloading => const Text(
        '正在下载并校验安装包…',
        key: Key('app-update-status'),
      ),
      AppUpdatePhase.ready => Text(
        port.installPermissionMissing
            ? '安装包已下载，还差一步授权。'
            : '安装包已下载并校验，点击安装。',
        key: const Key('app-update-status'),
        style: theme.textTheme.titleSmall,
      ),
      AppUpdatePhase.installing => const Text(
        '已调起系统安装程序，请在系统界面确认。',
        key: Key('app-update-status'),
      ),
      AppUpdatePhase.failed => const Text(
        '更新没有完成，可重试。',
        key: Key('app-update-status'),
      ),
    };
  }

  List<Widget> _actions(ThemeData theme, AppUpdatePort port) {
    switch (port.phase) {
      case AppUpdatePhase.idle:
      case AppUpdatePhase.noRelease:
      case AppUpdatePhase.upToDate:
      case AppUpdatePhase.failed:
        return [
          FilledButton.icon(
            key: const Key('app-update-check'),
            onPressed: port.busy ? null : () => port.check(),
            icon: const Icon(Icons.refresh),
            label: const Text('检查更新'),
          ),
        ];
      case AppUpdatePhase.checking:
        return [
          FilledButton.icon(
            key: const Key('app-update-check'),
            onPressed: null,
            icon: const Icon(Icons.refresh),
            label: const Text('检查更新'),
          ),
        ];
      case AppUpdatePhase.available:
        return [
          FilledButton.icon(
            key: const Key('app-update-download'),
            onPressed: () => port.download(),
            icon: const Icon(Icons.download),
            label: const Text('下载并安装'),
          ),
        ];
      case AppUpdatePhase.downloading:
        return [
          TextButton.icon(
            key: const Key('app-update-cancel'),
            onPressed: port.cancelDownload,
            icon: const Icon(Icons.close),
            label: const Text('取消下载'),
          ),
        ];
      case AppUpdatePhase.ready:
        return [
          if (port.installPermissionMissing) ...[
            AiConfigProblemLine.warning(
              '系统要求先允许本应用"安装未知应用"，授权后返回本页安装。',
              textKey: const Key('app-update-permission'),
            ),
            const SizedBox(height: JySpace.sm),
            OutlinedButton.icon(
              key: const Key('app-update-open-settings'),
              onPressed: () => port.openInstallPermissionSettings(),
              icon: const Icon(Icons.settings_outlined),
              label: const Text('去允许安装'),
            ),
            const SizedBox(height: JySpace.sm),
          ],
          FilledButton.icon(
            key: const Key('app-update-install'),
            onPressed: port.installPermissionMissing ? null : () => port.install(),
            icon: const Icon(Icons.system_update_alt),
            label: const Text('安装'),
          ),
        ];
      case AppUpdatePhase.installing:
        return [
          OutlinedButton.icon(
            key: const Key('app-update-install'),
            onPressed: () => port.install(),
            icon: const Icon(Icons.system_update_alt),
            label: const Text('再次调起安装'),
          ),
        ];
    }
  }
}

String _mib(int bytes) => (bytes / (1024 * 1024)).toStringAsFixed(1);
