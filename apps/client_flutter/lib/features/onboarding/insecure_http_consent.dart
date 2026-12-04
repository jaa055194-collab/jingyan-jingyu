import 'package:material_ui/material_ui.dart';

/// Explicit, informed consent before a selfhost build may use plaintext HTTP.
///
/// Cancelling (including the system back gesture) returns false and must not
/// start a connection or persist the preference.
Future<bool> confirmInsecureHttpRisk(BuildContext context) async {
  final scheme = Theme.of(context).colorScheme;
  final result = await showDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (dialogContext) => AlertDialog(
      icon: Icon(Icons.warning_amber_rounded, color: scheme.error),
      title: const Text('允许不安全 HTTP？'),
      content: const Text(
        'HTTP 不加密。密码、登录令牌、聊天消息和附件可能被同一网络或中间人读取、篡改。\n\n'
        '仅在你信任的自托管服务器和网络中临时使用；能使用 HTTPS 时请优先使用 HTTPS。',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(dialogContext, false),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const Key('confirm-insecure-http'),
          style: FilledButton.styleFrom(backgroundColor: scheme.error),
          onPressed: () => Navigator.pop(dialogContext, true),
          child: const Text('允许 HTTP'),
        ),
      ],
    ),
  );
  return result ?? false;
}
