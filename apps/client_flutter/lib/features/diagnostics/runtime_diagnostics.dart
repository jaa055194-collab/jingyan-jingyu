import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import '../../data/vault_blob_store.dart';
import '../../net/host_connection.dart';
import '../../platform/native_platform.dart';

typedef DiagnosticSession = ({
  String account,
  HostConnection connection,
  bool online,
});

enum DiagnosticUpload {
  sent,
  empty,
  offline,
  unsupported,
  failed,
  cancelled,
  busy,
}

/// Device-local controls and Android adapters. A journal can only be opened
/// after reading the encrypted preferences. On storage failure, fail closed
/// without disrupting application startup or normal host requests.
final class RuntimeDiagnostics extends ChangeNotifier {
  RuntimeDiagnostics({
    required this.store,
    required this.appVersion,
    required this.session,
    Clock clock = const SystemClock(),
  }) : _journal = DiagnosticJournal(clock: clock);

  final VaultRecordStore store;
  final Future<InstalledAppVersion> Function() appVersion;
  final DiagnosticSession? Function() session;
  final DiagnosticJournal _journal;
  static final _key = sha256
      .convert(utf8.encode('jingyu.diagnostics.v1'))
      .toString();

  final _writes = SerialOperations();
  final _startup = Stopwatch()..start();
  String _version = '';
  bool _ready = false, _failed = false, _closed = false;
  Timer? _expiry;
  Timer? _auto;
  HostReadCancellation? _flight;
  DiagnosticSession? _last;
  bool _automaticFlight = false;
  DiagnosticUpload? _lastUpload;
  DateTime? _retryAt;
  String? _retryScope;

  bool get ready => _ready && !_failed && !_closed;
  bool get failed => _failed;
  bool get recording => ready && _journal.recording;
  bool get automatic => ready && _journal.automatic;
  bool get busy => _flight != null;
  bool get online => session()?.online == true;
  DiagnosticUpload? get lastUpload => _lastUpload;

  static String _scope(DiagnosticSession current) =>
      DiagnosticJournal.scopeFor(current.connection.base, current.account);

  Future<void> initialize() async {
    try {
      _journal.restore(await store.readRecord(_key));
      final installed = await appVersion();
      if (_closed) return;
      _version = '${installed.versionName}+${installed.versionCode}';
      if (ClientDiagnosticEvent.tryParse({
            'version': _version,
            'atMs': 0,
            'module': 'app',
            'code': 'startup',
          }) ==
          null) {
        throw const FormatException();
      }
      _ready = true;
      // Persist pruning even when collection is disabled.
      await _save();
      if (!ready) return;
      _record('app', 'startup', 'bootstrap');
      sessionChanged();
    } on Object {
      _failClosed();
    }
  }

  void _failClosed() {
    if (_closed) return;
    _failed = true;
    _expiry?.cancel();
    _cancelAutomatic();
    _cancelFlight();
    notifyListeners();
  }

  void _scheduleExpiry() {
    _expiry?.cancel();
    final delay = _journal.untilExpiry;
    if (delay == null || !ready) return;
    _expiry = Timer(delay, () {
      if (!ready) return;
      if (_journal.prune()) {
        unawaited(_save());
      } else {
        _scheduleExpiry();
      }
    });
  }

  List<ClientDiagnosticEvent> _pending(String scope) {
    if (_journal.prune()) unawaited(_save());
    return _journal.pending(scope);
  }

  Future<void> _save() => _writes.run(() async {
    if (_failed) return;
    try {
      await store.writeRecord(_key, _journal.snapshot());
      if (_closed) return;
      _scheduleExpiry();
      notifyListeners();
      _schedule();
    } on Object {
      _failClosed();
    }
  });

  Future<void> setRecording(bool value) async {
    if (!ready || value == recording) return;
    _journal.recording = value;
    notifyListeners();
    await _save();
  }

  Future<void> setAutomatic(bool value) async {
    if (!ready || value == automatic) return;
    _journal.automatic = value;
    if (!value) _cancelAutomatic();
    notifyListeners();
    await _save();
  }

  void _cancelAutomatic() {
    _auto?.cancel();
    _auto = null;
    if (_automaticFlight) _cancelFlight();
  }

  void _cancelFlight() {
    _flight?.cancel();
    _flight = null;
    _automaticFlight = false;
  }

  /// Observe the runtime rather than keeping a second token or host setting.
  /// Revocation, lock, offline mode, logout and account switches cancel a
  /// pending request without touching the chat transport.
  void sessionChanged() {
    if (!ready) return;
    final current = session();
    if (current == _last) return;
    final previous = _last;
    _last = current;
    _cancelAutomatic();
    _cancelFlight();
    _lastUpload = null;
    if (current != null &&
        (previous?.account != current.account ||
            previous?.connection != current.connection)) {
      _record(
        'app',
        'ready',
        'runtime',
        elapsedMs: _startup.isRunning ? _startup.elapsedMilliseconds : null,
      );
      _startup.stop();
    }
    notifyListeners();
    _schedule();
  }

  void initializationFailed() => _record('app', 'init_failed', 'bootstrap');

  void refreshFailed({
    required bool timeout,
    required bool server,
    required int elapsedMs,
  }) {
    _record(
      'network',
      timeout
          ? 'timeout'
          : server
          ? 'server_error'
          : 'transport_error',
      'network',
      elapsedMs: elapsedMs,
    );
  }

  /// The exception and raw stack are never retained. Only classify a frame
  /// into the shared fixed vocabulary, without a file name, line or argument.
  void flutterFailure(StackTrace? trace, {required bool framework}) {
    if (!recording) return;
    try {
      final stack = trace?.toString() ?? '';
      final location = switch (stack) {
        _ when stack.contains('package:client_flutter/features/chat/') =>
          'chat',
        _ when stack.contains('package:client_flutter/features/settings/') =>
          'settings',
        _ when stack.contains('package:client_flutter/features/world/') =>
          'world',
        _
            when stack.contains(
              'package:client_flutter/features/official_agent/',
            ) =>
          'official_agent',
        _ when stack.contains('package:client_flutter/net/') => 'network',
        _ when stack.contains('package:client_flutter/app/') => 'runtime',
        _ => framework ? 'framework' : 'dispatcher',
      };
      _record(
        'flutter',
        framework ? 'framework_error' : 'unhandled_error',
        location,
      );
    } on Object {
      // Diagnostics must never interrupt the original error handler.
    }
  }

  void _record(String module, String code, String location, {int? elapsedMs}) {
    if (!recording) return;
    final current = session();
    final added = _journal.add(
      current == null ? null : _scope(current),
      ClientDiagnosticEvent(
        atMs: _journal.clock.now().millisecondsSinceEpoch,
        module: module,
        code: code,
        version: _version,
        elapsedMs: elapsedMs?.clamp(0, ClientDiagnosticEvent.maxElapsedMs),
        location: location,
      ),
    );
    if (added) unawaited(_save());
  }

  void _schedule() {
    if (!automatic || busy || _auto != null) return;
    final current = session();
    if (current == null || !current.online) return;
    final scope = _scope(current);
    if (_pending(scope).isEmpty) return;
    const delay = Duration(seconds: 10);
    final remaining = _retryScope == scope
        ? _retryAt?.difference(_journal.clock.now())
        : null;
    _auto = Timer(
      remaining != null && remaining > delay ? remaining : delay,
      () {
        _auto = null;
        if (automatic && current == session()) {
          unawaited(_upload(manual: false));
        }
      },
    );
  }

  Future<DiagnosticUpload> uploadOnce() => _upload(manual: true);

  Future<DiagnosticUpload> _upload({required bool manual}) async {
    if (busy) return DiagnosticUpload.busy;
    final current = session();
    if (!ready || current == null || !current.online) {
      return DiagnosticUpload.offline;
    }
    if (!manual && !automatic) return DiagnosticUpload.cancelled;
    final scope = _scope(current);
    final batch = _pending(scope);
    if (batch.isEmpty) return DiagnosticUpload.empty;
    _auto?.cancel();
    _auto = null;
    final attempt = HostReadCancellation();
    _flight = attempt;
    _automaticFlight = !manual;
    notifyListeners();
    bool active() =>
        ready &&
        identical(_flight, attempt) &&
        session() == current &&
        (manual || automatic);
    var result = DiagnosticUpload.failed;
    try {
      if (!active()) return DiagnosticUpload.cancelled;
      final reply = await current.connection.requestBoundedObject(
        'POST',
        Routes.clientDiagnostics,
        body: {
          'events': [for (final event in batch) event.toJson()],
        },
        maxResponseBytes: 1024,
        expectedStatus: 200,
        cancellation: attempt,
      );
      if (!active()) return DiagnosticUpload.cancelled;
      if (reply.length == 1 &&
          reply['accepted'] is int &&
          reply['accepted'] == batch.length) {
        _journal.acknowledge(scope, batch);
        result = DiagnosticUpload.sent;
        await _save();
      }
    } on HostRequestException catch (error) {
      if (error.failure.code == FailureCode.notFound) {
        result = DiagnosticUpload.unsupported;
      }
    } on Object {
      // Timeouts, malformed replies and transport failure retain the batch.
    } finally {
      if (identical(_flight, attempt)) {
        final stillCurrent = active();
        _flight = null;
        _automaticFlight = false;
        if (stillCurrent) {
          _lastUpload = result;
          _retryScope = scope;
          _retryAt = switch (result) {
            DiagnosticUpload.sent => null,
            DiagnosticUpload.unsupported => _journal.clock.now().add(
              const Duration(hours: 6),
            ),
            _ => _journal.clock.now().add(const Duration(minutes: 15)),
          };
        }
        if (!_closed) {
          notifyListeners();
          _schedule();
        }
      }
    }
    return ready && current == session() ? result : DiagnosticUpload.cancelled;
  }

  @override
  void dispose() {
    _closed = true;
    _expiry?.cancel();
    _cancelAutomatic();
    _cancelFlight();
    super.dispose();
  }
}
