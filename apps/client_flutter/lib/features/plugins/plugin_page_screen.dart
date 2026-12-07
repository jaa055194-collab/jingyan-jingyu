import 'dart:async';
import 'dart:io';

import 'package:jingyu_plugin_runtime/jingyu_plugin_runtime.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/status_panel.dart';
import '../../platform/native_platform.dart';
import '../../ui/ui.dart';
import 'plugin_controller.dart';
import 'plugin_document.dart';
import 'plugin_page_gateway.dart';
import 'plugin_runtime_controller.dart';
import 'plugin_webview_android.dart';

Future<bool> _saveDocumentWithNativePlatform(
  PluginDocumentPayload document,
) async {
  final saved = await NativePlatform().saveDocumentFile(
    suggestedName: document.name,
    bytes: document.bytes,
    mime: document.mime,
  );
  return saved != null;
}

/// 页面插件运行页：Android WebView + 现有沙箱会话 + 页面能力网关。
///
/// 页面只从已暂存的包目录加载；会话启动后由现有 [PluginSandboxSession]
/// 负责权限、限流和 JSON-RPC 编解码。能力范围见 [PluginPageGateway]。
class PluginPageScreen extends StatefulWidget {
  const PluginPageScreen({
    super.key,
    required this.target,
    this.plugins,
    this.embedded = false,
    this.onClose,
    PluginDocumentSave? onSaveDocument,
    this.onPresentDocument,
  }) : onSaveDocument = onSaveDocument ?? _saveDocumentWithNativePlatform;

  final PluginPageTarget target;
  final PluginController? plugins;
  final bool embedded;
  final VoidCallback? onClose;
  final PluginDocumentSave onSaveDocument;
  final PluginDocumentPresent? onPresentDocument;

  @override
  State<PluginPageScreen> createState() => _PluginPageScreenState();
}

class _PluginPageScreenState extends State<PluginPageScreen>
    with WidgetsBindingObserver {
  late String _title = widget.target.bundle.name;
  PluginWebViewController? _controller;
  StreamSubscription<String>? _messages;
  StreamSubscription<PluginWebViewFailure>? _failures;
  PluginSandbox? _sandbox;
  PluginSandboxSession? _session;
  PluginWebViewFailure? _failure;
  final List<String> _pendingMessages = <String>[];
  bool _disposed = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final controller = _controller;
    if (controller == null) return;
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive ||
        state == AppLifecycleState.hidden) {
      unawaited(controller.pause());
    } else if (state == AppLifecycleState.resumed) {
      unawaited(controller.resume());
    }
  }

  void _attach(PluginWebViewController controller) {
    if (_disposed) return;
    _controller = controller;
    _messages = controller.messages.listen(_onMessage);
    _failures = controller.failures.listen(_onFailure);
    unawaited(_openSession(controller));
  }

  Future<void> _openSession(PluginWebViewController controller) async {
    final target = widget.target;
    final plugins = widget.plugins;
    final gateway = PluginPageGateway(
      bundleId: target.bundle.bundleId,
      pluginId: target.entry.id,
      platform: 'android',
      onTitle: _setTitle,
      onClose: _close,
      onToast: _toast,
      saveDocument: widget.onSaveDocument,
      presentDocument: widget.onPresentDocument,
      slots: plugins?.slots,
      slotEntry: target.entry,
      policy: target.launch.policy,
      readConfig: plugins == null
          ? null
          : () => plugins.configFor(target.bundle.bundleId),
      writeConfig: plugins == null
          ? null
          : (config) async {
              final outcome = await plugins.setConfig(
                target.bundle.bundleId,
                config,
              );
              if (!outcome.ok) {
                throw ArgumentError(outcome.issue?.message ?? '配置保存失败');
              }
              return true;
            },
    );
    final sandbox = PluginSandbox();
    try {
      final session = await sandbox.open(
        policy: target.launch.policy,
        channel: _SandboxChannel(controller),
        gateway: gateway,
        onStop: (pluginId) async {
          await plugins?.slots.endSession(pluginId);
        },
      );
      if (_disposed) {
        await sandbox.closeAll();
        return;
      }
      _sandbox = sandbox;
      _session = session;
      final pending = List<String>.of(_pendingMessages);
      _pendingMessages.clear();
      for (final raw in pending) {
        unawaited(_handleRaw(session, raw));
      }
    } on Object catch (error) {
      if (_disposed) return;
      setState(() {
        _failure = PluginWebViewFailure(
          PluginWebViewFailureKind.badConfiguration,
          '插件页面通道启动失败：$error',
        );
      });
      await sandbox.closeAll();
    }
  }

  void _onMessage(String raw) {
    final session = _session;
    if (session == null) {
      if (_pendingMessages.length >= 64) _pendingMessages.removeAt(0);
      _pendingMessages.add(raw);
      return;
    }
    unawaited(_handleRaw(session, raw));
  }

  Future<void> _handleRaw(PluginSandboxSession session, String raw) async {
    try {
      await session.handleRaw(raw);
    } on Object {
      // A stopped session is expected during navigation; a live failure is
      // already reflected through the native failure channel.
    }
  }

  void _onFailure(PluginWebViewFailure failure) {
    if (_disposed || _failure != null) return;
    setState(() => _failure = failure);
    unawaited(_sandbox?.closeAll());
  }

  void _setTitle(String title) {
    if (!mounted || _disposed) return;
    setState(() => _title = title);
  }

  void _close() {
    if (!mounted || _disposed) return;
    final onClose = widget.onClose;
    if (onClose != null) {
      onClose();
    } else {
      Navigator.of(context).maybePop();
    }
  }

  void _toast(String message) {
    if (!mounted || _disposed) return;
    ScaffoldMessenger.maybeOf(context)
        ?.showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  void dispose() {
    _disposed = true;
    WidgetsBinding.instance.removeObserver(this);
    unawaited(_messages?.cancel());
    unawaited(_failures?.cancel());
    unawaited(_sandbox?.closeAll());
    _controller?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final failure = _failure;
    final body = failure != null
        ? StatusPanel(
            icon: Icons.error_outline,
            tone: StatusTone.error,
            title: '插件页面无法运行',
            titleKey: const Key('plugin-page-failure'),
            detail: failure.detail,
            action: OutlinedButton(
              key: const Key('plugin-page-failure-close'),
              onPressed: _close,
              child: const Text('关闭插件页'),
            ),
          )
        : Platform.isAndroid
        ? PluginWebViewAndroidView(
            launch: widget.target.launch,
            assetRootPath: widget.target.stagedRoot.path,
            onCreated: _attach,
          )
        : const StatusPanel(
            icon: Icons.devices_other_outlined,
            tone: StatusTone.offline,
            title: '当前平台暂不支持运行插件页面',
            titleKey: Key('plugin-page-unsupported'),
            detail: '插件页面需要 Android WebView 适配器；请在 Android 客户端中使用。',
          );
    if (widget.embedded) return body;
    final palette = JyPalette.of(context);
    return Scaffold(
      appBar: AppBar(
        title: Text(_title, maxLines: 1, overflow: TextOverflow.ellipsis),
        actions: [
          IconButton(
            key: const Key('plugin-page-close'),
            tooltip: '关闭插件页',
            onPressed: _close,
            icon: const Icon(Icons.close),
          ),
        ],
      ),
      // 宿主拥有外壳、来源标识、关闭/返回与安全区；插件只拥有任务内容。
      body: SafeArea(
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsetsDirectional.fromSTEB(
                JySpace.lg,
                JySpace.sm,
                JySpace.lg,
                JySpace.xs,
              ),
              child: Row(
                children: [
                  ExcludeSemantics(
                    child: Icon(
                      Icons.shield_outlined,
                      size: 16,
                      color: palette.text3,
                    ),
                  ),
                  const SizedBox(width: JySpace.xs),
                  Expanded(
                    child: Text(
                      '鲸言鲸语宿主 · 受限 WebView（仅加载已暂存包内页面）',
                      key: const Key('plugin-page-source'),
                      style: Theme.of(context).textTheme.bodySmall
                          ?.copyWith(color: palette.text3),
                    ),
                  ),
                ],
              ),
            ),
            Expanded(child: body),
          ],
        ),
      ),
    );
  }
}

class _SandboxChannel implements PluginSandboxChannel {
  _SandboxChannel(this.controller);

  final PluginWebViewController controller;

  @override
  Future<void> send(String message) => controller.send(message);

  @override
  Future<void> close() async {
    controller.dispose();
  }
}
