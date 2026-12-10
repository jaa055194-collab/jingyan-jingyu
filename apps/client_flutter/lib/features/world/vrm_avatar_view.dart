import 'package:flutter/services.dart' show StandardMessageCodec;
import 'package:material_ui/material_ui.dart';

/// The VRM surface: a local WebView showing either the bundled synthetic
/// default (when [modelPath] is null) or exactly one stored model file.
///
/// [onPlatformViewCreated] receives the view id, so the caller can attach an
/// [AndroidVrmRendererHost] and wait for the page's first frame.
class VrmAvatarView extends StatelessWidget {
  const VrmAvatarView({
    super.key,
    this.modelPath,
    this.onPlatformViewCreated,
  });

  static const String viewType = 'jingyu/vrm_view';

  /// Absolute path of `<noBackupFilesDir>/vrm/models/<id>/model.vrm`, or null
  /// for the bundled default VRM.
  final String? modelPath;

  final ValueChanged<int>? onPlatformViewCreated;

  @override
  Widget build(BuildContext context) => AndroidView(
    viewType: viewType,
    key: Key(
      modelPath == null ? 'live2d-avatar-vrm-view' : 'vrm-avatar-view-$modelPath',
    ),
    creationParams: <String, Object?>{'modelPath': modelPath},
    creationParamsCodec: const StandardMessageCodec(),
    onPlatformViewCreated: onPlatformViewCreated,
  );
}
