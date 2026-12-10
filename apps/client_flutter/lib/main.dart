import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'app/runtime.dart';
import 'app/shell_app.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  final runtime = ClientRuntime();
  // The first-launch film is turned on here, at the real entry point only.
  runApp(WhaleChatApp(model: runtime, showSplashFilm: true));
  unawaited(runtime.initialize());
}
