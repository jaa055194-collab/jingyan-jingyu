import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'official_web_surface.dart';

/// View type registered by the Android host (`OfficialWebViewPlugin`).
const String officialWebViewType = 'jingyu/official_web_view';

/// Per-view method channel prefix: `jingyu/official_web_view_<id>`.
const String officialWebViewChannelPrefix = 'jingyu/official_web_view_';

/// JS bridge channels the native host forwards to Dart. The old
/// `JingyuOfficialWeb` name is intentionally absent: the trusted page posts
/// state/locate results/capabilities on `JingyuOfficialWebState`.
const Set<String> _bridgeChannels = <String>{
  'JingyuOfficialWebState',
  'DshAppOpen',
  'DshAppState',
};

/// Dart side of one Android official WebView (`jingyu/official_web_view_<id>`).
///
/// Maps native callbacks to [OfficialWebSurfaceEvent]s and forwards the
/// [OfficialWebSurface] calls to the platform view. Like the native layer it
/// never logs a URL, the launch token or page content. Platform failures never
/// crash the shell: a missing/gone platform view becomes a surface event (or,
/// for [handleSystemBack], the safe `unhandled` outcome). The one deliberate
/// exception is [clearStorage]: a native `PlatformException` is rethrown so
/// the controller does not load a new page on storage that could not be
/// cleared, and it returns whether a document-side clear is still needed.
class OfficialWebAndroidSurface implements OfficialWebSurface {
  OfficialWebAndroidSurface(int viewId, {BinaryMessenger? binaryMessenger})
    : _channel = MethodChannel(
        '$officialWebViewChannelPrefix$viewId',
        const StandardMethodCodec(),
        binaryMessenger,
      ) {
    _channel.setMethodCallHandler(_onCall);
  }

  final MethodChannel _channel;
  final StreamController<OfficialWebSurfaceEvent> _events =
      StreamController<OfficialWebSurfaceEvent>();
  bool _disposed = false;

  @override
  Stream<OfficialWebSurfaceEvent> get events => _events.stream;

  @override
  Future<void> load(Uri launchUri) async {
    if (_disposed) return;
    try {
      await _channel.invokeMethod<void>('load', launchUri.toString());
    } on PlatformException catch (error) {
      _onPlatformFailure(error);
    } on MissingPluginException {
      _emitPageFailed('unavailable', '官方界面平台视图不可用');
    }
  }

  @override
  Future<void> reload() async {
    if (_disposed) return;
    try {
      await _channel.invokeMethod<void>('reload');
    } on PlatformException catch (error) {
      _onPlatformFailure(error);
    } on MissingPluginException {
      _emitPageFailed('unavailable', '官方界面平台视图不可用');
    }
  }

  @override
  Future<void> evaluate(String javaScript) async {
    if (_disposed) return;
    try {
      await _channel.invokeMethod<void>('evaluate', javaScript);
    } on PlatformException catch (error) {
      if (error.code == 'renderer_gone') {
        _emit(const OfficialWebRendererGone(crashed: false));
      }
    } on MissingPluginException {
      // The native view is already gone; its lifecycle event was reported.
    }
  }

  @override
  Future<void> pause() => _invoke('pause');

  @override
  Future<void> resume() => _invoke('resume');

  /// Clears the official origin's storage in the native view.
  ///
  /// Returns `true` when a document-side clear is still needed
  /// (`needsDocumentClear`): this view loaded the official origin, but on
  /// API < 33 no same-origin document is available to clear the old
  /// `localStorage`/`sessionStorage` from inside the page (e.g. the renderer
  /// dropped the page). Returns `false` when the origin's storage was cleared
  /// per-origin (API 33+ `deleteOrigin`; API < 33 with a confirmed document JS
  /// clear), or when this is a brand-new WebView that never loaded the
  /// official origin and therefore holds no old document data of its own (an
  /// unconfirmed clear of a previous surface is tracked by the controller).
  ///
  /// A native `PlatformException` (e.g. `clear_storage_failed` when the
  /// origin's cookies or document storage could not be cleared) is
  /// deliberately rethrown: the controller must not load a new page on dirty
  /// storage and shows its readable failure page instead. A
  /// `MissingPluginException` is swallowed — the native view is already gone
  /// (non-Android or released), nothing could be cleared here, so `true`
  /// (document clear still needed) is reported and the following [load]
  /// reports the unavailable surface as an event.
  @override
  Future<bool> clearStorage() async {
    if (_disposed) return true;
    try {
      final result = await _channel.invokeMethod<Object?>('clearStorage');
      final map = _mapOf(result);
      // Fail safe: anything but an explicit `needsDocumentClear: false` means
      // the clear was not confirmed.
      return map?['needsDocumentClear'] != false;
    } on MissingPluginException {
      return true;
    }
  }

  @override
  Future<OfficialWebBackOutcome> handleSystemBack() async {
    if (_disposed) return OfficialWebBackOutcome.unhandled;
    try {
      final outcome = await _channel.invokeMethod<Object?>('handleSystemBack');
      return switch (outcome) {
        'imeHidden' => OfficialWebBackOutcome.imeHidden,
        'webLayerClosed' => OfficialWebBackOutcome.webLayerClosed,
        _ => OfficialWebBackOutcome.unhandled,
      };
    } on MissingPluginException {
      return OfficialWebBackOutcome.unhandled;
    } on PlatformException {
      return OfficialWebBackOutcome.unhandled;
    }
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _channel.setMethodCallHandler(null);
    try {
      await _channel.invokeMethod<void>('dispose');
    } on MissingPluginException {
      // The platform view was already released.
    } on PlatformException {
      // Best effort: the view is being removed either way.
    }
    // Do not await the close: dispose may be called from inside an event
    // handler, and the done event is only delivered after that handler returns.
    unawaited(_events.close());
  }

  Future<void> _invoke(String method) async {
    if (_disposed) return;
    try {
      await _channel.invokeMethod<void>(method);
    } on MissingPluginException {
      // The native view is already gone.
    } on PlatformException {
      // Best effort; lifecycle events report anything the controller must act on.
    }
  }

  void _onPlatformFailure(PlatformException error) {
    if (error.code == 'renderer_gone') {
      _emit(const OfficialWebRendererGone(crashed: false));
      return;
    }
    final message = error.message?.trim();
    _emitPageFailed(
      error.code.isEmpty ? 'platform_error' : error.code,
      message != null && message.isNotEmpty ? message : '官方界面加载失败',
    );
  }

  void _emitPageFailed(String code, String description) {
    _emit(OfficialWebPageFailed(code: code, description: description));
  }

  void _emit(OfficialWebSurfaceEvent event) {
    if (_disposed || _events.isClosed) return;
    _events.add(event);
  }

  Future<Object?> _onCall(MethodCall call) async {
    if (_disposed) return null;
    try {
      final arguments = call.arguments;
      switch (call.method) {
        case 'pageStarted':
          final uri = _uriOf(arguments);
          if (uri != null) _emit(OfficialWebPageStarted(uri));
        case 'pageFinished':
          final uri = _uriOf(arguments);
          if (uri != null) _emit(OfficialWebPageFinished(uri));
        case 'pageFailed':
          final map = _mapOf(arguments);
          final code = map?['code'];
          final description = map?['description'];
          _emit(
            OfficialWebPageFailed(
              code: code is String && code.trim().isNotEmpty
                  ? code.trim()
                  : 'load_failed',
              description:
                  description is String && description.trim().isNotEmpty
                  ? description.trim()
                  : '官方界面加载失败',
              uri: _uriOf(map?['url']),
            ),
          );
        case 'bridgeMessage':
          final map = _mapOf(arguments);
          final channel = map?['channel'];
          final raw = map?['raw'];
          if (channel is String &&
              _bridgeChannels.contains(channel) &&
              raw is String) {
            _emit(OfficialWebSurfaceBridgeMessage(channel, raw));
          }
        case 'rendererGone':
          final map = _mapOf(arguments);
          _emit(OfficialWebRendererGone(crashed: map?['crashed'] == true));
        case 'navigationBlocked':
          final target = arguments is String
              ? arguments
              : _mapOf(arguments)?['target'];
          if (target is String && target.trim().isNotEmpty) {
            _emit(OfficialWebNavigationBlocked(target.trim()));
          }
        default:
          // Unknown native callbacks are ignored; never throw to the host.
          break;
      }
    } catch (_) {
      // A malformed native callback must never take the shell down.
    }
    return null;
  }

  static Map<Object?, Object?>? _mapOf(Object? value) {
    if (value == null) return null;
    if (value is Map<Object?, Object?>) return value;
    if (value is Map) return value.cast<Object?, Object?>();
    return null;
  }

  static Uri? _uriOf(Object? value) {
    if (value is! String) return null;
    final text = value.trim();
    if (text.isEmpty) return null;
    return Uri.tryParse(text);
  }
}

/// The Android WebView that hosts the official DSH page.
///
/// [onSurfaceCreated] receives the [OfficialWebAndroidSurface] as soon as the
/// native view exists. The caller (the official shell) attaches it to the
/// controller and rebuilds this widget with a new key when the surface epoch
/// changes (new identity/generation); a plain return to 鲸言 keeps the same
/// widget alive so the page, drafts and scroll position survive.
///
/// On non-Android platforms (and on web) this widget renders a readable
/// placeholder instead of creating a platform view and never calls
/// [onSurfaceCreated]; it does not crash.
class OfficialWebAndroidView extends StatelessWidget {
  const OfficialWebAndroidView({super.key, required this.onSurfaceCreated});

  final ValueChanged<OfficialWebAndroidSurface> onSurfaceCreated;

  @override
  Widget build(BuildContext context) {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) {
      return const _UnsupportedOfficialWebView();
    }
    return AndroidView(
      viewType: officialWebViewType,
      gestureRecognizers: const <Factory<OneSequenceGestureRecognizer>>{
        Factory<OneSequenceGestureRecognizer>(EagerGestureRecognizer.new),
      },
      onPlatformViewCreated: (id) {
        onSurfaceCreated(OfficialWebAndroidSurface(id));
      },
    );
  }
}

class _UnsupportedOfficialWebView extends StatelessWidget {
  const _UnsupportedOfficialWebView();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return ColoredBox(
      color: theme.colorScheme.surface,
      child: Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(
            '官方界面仅支持 Android 设备',
            textAlign: TextAlign.center,
            style: theme.textTheme.bodyMedium?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ),
      ),
    );
  }
}
