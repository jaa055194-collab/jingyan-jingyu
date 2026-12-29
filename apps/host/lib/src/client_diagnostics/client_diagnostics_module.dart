import 'dart:async';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'client_diagnostics_store.dart';

/// Write-only diagnostics. Failure of this optional data store must never
/// prevent the host from serving conversations, or acknowledge a lost upload.
final class ClientDiagnosticsModule extends HostModule {
  ClientDiagnosticsModule({
    required this.clock,
    required this.store,
    this.cleanupInterval = const Duration(minutes: 5),
  });

  final Clock clock;
  final ClientDiagnosticsStore store;
  final Duration cleanupInterval;
  Timer? _timer;
  Future<void>? _maintenance;
  bool _ready = false;
  final _requests = <String, int>{};
  int? _minute;

  @override
  String get name => 'client_diagnostics';

  @override
  void mount(Router router) {
    router.post(Routes.clientDiagnostics, _upload);
  }

  @override
  Future<void> start() async {
    if (_timer != null) return;
    await _maintain();
    _timer = Timer.periodic(cleanupInterval, (_) {
      _maintenance ??= _maintain().whenComplete(() => _maintenance = null);
    });
  }

  Future<void> _maintain() async {
    try {
      await store.open();
      await store.purge(clock.now().millisecondsSinceEpoch);
      _ready = true;
    } catch (_) {
      // Retry on the next sweep. Never put a SQLite error or path on the wire.
      _ready = false;
    }
  }

  @override
  Future<void> stop() async {
    _timer?.cancel();
    _timer = null;
    await _maintenance;
    _ready = false;
    _requests.clear();
    await store.close();
  }

  bool _allowed(String owner, int nowMs) {
    final minute = nowMs ~/ Duration.millisecondsPerMinute;
    if (_minute != minute) {
      _minute = minute;
      _requests.clear();
    }
    final previous = _requests[owner] ?? 0;
    if (previous >= 20 || (previous == 0 && _requests.length >= 4096)) {
      return false;
    }
    _requests[owner] = previous + 1;
    return true;
  }

  HostResponse _failure(FailureCode code) =>
      HostResponse.failure(Failure(code, 'Diagnostic upload failed'));

  Future<HostResponse> _upload(HostRequest request) async {
    final principal = request.principal;
    if (principal == null) return _failure(FailureCode.unauthenticated);
    final nowMs = clock.now().millisecondsSinceEpoch;
    if (!_allowed(principal.accountId, nowMs)) {
      return _failure(FailureCode.rateLimited);
    }
    final body = request.body;
    if (request.path != Routes.clientDiagnostics ||
        request.query.isNotEmpty ||
        body is! Map ||
        body.length != 1 ||
        body['events'] is! List) {
      return _failure(FailureCode.invalidArgument);
    }
    final raw = body['events'] as List;
    if (raw.isEmpty || raw.length > ClientDiagnosticEvent.maxEvents) {
      return _failure(FailureCode.invalidArgument);
    }
    final events = <ClientDiagnosticEvent>[];
    for (final item in raw) {
      // The client timestamp is a local-only field. The host assigns its own
      // receipt time for retention and never trusts a device clock.
      final event = ClientDiagnosticEvent.tryParseUpload(item, atMs: nowMs);
      if (event == null) {
        return _failure(FailureCode.invalidArgument);
      }
      events.add(event);
    }
    if (!_ready) return _failure(FailureCode.unavailable);
    try {
      await store.append(principal.accountId, nowMs, events);
    } catch (_) {
      return _failure(FailureCode.unavailable);
    }
    // Retries count as accepted without updating the original expiry date.
    return HostResponse.ok({'accepted': events.length});
  }
}
