import 'package:material_ui/material_ui.dart';

import '../../net/image_generation_api.dart';

final class ImageGenerationWorkbenchRequest {
  const ImageGenerationWorkbenchRequest({
    required this.prompt,
    this.negativePrompt,
    this.style,
    required this.aspectRatio,
    this.seed,
  });

  final String prompt;
  final String? negativePrompt;
  final String? style;
  final String aspectRatio;
  final int? seed;
}

/// A compact Android task surface: the prompt is primary, while less frequent
/// controls stay in one advanced group. The workbench never retries a paid
/// request itself; [onGenerate] owns the one-shot host call and delivery.
Future<void> showImageGenerationWorkbench(
  BuildContext context, {
  required Future<void> Function(ImageGenerationWorkbenchRequest request)
  onGenerate,
  VoidCallback? onOpenModelAccess,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    builder: (context) => _ImageGenerationWorkbench(
      onGenerate: onGenerate,
      onOpenModelAccess: onOpenModelAccess,
    ),
  );
}

/// Whether a workbench error is a model/binding configuration dead-end (rather
/// than prompt validation, content policy, quota or an unconfirmed result). Only
/// these errors get the optional "go configure" action; the rest keep their
/// honest text so the action never points at the wrong remedy.
bool isImageConfigDeadEnd(String message) => const {
  '画图工具未绑定或已关闭',
  '画图工具未绑定、已关闭或授权已撤回',
  '画图工具暂不可用',
  '生图模型暂不可用；不会自动重复请求。',
}.contains(message);

class _ImageGenerationWorkbench extends StatefulWidget {
  const _ImageGenerationWorkbench({
    required this.onGenerate,
    this.onOpenModelAccess,
  });

  final Future<void> Function(ImageGenerationWorkbenchRequest request)
  onGenerate;

  /// P1 dead-end repair: optional action to open model/budget configuration when
  /// a generation fails because the image tool is unbound or the model is
  /// unavailable. Null keeps the honest text-only error.
  final VoidCallback? onOpenModelAccess;

  @override
  State<_ImageGenerationWorkbench> createState() =>
      _ImageGenerationWorkbenchState();
}

class _ImageGenerationWorkbenchState extends State<_ImageGenerationWorkbench> {
  final _prompt = TextEditingController();
  final _negativePrompt = TextEditingController();
  final _style = TextEditingController();
  final _seed = TextEditingController();
  String _aspectRatio = '1:1';
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _prompt.dispose();
    _negativePrompt.dispose();
    _style.dispose();
    _seed.dispose();
    super.dispose();
  }

  String? _optional(TextEditingController controller, int maximum) {
    final value = controller.text.trim();
    if (value.isEmpty) return null;
    if (value.length > maximum) {
      throw const FormatException('可选文本超出长度限制。');
    }
    return value;
  }

  Future<void> _generate() async {
    if (_busy) return;
    final prompt = _prompt.text.trim();
    if (prompt.isEmpty || prompt.length > ImageGenerationApi.maxPromptLength) {
      setState(() => _error = '请输入 1–4000 字的提示词。');
      return;
    }
    int? seed;
    try {
      final rawSeed = _seed.text.trim();
      if (rawSeed.isNotEmpty) {
        seed = int.tryParse(rawSeed);
        if (seed == null || seed < 0 || seed > ImageGenerationApi.maxSeed) {
          throw const FormatException('种子需为 0–2147483647 的整数。');
        }
      }
      final request = ImageGenerationWorkbenchRequest(
        prompt: prompt,
        negativePrompt: _optional(
          _negativePrompt,
          ImageGenerationApi.maxOptionalTextLength,
        ),
        style: _optional(_style, ImageGenerationApi.maxStyleLength),
        aspectRatio: _aspectRatio,
        seed: seed,
      );
      setState(() {
        _busy = true;
        _error = null;
      });
      await widget.onGenerate(request);
      if (mounted) Navigator.of(context).pop();
    } on FormatException catch (error) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = error.message;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = '生成结果未确认；不会自动重复请求。';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: EdgeInsets.fromLTRB(
        24,
        0,
        24,
        24 + MediaQuery.viewInsetsOf(context).bottom,
      ),
      child: SingleChildScrollView(
        key: const Key('image-generation-workbench'),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Icon(Icons.brush_outlined, color: theme.colorScheme.primary),
                const SizedBox(width: 8),
                Expanded(
                  child: Text('生图工作台', style: theme.textTheme.titleLarge),
                ),
                IconButton(
                  tooltip: '关闭',
                  onPressed: _busy ? null : () => Navigator.of(context).pop(),
                  icon: const Icon(Icons.close),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Text(
              '描述想生成的画面。生成结果会标注“生成”，不会当作事实照片。',
              style: theme.textTheme.bodyMedium,
            ),
            const SizedBox(height: 16),
            TextField(
              key: const Key('image-prompt'),
              controller: _prompt,
              enabled: !_busy,
              autofocus: true,
              minLines: 3,
              maxLines: 6,
              maxLength: ImageGenerationApi.maxPromptLength,
              decoration: const InputDecoration(
                labelText: '提示词',
                alignLabelWithHint: true,
                hintText: '例如：一座漂浮在海上的玻璃图书馆，清晨，柔和光线',
              ),
            ),
            ExpansionTile(
              key: const Key('image-advanced'),
              tilePadding: EdgeInsets.zero,
              title: const Text('高级选项'),
              subtitle: const Text('反向提示词、风格、比例与种子'),
              children: [
                TextField(
                  key: const Key('image-negative-prompt'),
                  controller: _negativePrompt,
                  enabled: !_busy,
                  minLines: 2,
                  maxLines: 4,
                  decoration: const InputDecoration(
                    labelText: '反向提示词（可选）',
                    alignLabelWithHint: true,
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  key: const Key('image-style'),
                  controller: _style,
                  enabled: !_busy,
                  maxLength: ImageGenerationApi.maxStyleLength,
                  decoration: const InputDecoration(labelText: '风格（可选）'),
                ),
                const SizedBox(height: 8),
                Text('画面比例', style: theme.textTheme.labelLarge),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (final ratio in const [
                      '1:1',
                      '16:9',
                      '9:16',
                      '4:3',
                      '3:4',
                    ])
                      ChoiceChip(
                        key: Key('image-ratio-$ratio'),
                        label: Text(ratio),
                        selected: _aspectRatio == ratio,
                        onSelected: _busy
                            ? null
                            : (_) => setState(() => _aspectRatio = ratio),
                      ),
                  ],
                ),
                const SizedBox(height: 16),
                TextField(
                  key: const Key('image-seed'),
                  controller: _seed,
                  enabled: !_busy,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(
                    labelText: '种子（可选）',
                    hintText: '留空由模型处理',
                  ),
                ),
              ],
            ),
            if (_error != null)
              Semantics(
                liveRegion: true,
                child: Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(
                    _error!,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: theme.colorScheme.error,
                    ),
                  ),
                ),
              ),
            if (_error != null &&
                widget.onOpenModelAccess != null &&
                isImageConfigDeadEnd(_error!))
              Align(
                alignment: AlignmentDirectional.centerStart,
                child: TextButton(
                  key: const Key('image-open-model-access'),
                  onPressed: widget.onOpenModelAccess,
                  child: const Text('去配置生图模型'),
                ),
              ),
            const SizedBox(height: 16),
            FilledButton.icon(
              key: const Key('image-generate'),
              onPressed: _busy ? null : _generate,
              icon: _busy
                  ? const SizedBox.square(
                      dimension: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.auto_awesome_outlined),
              label: Text(_busy ? '正在生成并发送…' : '生成并发送'),
              style: FilledButton.styleFrom(
                minimumSize: const Size.fromHeight(48),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
