import 'package:jingyu_plugin_runtime/jingyu_plugin_runtime.dart';
import 'package:material_ui/material_ui.dart';

import '../../ui/ui.dart';
import 'plugin_controller.dart';

/// Bounded, display-only content from one canonical `MessageKind.card` row.
/// The legacy `cardType` key is intentional; unrelated cards such as the voice
/// summary's `type: call` never enter the plugin renderer.
class PluginMessageCardContent {
  const PluginMessageCardContent._({
    required this.messageId,
    required this.type,
    this.title,
    this.text,
  });

  final String messageId;
  final String type;
  final String? title;
  final String? text;

  static PluginMessageCardContent? fromBody(
    String messageId,
    Map<String, Object?> body,
  ) {
    if (messageId.isEmpty || body['recalled'] == true) return null;
    final type = body['cardType'];
    if (type is! String ||
        PluginSlotRegistry.messageCardType(
              '${PluginSlotRegistry.messageCardSlotPrefix}$type',
            ) !=
            type) {
      return null;
    }
    final rawTitle = body['title'];
    final rawText = body['text'];
    if (rawTitle != null && rawTitle is! String ||
        rawText != null && rawText is! String) {
      return null;
    }
    final title = rawTitle is String && rawTitle.trim().isNotEmpty
        ? rawTitle
        : null;
    final text = rawText is String && rawText.trim().isNotEmpty
        ? rawText
        : null;
    if (title != null && title.length > 160 ||
        text != null && text.length > 4096 ||
        title == null && text == null) {
      return null;
    }
    return PluginMessageCardContent._(
      messageId: messageId,
      type: type,
      title: title,
      text: text,
    );
  }
}

/// Host-owned, non-executable card renderer. A registration only selects the
/// card's label; message text is rendered directly by Flutter, never by JS.
class PluginMessageCardView extends StatelessWidget {
  const PluginMessageCardView({
    super.key,
    required this.controller,
    required this.content,
    required this.fallback,
  });

  final PluginController controller;
  final PluginMessageCardContent content;
  final Widget fallback;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: controller,
    builder: (context, _) {
      final slot = '${PluginSlotRegistry.messageCardSlotPrefix}${content.type}';
      final registrations = controller.slots.contributionsFor(slot);
      if (registrations.isEmpty) {
        return KeyedSubtree(
          key: Key('plugin-message-card-fallback-${content.messageId}'),
          child: fallback,
        );
      }
      final registration = registrations.single;
      final palette = JyPalette.of(context);
      final text = Theme.of(context).textTheme;
      final label =
          registration.title ??
          registration.props['label'] as String? ??
          registration.pluginId;
      return Semantics(
        key: Key('plugin-message-card-${content.messageId}'),
        container: true,
        label: '插件消息卡片：$label',
        child: Container(
          width: double.infinity,
          padding: const EdgeInsets.all(JySpace.md),
          decoration: BoxDecoration(
            color: palette.slab,
            border: Border.all(color: palette.outline),
            borderRadius: BorderRadius.circular(JyRadius.md),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  Icon(
                    Icons.extension_outlined,
                    size: 18,
                    color: palette.text2,
                  ),
                  const SizedBox(width: JySpace.sm),
                  Expanded(
                    child: Text(
                      label,
                      style: text.labelMedium?.copyWith(color: palette.text2),
                    ),
                  ),
                ],
              ),
              if (content.title != null) ...[
                const SizedBox(height: JySpace.sm),
                Text(
                  content.title!,
                  style: text.titleMedium?.copyWith(color: palette.text1),
                ),
              ],
              if (content.text != null) ...[
                const SizedBox(height: JySpace.xs),
                SelectableText(
                  content.text!,
                  style: text.bodyMedium?.copyWith(color: palette.text2),
                ),
              ],
            ],
          ),
        ),
      );
    },
  );
}
