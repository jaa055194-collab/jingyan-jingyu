// Public constructor names map to lazily assigned private resources.
// ignore_for_file: prefer_initializing_formals

import 'dart:async';
import 'dart:ffi' show Abi;
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../../platform/native_platform.dart';
import 'android_local_model_engine.dart';
import 'local_model_catalog.dart';
import 'local_model_http.dart';
import 'local_model_weights.dart';

typedef LocalModelResources = ({
  GgufWeightStore store,
  LlamaLocalModelEngine engine,
});

/// Device-local private-chat seam used by the existing Android model adapter.
/// A null result means local routing is off; an exception must never trigger a
/// silent cloud retry by the caller.
abstract interface class DeviceLocalChatBackend {
  bool get isSelected => false;

  Future<void> ensureReady();

  Future<String?> replyIfLocal({
    required String persona,
    required String text,
    required List<({String user, String assistant})> history,
  });

  Future<void> cancelLocalReply();
}

DeviceLocalChatBackend defaultDeviceLocalBackend() => Platform.isAndroid
    ? AndroidLocalModelController.shared
    : const DisabledDeviceLocalChatBackend();

final class LocalModelChatUnavailable implements Exception {
  const LocalModelChatUnavailable();
}

/// Non-Android platforms and tests without an injected device runtime retain
/// the existing remote behavior. The Android controller replaces this default.
final class DisabledDeviceLocalChatBackend implements DeviceLocalChatBackend {
  const DisabledDeviceLocalChatBackend();

  @override
  bool get isSelected => false;

  @override
  Future<void> ensureReady() async {}

  @override
  Future<String?> replyIfLocal({
    required String persona,
    required String text,
    required List<({String user, String assistant})> history,
  }) async => null;

  @override
  Future<void> cancelLocalReply() async {}
}

enum DeviceLocalBackend { remote, local }

/// UI-facing contract; production state is backed by the real store and engine.
abstract class AndroidLocalModelPort extends ChangeNotifier {
  LocalModelSpec get spec;
  bool get initialized;
  bool get supported;
  bool get busy;
  bool get installed;
  bool get runtimeLoaded;
  bool get isGenerating;
  DeviceLocalBackend get backend;
  double? get downloadProgress;
  int get downloadedBytes;
  String? get notice;
  String? get error;

  Future<void> initialize();
  Future<void> download();
  Future<void> activate();
  Future<void> deactivate();
  Future<void> remove();
  void cancelDownload();
}

final class AndroidLocalModelController extends AndroidLocalModelPort
    implements DeviceLocalChatBackend {
  AndroidLocalModelController({
    required GgufWeightStore store,
    required LlamaLocalModelEngine engine,
    LocalModelSpec? spec,
    bool? supported,
  }) : _supported = supported ?? _detectRuntimeSupport(),
       _store = store,
       _engine = engine,
       _resourcesReady = true,
       _resources = null,
       spec = spec ?? localModelCatalog.single;

  AndroidLocalModelController.deferred({
    required Future<LocalModelResources> Function() resources,
    LocalModelSpec? spec,
    bool? supported,
  }) : _supported = supported ?? _detectRuntimeSupport(),
       _resources = resources,
       _resourcesReady = false,
       spec = spec ?? localModelCatalog.single;

  static final shared = AndroidLocalModelController.deferred(
    resources: _productionResources,
  );

  late final GgufWeightStore _store;
  late final LlamaLocalModelEngine _engine;
  final Future<LocalModelResources> Function()? _resources;
  final bool _supported;
  bool _resourcesReady;

  @override
  final LocalModelSpec spec;

  WeightState? _state;
  LocalDownloadToken? _downloadToken;
  bool _initialized = false;
  bool _busy = false;
  double? _downloadProgress;
  int _downloadedBytes = 0;
  String? _notice;
  String? _error;

  @override
  bool get initialized => _initialized;
  @override
  bool get supported => _supported;
  @override
  bool get busy => _busy;
  @override
  bool get installed => _state?.installed ?? false;
  @override
  bool get runtimeLoaded => _resourcesReady && _engine.isLoaded;
  @override
  bool get isGenerating => _resourcesReady && _engine.isGenerating;
  @override
  DeviceLocalBackend get backend => _state?.selected == true
      ? DeviceLocalBackend.local
      : DeviceLocalBackend.remote;
  @override
  bool get isSelected => backend == DeviceLocalBackend.local;
  @override
  double? get downloadProgress => _downloadProgress;
  @override
  int get downloadedBytes => _downloadedBytes;
  @override
  String? get notice => _notice;
  @override
  String? get error => _error;

  bool _begin() {
    if (_busy) return false;
    _busy = true;
    _notice = null;
    _error = null;
    notifyListeners();
    return true;
  }

  void _end() {
    _busy = false;
    notifyListeners();
  }

  Future<void> _ensureResources() async {
    if (_resourcesReady) return;
    final resources = await _resources!();
    _store = resources.store;
    _engine = resources.engine;
    _resourcesReady = true;
  }

  static Future<LocalModelResources> _productionResources() async {
    final platform = NativePlatform();
    final root = await platform.localModelDirectory();
    await root.create(recursive: true);
    return (
      store: GgufWeightStore(
        root: root,
        fetch: streamCatalogModel,
        freeSpace: platform.localModelFreeSpace,
      ),
      engine: LlamaLocalModelEngine(root: root),
    );
  }

  Future<void> _refresh() async {
    _state = await _store.state(spec);
  }

  @override
  Future<void> initialize() async {
    if (_initialized && _state != null) return;
    if (!_begin()) return;
    try {
      await _ensureResources();
      await _store.reconcile();
      await _refresh();
      _initialized = true;
    } on Object catch (error) {
      _error = _messageFor(error, action: '读取');
    } finally {
      _end();
    }
  }

  @override
  Future<void> download() async {
    await initialize();
    if (!_supported) {
      _error = '当前设备不是受支持的 Android ARM64；未开始下载。';
      notifyListeners();
      return;
    }
    if (!_initialized || !_begin()) return;
    final token = LocalDownloadToken();
    _downloadToken = token;
    _downloadedBytes = 0;
    _downloadProgress = 0;
    try {
      await _store.install(
        spec,
        token: token,
        progress: (received, total) {
          _downloadedBytes = received;
          _downloadProgress = total == 0 ? null : received / total;
          notifyListeners();
        },
      );
      await _refresh();
      _downloadProgress = null;
      _notice = '模型已下载并校验；试运行通过后才会切换。';
    } on Object catch (error) {
      _error = _messageFor(error, action: '下载');
      await _refreshSafely();
    } finally {
      _downloadToken = null;
      _downloadProgress = null;
      _end();
    }
  }

  @override
  void cancelDownload() {
    _downloadToken?.cancel();
  }

  @override
  Future<void> activate() async {
    await initialize();
    if (!_initialized || !_begin()) return;
    try {
      await _refresh();
      final file = _state?.file;
      if (_state?.installed != true || file == null) {
        throw const LocalModelEngineException(
          LocalModelEngineFailure.notLoaded,
        );
      }
      await _engine.load(
        file,
        contextSize: spec.contextSize,
        threads: spec.recommendedThreads,
      );
      final canary = await _engine.completeChat(
        const [LocalModelMessage(role: 'user', content: '只输出两个字符：OK')],
        maxTokens: 8,
        timeout: const Duration(seconds: 30),
        maxReplyBytes: 64,
      );
      if (!canary.toUpperCase().contains('OK')) {
        throw const LocalModelEngineException(
          LocalModelEngineFailure.invalidResponse,
        );
      }
      await _store.select(spec);
      await _refresh();
      _notice = '本机模型已加载并通过试运行；手机私聊将使用本机模型。';
    } on Object catch (error) {
      _error = _messageFor(error, action: '试运行');
      await _refreshSafely();
    } finally {
      _end();
    }
  }

  @override
  Future<void> deactivate() async {
    await initialize();
    if (!_initialized || !_begin()) return;
    var selectionCleared = false;
    try {
      await _engine.cancel();
      await _store.clearSelection();
      await _refresh();
      selectionCleared = true;
      await _engine.unload();
      _notice = '已切回远程 API；原有远程配置保留。';
    } on Object catch (error) {
      _error = selectionCleared
          ? '本机选择已清除，但原生资源释放未完成；请重启后核对。'
          : _messageFor(error, action: '切换');
      await _refreshSafely();
    } finally {
      _end();
    }
  }

  @override
  Future<void> remove() async {
    await initialize();
    if (!_initialized || !_begin()) return;
    var selectionCleared = false;
    var weightRemoved = false;
    try {
      await _engine.cancel();
      await _refresh();
      if (_state?.selected == true) {
        await _store.clearSelection();
        await _refresh();
        selectionCleared = true;
      }
      await _engine.unload();
      await _store.remove(spec.id);
      weightRemoved = true;
      await _refresh();
      _downloadProgress = null;
      _downloadedBytes = 0;
      _notice = '本机权重已卸载；未删除任何远程 API 配置。';
    } on Object catch (error) {
      _error = weightRemoved
          ? '权重已删除，但状态刷新失败；请重新读取。'
          : selectionCleared
          ? '已切回远程，但权重卸载未完成；请重试或重启后核对。'
          : _messageFor(error, action: '卸载');
      await _refreshSafely();
    } finally {
      _end();
    }
  }

  Future<void> _refreshSafely() async {
    try {
      await _refresh();
    } on Object {
      // Preserve the original sanitized action failure.
    }
  }

  @override
  Future<void> ensureReady() async {
    await initialize();
    if (!_initialized || _state == null) {
      throw const LocalModelChatUnavailable();
    }
  }

  @override
  Future<String?> replyIfLocal({
    required String persona,
    required String text,
    required List<({String user, String assistant})> history,
  }) async {
    if (!_initialized) await initialize();
    if (!_initialized || _state == null) {
      throw const LocalModelChatUnavailable();
    }
    try {
      await _refresh();
    } on Object {
      throw const LocalModelChatUnavailable();
    }
    if (_state?.selected != true) return null;
    if (!_supported ||
        _busy ||
        _state?.installed != true ||
        _state?.file == null) {
      throw const LocalModelChatUnavailable();
    }
    try {
      if (!_engine.isLoaded) {
        await _engine.load(
          _state!.file!,
          contextSize: spec.contextSize,
          threads: spec.recommendedThreads,
        );
      }
      return await _engine.completeChat(
        [
          if (persona.trim().isNotEmpty)
            LocalModelMessage(role: 'system', content: persona),
          for (final turn in history) ...[
            LocalModelMessage(role: 'user', content: turn.user),
            LocalModelMessage(role: 'assistant', content: turn.assistant),
          ],
          LocalModelMessage(role: 'user', content: text),
        ],
        maxTokens: 256,
        timeout: const Duration(seconds: 60),
      );
    } on Object {
      throw const LocalModelChatUnavailable();
    }
  }

  @override
  Future<void> cancelLocalReply() async {
    if (_resourcesReady) await _engine.cancel();
  }

  static bool _detectRuntimeSupport() =>
      Platform.isAndroid && Abi.current() == Abi.androidArm64;

  static String _messageFor(Object error, {required String action}) {
    if (error is InsufficientWeightSpaceException) {
      return '可用空间不足；请预留模型大小加 128 MiB 后再下载。';
    }
    if (error is WeightInstallCancelledException) return '已取消下载；旧模型未改变。';
    if (error is WeightSizeMismatchException ||
        error is WeightChecksumMismatchException) {
      return '下载未通过大小或 SHA-256 校验；旧模型未改变。';
    }
    if (error is LocalModelEngineException) {
      return '$action失败：本机模型未通过加载或试运行，原选择未改变。';
    }
    return '$action未完成；请重试，已有模型和选择不会被静默替换。';
  }
}
