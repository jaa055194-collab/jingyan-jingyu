import 'dart:async';
import 'dart:ui' show PlatformDispatcher;

import 'package:material_ui/material_ui.dart';

import 'app/runtime.dart';
import 'app/shell_app.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  final runtime = ClientRuntime();
  final diagnostics = runtime.enableDiagnostics();
  if (diagnostics != null) {
    final previous = FlutterError.onError;
    FlutterError.onError = (details) {
      diagnostics.flutterFailure(details.stack, framework: true);
      previous?.call(details);
    };
    final dispatcher = PlatformDispatcher.instance;
    final previousAsync = dispatcher.onError;
    dispatcher.onError = (error, stack) {
      diagnostics.flutterFailure(stack, framework: false);
      return previousAsync?.call(error, stack) ?? false;
    };
  }
  // The first-launch film is turned on here, at the real entry point only.
  runApp(WhaleChatApp(model: runtime, showSplashFilm: true));
  unawaited(runtime.initialize());
}
