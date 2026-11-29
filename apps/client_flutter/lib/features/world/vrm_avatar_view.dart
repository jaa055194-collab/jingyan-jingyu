import 'package:material_ui/material_ui.dart';

/// The default-VRM fallback surface. It is created only after the Live2D
/// avatar reports a real failure; the Android view serves only the bundled
/// synthetic VRM asset and never plays audio.
class VrmAvatarView extends StatelessWidget {
  const VrmAvatarView({super.key});

  static const String viewType = 'jingyu/vrm_view';

  @override
  Widget build(BuildContext context) => const AndroidView(
    viewType: viewType,
    key: Key('live2d-avatar-vrm-view'),
  );
}
