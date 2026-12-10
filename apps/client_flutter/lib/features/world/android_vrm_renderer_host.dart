import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';

/// Host side of the `jingyu/vrm_view` platform view.
///
/// The channel is `jingyu/vrm_view/<viewId>`. `attach` is the first call: it only tells the native
/// view that Dart has installed its handler, so held page events can be delivered. The page posts
/// `{"event":"ready"}` after its first frame and `{"event":"error","code":...}` on a failure.
final class AndroidVrmRendererHost {
  AndroidVrmRendererHost(this.viewId)
    : _channel = MethodChannel('jingyu/vrm_view/$viewId') {
    _channel.setMethodCallHandler(_onMethodCall);
  }

  static const viewType = 'jingyu/vrm_view';

  final int viewId;
  final MethodChannel _channel;
  final StreamController<Map<String, Object?>> _events =
      StreamController<Map<String, Object?>>.broadcast();
  bool _disposed = false;
  bool _gone = false;

  Stream<Map<String, Object?>> get events => _events.stream;

  bool get isGone => _gone;

  /// Marks the channel ready. Safe to call more than once.
  Future<void> attach() async {
    if (_disposed) return;
    try {
      await _channel.invokeMethod<void>('attach');
    } on Object {
      // The view may already be gone, or the platform has no VRM host (tests);
      // the stage reports it through its own timeout instead of crashing.
    }
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _channel.setMethodCallHandler(null);
    unawaited(_events.close());
  }

  Future<Object?> _onMethodCall(MethodCall call) async {
    if (_disposed) return null;
    switch (call.method) {
      case 'message':
        final raw = call.arguments;
        if (raw is! String) return null;
        try {
          final event = jsonDecode(raw);
          if (event is Map<String, Object?> && !_events.isClosed) {
            _events.add(event);
          }
        } on FormatException {
          // A page message that is not JSON is ignored; it is not a model failure.
        }
      case 'pageError':
        if (!_events.isClosed) {
          _events.add(<String, Object?>{
            'event': 'error',
            'code': 'page_error',
            'message': '${call.arguments}',
          });
        }
      case 'renderProcessGone':
        _gone = true;
        if (!_events.isClosed) {
          _events.add(<String, Object?>{
            'event': 'error',
            'code': 'render_process_gone',
            'message': 'the VRM renderer is gone',
          });
        }
      default:
        throw MissingPluginException('unknown method ${call.method}');
    }
    return null;
  }
}
