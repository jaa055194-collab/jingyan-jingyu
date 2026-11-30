import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:jingyu_plugin_runtime/jingyu_plugin_runtime.dart';

/// Why the Android plugin page stopped working.
enum PluginWebViewFailureKind {
  loadFailed,
  crashed,
  unsupported,
  badConfiguration,
}

/// A failure reported by the Android plugin page host.
class PluginWebViewFailure {
  const PluginWebViewFailure(this.kind, this.detail);

  final PluginWebViewFailureKind kind;
  final String detail;

  @override
  String toString() => 'PluginWebViewFailure(${kind.name}: $detail)';
}

/// Drives one Android plugin page over `jingyu/plugin_view_<id>`.
class PluginWebViewController {
  PluginWebViewController(int viewId, {BinaryMessenger? binaryMessenger})
    : _channel = MethodChannel(
        'jingyu/plugin_view_$viewId',
        const StandardMethodCodec(),
        binaryMessenger,
      ) {
    _channel.setMethodCallHandler(_onCall);
  }

  final MethodChannel _channel;
  final _messages = StreamController<String>();
  final _failures = StreamController<PluginWebViewFailure>();
  bool _started = false;
  bool _disposed = false;

  /// JSON-RPC messages posted by the plugin page, in order.
  Stream<String> get messages => _messages.stream;

  /// Native failures. Single-subscription, like [messages].
  Stream<PluginWebViewFailure> get failures => _failures.stream;

  /// Loads the private plugin page. Only the first call acts.
  Future<void> start() async {
    if (_started || _disposed) return;
    _started = true;
    try {
      await _channel.invokeMethod<void>('start');
    } on PlatformException catch (error) {
      _fail(_kindOf(error.code), error.message ?? error.code);
    } on MissingPluginException catch (error) {
      _fail(
        PluginWebViewFailureKind.loadFailed,
        error.message ?? '插件页面适配器不可用',
      );
    }
  }

  /// Sends one JSON-RPC payload to the page; held by the native host until it
  /// posts its first bridge message.
  Future<void> send(String message) => _invoke('send', message);

  Future<void> pause() => _invoke('pause');

  Future<void> resume() => _invoke('resume');

  /// Stops listening. Flutter disposes the platform view with the widget.
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _channel.setMethodCallHandler(null);
    unawaited(_messages.close());
    unawaited(_failures.close());
  }

  Future<void> _invoke(String method, [Object? arguments]) async {
    if (_disposed) return;
    try {
      await _channel.invokeMethod<void>(method, arguments);
    } on MissingPluginException {
      // The view is gone; its failure has already been reported when it had one.
    }
  }

  Future<Object?> _onCall(MethodCall call) async {
    if (_disposed) return null;
    if (call.method == 'message') {
      final data = call.arguments;
      if (data is String) _messages.add(data);
      return null;
    }
    if (call.method == 'failure') {
      final arguments = call.arguments;
      if (arguments is Map) {
        _fail(_kindOf(arguments['kind']), '${arguments['detail'] ?? ''}');
      }
      return null;
    }
    throw MissingPluginException('${call.method} 不是插件页面调用');
  }

  static PluginWebViewFailureKind _kindOf(Object? code) => switch (code) {
    'crashed' => PluginWebViewFailureKind.crashed,
    'unsupported' => PluginWebViewFailureKind.unsupported,
    'bad_config' => PluginWebViewFailureKind.badConfiguration,
    _ => PluginWebViewFailureKind.loadFailed,
  };

  void _fail(PluginWebViewFailureKind kind, String detail) {
    if (!_disposed) _failures.add(PluginWebViewFailure(kind, detail));
  }
}

/// The Android WebView that loads one plugin's private page.
///
/// [onCreated] receives the controller as soon as the native view exists;
/// the page starts loading before it returns, so subscribe there.
class PluginWebViewAndroidView extends StatelessWidget {
  const PluginWebViewAndroidView({
    super.key,
    required this.launch,
    required this.assetRootPath,
    required this.onCreated,
  });

  final PluginWebLaunch launch;
  final String assetRootPath;
  final ValueChanged<PluginWebViewController> onCreated;

  @override
  Widget build(BuildContext context) {
    return AndroidView(
      viewType: pluginWebViewType,
      creationParams: launch.platformViewParams(assetRootPath: assetRootPath),
      creationParamsCodec: const StandardMessageCodec(),
      gestureRecognizers: const <Factory<OneSequenceGestureRecognizer>>{
        Factory<OneSequenceGestureRecognizer>(EagerGestureRecognizer.new),
      },
      onPlatformViewCreated: (id) {
        final controller = PluginWebViewController(id);
        onCreated(controller);
        unawaited(controller.start());
      },
    );
  }
}