import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../ui/ui.dart';
import '../ai_config/ai_config_problem_line.dart';
import 'android_local_model_controller.dart';

/// Android-owned llama.cpp runtime and GGUF lifecycle. This is deliberately
/// separate from the host's legacy loopback OpenAI-compatible registration.
class AndroidLocalModelScreen extends StatefulWidget {
  const AndroidLocalModelScreen({super.key, required this.controller});

  final AndroidLocalModelPort controller;

  @override
  State<AndroidLocalModelScreen> createState() =>
      _AndroidLocalModelScreenState();
}

class _AndroidLocalModelScreenState extends State<AndroidLocalModelScreen> {
  bool _confirmDownload = false;
  bool _confirmRemove = false;

  AndroidLocalModelPort get controller => widget.controller;

  @override
  void initState() {
    super.initState();
    controller.addListener(_changed);
    unawaited(controller.initialize());
  }

  @override
  void didUpdateWidget(covariant AndroidLocalModelScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller == controller) return;
    oldWidget.controller.removeListener(_changed);
    controller.addListener(_changed);
    unawaited(controller.initialize());
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    controller.removeListener(_changed);
    super.dispose();
  }

  Future<void> _download() async {
    setState(() => _confirmDownload = false);
    await controller.download();
  }

  Future<void> _remove() async {
    setState(() => _confirmRemove = false);
    await controller.remove();
  }

  Future<void> _showLicenses() async {
    final bundle = DefaultAssetBundle.of(context);
    try {
      final runtime = await bundle.loadString(
        'assets/licenses/llama_runtime.txt',
      );
      final model = await bundle.loadString('assets/licenses/qwen2.5.txt');
      if (!mounted) return;
      await showDialog<void>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('许可与来源'),
          content: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('运行时：jingyu_llama_android / llama.cpp b8201'),
                const SizedBox(height: JySpace.xs),
                Text(runtime),
                const Divider(height: JySpace.xxl),
                const Text(
                  '按需下载的模型：Qwen2.5 0.5B Instruct GGUF\n'
                  '模型与权重不随 APK 预装；模型许可独立于运行时。',
                ),
                const SizedBox(height: JySpace.xs),
                Text(model),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('关闭'),
            ),
          ],
        ),
      );
    } on Object {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('无法读取内置许可文件，请重新安装完整应用。')));
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final local = controller.backend == DeviceLocalBackend.local;
    final progress = controller.downloadProgress;
    final canAct = controller.supported && !controller.busy;
    return Scaffold(
      appBar: AppBar(title: const Text('手机本机模型')),
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(JySpace.lg),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('无需另装兼容服务', style: theme.textTheme.titleLarge),
              const SizedBox(height: JySpace.xs),
              const Text(
                'llama.cpp 运行时随 Android 应用内置。模型权重按需下载到应用私有目录，'
                '不启动 HTTP 服务，也不需要为本机推理填写 API 密钥。',
              ),
              const SizedBox(height: JySpace.lg),
              JySlab(
                key: const Key('device-local-status'),
                tone: JyTone.raised,
                padding: const EdgeInsets.all(JySpace.md),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(
                      local ? Icons.phone_android : Icons.cloud_outlined,
                      color: theme.colorScheme.primary,
                    ),
                    const SizedBox(width: JySpace.sm),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            local ? '当前：本机模型' : '当前：远程 API',
                            key: const Key('device-local-backend'),
                            style: theme.textTheme.titleMedium,
                          ),
                          const SizedBox(height: 4),
                          Text(
                            !controller.supported
                                ? '当前构建只支持 Android ARM64，未开始下载。'
                                : local && controller.runtimeLoaded
                                ? '已加载并通过本机试运行。'
                                : local && !controller.installed
                                ? '本机已选择，但权重缺失或校验失败；私聊不会发送。'
                                : local
                                ? '已选择本机；首次回复时重新加载。'
                                : controller.installed
                                ? '权重已下载，等待试运行后切换。'
                                : '尚未下载模型权重。',
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              if (!controller.initialized && controller.busy) ...[
                const SizedBox(height: JySpace.md),
                const JyBusyIndicator(label: '正在核对本机模型状态'),
              ],
              if (controller.error case final error?) ...[
                const SizedBox(height: JySpace.sm),
                AiConfigNoticeLine(
                  error,
                  textKey: const Key('device-local-error'),
                  problem: true,
                ),
              ],
              if (controller.notice case final notice?) ...[
                const SizedBox(height: JySpace.sm),
                AiConfigNoticeLine(
                  notice,
                  textKey: const Key('device-local-notice'),
                  problem: false,
                ),
              ],
              if (progress != null) ...[
                const SizedBox(height: JySpace.lg),
                Text(
                  '正在下载并计算 SHA-256 · ${(progress * 100).clamp(0, 100).toStringAsFixed(0)}%',
                  style: theme.textTheme.titleSmall,
                ),
                const SizedBox(height: JySpace.xs),
                LinearProgressIndicator(value: progress),
                const SizedBox(height: JySpace.xs),
                Text('已接收 ${controller.downloadedBytes} 字节；旧模型仍保持可用。'),
                Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: TextButton.icon(
                    key: const Key('device-local-cancel-download'),
                    onPressed: controller.cancelDownload,
                    icon: const Icon(Icons.close),
                    label: const Text('取消下载'),
                  ),
                ),
              ],
              const Divider(height: JySpace.xxl),
              Text(
                controller.spec.displayName,
                style: theme.textTheme.titleMedium,
              ),
              const SizedBox(height: JySpace.xs),
              Text(
                'Q4_K_M · ${_mib(controller.spec.sizeBytes)} MiB · '
                '上下文 ${controller.spec.contextSize} · Apache-2.0',
              ),
              const SizedBox(height: 4),
              const Text('固定模型版本、精确字节数和 SHA-256；下载完成后才会替换旧文件。'),
              const SizedBox(height: JySpace.md),
              if (!controller.installed || !local)
                if (!controller.installed)
                  FilledButton.icon(
                    key: const Key('device-local-download'),
                    onPressed: canAct
                        ? () => setState(() {
                            _confirmDownload = true;
                            _confirmRemove = false;
                          })
                        : null,
                    icon: const Icon(Icons.download),
                    label: const Text('下载模型'),
                  )
                else
                  OutlinedButton.icon(
                    key: const Key('device-local-download'),
                    onPressed: canAct
                        ? () => setState(() {
                            _confirmDownload = true;
                            _confirmRemove = false;
                          })
                        : null,
                    icon: const Icon(Icons.refresh),
                    label: const Text('重新下载并替换权重'),
                  ),
              if (_confirmDownload && canAct) ...[
                const SizedBox(height: JySpace.sm),
                Text(
                  '确认下载 ${controller.spec.displayName}？需要 '
                  '${_mib(controller.spec.sizeBytes)} MiB，并额外预留 128 MiB。'
                  '中断或校验失败不会替换旧模型。',
                  key: const Key('device-local-download-title'),
                ),
                const SizedBox(height: JySpace.sm),
                Wrap(
                  spacing: JySpace.sm,
                  children: [
                    TextButton(
                      onPressed: () => setState(() => _confirmDownload = false),
                      child: const Text('取消'),
                    ),
                    FilledButton(
                      key: const Key('device-local-download-confirm'),
                      onPressed: _download,
                      child: const Text('确认下载'),
                    ),
                  ],
                ),
              ],
              if (controller.installed && !local) ...[
                const SizedBox(height: JySpace.sm),
                FilledButton.icon(
                  key: const Key('device-local-activate'),
                  onPressed: canAct ? controller.activate : null,
                  icon: const Icon(Icons.play_arrow),
                  label: const Text('加载、试运行并切换到本机'),
                ),
              ],
              if (local) ...[
                const SizedBox(height: JySpace.sm),
                FilledButton.icon(
                  key: const Key('device-local-deactivate'),
                  onPressed: controller.busy ? null : controller.deactivate,
                  icon: const Icon(Icons.cloud_outlined),
                  label: const Text('切回远程 API'),
                ),
              ],
              if (controller.installed) ...[
                const SizedBox(height: JySpace.md),
                TextButton.icon(
                  key: const Key('device-local-remove'),
                  onPressed: controller.busy
                      ? null
                      : () => setState(() {
                          _confirmRemove = true;
                          _confirmDownload = false;
                        }),
                  icon: Icon(
                    Icons.delete_outline,
                    color: theme.colorScheme.error,
                  ),
                  label: Text(
                    '卸载本机权重',
                    style: TextStyle(color: theme.colorScheme.error),
                  ),
                ),
              ],
              if (_confirmRemove && !controller.busy) ...[
                const SizedBox(height: JySpace.xs),
                const Text(
                  '确认卸载？会先切回远程 API、停止并释放本机模型，再删除权重。'
                  '不会删除远程 API 配置。',
                  key: Key('device-local-remove-title'),
                ),
                const SizedBox(height: JySpace.sm),
                Wrap(
                  spacing: JySpace.sm,
                  children: [
                    TextButton(
                      onPressed: () => setState(() => _confirmRemove = false),
                      child: const Text('保留模型'),
                    ),
                    FilledButton(
                      key: const Key('device-local-remove-confirm'),
                      style: FilledButton.styleFrom(
                        backgroundColor: theme.colorScheme.error,
                        foregroundColor: theme.colorScheme.onError,
                      ),
                      onPressed: _remove,
                      child: const Text('确认卸载'),
                    ),
                  ],
                ),
              ],
              const Divider(height: JySpace.xxl),
              Text('作用范围', style: theme.textTheme.titleSmall),
              const SizedBox(height: JySpace.xs),
              const Text(
                '这里的选择只用于 Android 本人 AI 私聊；宿主“本机小模型”里的外部兼容服务设置不变。'
                '本机加载或生成失败会明确报错，不会静默把同一条消息发送到云端。',
              ),
              const SizedBox(height: JySpace.xs),
              const Text(
                '当前版本仍需已有远程 endpoint / model / key 配置才能进入私聊模型调用；'
                '零远程配置的首次本机私聊尚未接通，请先不要仅为此下载大模型。',
                key: Key('device-local-first-chat-limit'),
              ),
              const SizedBox(height: JySpace.sm),
              TextButton.icon(
                key: const Key('device-local-licenses'),
                onPressed: _showLicenses,
                icon: const Icon(Icons.description_outlined),
                label: const Text('许可与来源'),
              ),
            ],
          ),
        ),
      ),
    );
  }

  static int _mib(int bytes) => (bytes / (1024 * 1024)).round();
}
