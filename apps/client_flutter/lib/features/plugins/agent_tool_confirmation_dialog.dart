import 'package:material_ui/material_ui.dart';

/// Asks for one exact tool invocation. Arguments and results deliberately never
/// cross this UI boundary, so sensitive model-supplied payloads are not shown.
Future<bool> showAgentToolConfirmation(
  BuildContext context,
  String toolName,
) async =>
    await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (_) => AgentToolConfirmationDialog(toolName: toolName),
    ) ??
    false;

final class AgentToolConfirmationDialog extends StatelessWidget {
  const AgentToolConfirmationDialog({super.key, required this.toolName});

  final String toolName;

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('允许调用工具？'),
    content: Text('模型请求调用「$toolName」。授权仅本次有效，不会开放其他工具。'),
    actions: <Widget>[
      TextButton(
        key: const Key('agent-tool-confirm-deny'),
        onPressed: () => Navigator.of(context).pop(false),
        child: const Text('拒绝'),
      ),
      FilledButton(
        key: const Key('agent-tool-confirm-allow'),
        onPressed: () => Navigator.of(context).pop(true),
        child: const Text('允许一次'),
      ),
    ],
  );
}
