import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../../ui/ui.dart';

/// Warns when the current host session uses plaintext HTTP across the network.
/// Loopback HTTP and HTTPS do not show a warning.
class ConnectionSecurityNotice extends StatelessWidget {
  const ConnectionSecurityNotice({super.key, required this.host});

  final Uri? host;

  bool get _isPlaintextRemote {
    final uri = host;
    if (uri == null || uri.scheme != 'http') return false;
    if (uri.host.toLowerCase() == 'localhost') return false;
    return !(InternetAddress.tryParse(uri.host)?.isLoopback ?? false);
  }

  @override
  Widget build(BuildContext context) {
    if (!_isPlaintextRemote) return const SizedBox.shrink();
    final palette = JyPalette.of(context);
    return Padding(
      key: const Key('http-connection-warning'),
      padding: const EdgeInsets.symmetric(
        horizontal: JySpace.lg,
        vertical: JySpace.sm,
      ),
      child: Text(
        '当前宿主连接使用 HTTP 明文。密码、令牌、消息和附件可能被同一网络读取或篡改；能使用 HTTPS 时请优先使用 HTTPS。',
        style: Theme.of(context).textTheme.bodySmall
            ?.copyWith(color: palette.warning),
      ),
    );
  }
}
