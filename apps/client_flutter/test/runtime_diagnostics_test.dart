import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/app/runtime.dart';
import 'package:client_flutter/data/vault_blob_store.dart';
import 'package:client_flutter/features/diagnostics/runtime_diagnostics.dart';
import 'package:client_flutter/features/onboarding/onboarding_screen.dart';
import 'package:client_flutter/features/settings/runtime_diagnostics_screen.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/platform/native_platform.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:material_ui/material_ui.dart';

// Use a real socket only for this loopback fixture. Flutter widget tests
// otherwise replace HttpClient with a transport that returns 400.
class _LoopbackHttp extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      super.createHttpClient(context)..findProxy = (_) => 'DIRECT';
}

class _Store implements VaultRecordStore {
  Map<String, Object?>? data;
  bool fail = false;

  @override
  Future<Map<String, Object?>?> readRecord(String scope) async {
    if (fail) throw const FormatException();
    return data;
  }

  @override
  Future<void> writeRecord(String scope, Map<String, Object?> record) async {
    if (fail) throw const FormatException();
    data = record;
  }

  @override
  Future<void> removeRecord(String scope) async => data = null;
}

class _Host extends HostConnection {
  _Host([String origin = 'https://one.invalid'])
    : super(Uri.parse(origin), 'fixture');

  final requests = <Map<String, Object?>>[];
  final contracts = <(String, String, bool, bool, int, int)>[];
  Completer<void>? blocker;
  bool unsupported = false;
  bool invalid = false;

  @override
  Future<Map<String, Object?>> requestBoundedObject(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    required int maxResponseBytes,
    required int expectedStatus,
    HostReadCancellation? cancellation,
  }) async {
    contracts.add((
      method,
      path,
      query == null,
      cancellation != null,
      maxResponseBytes,
      expectedStatus,
    ));
    requests.add(body!);
    await blocker?.future;
    if (unsupported) {
      throw const HostRequestException(Failure(FailureCode.notFound, ''));
    }
    return {'accepted': invalid ? -1 : (body['events'] as List).length};
  }
}

class _OnboardingRuntime extends ClientRuntime {
  _OnboardingRuntime(this.diagnostics, this.signIn) {
    addListener(diagnostics.sessionChanged);
  }

  @override
  final RuntimeDiagnostics diagnostics;
  final VoidCallback signIn;

  @override
  String? get connectedAccountId => diagnostics.session()?.account;

  @override
  bool get officialLocalOnly => connectedAccountId == null;

  @override
  bool get allowInsecureHttp => false;

  @override
  Future<void> connectHost(
    String address,
    String invite, {
    String displayName = '',
    String password = '',
    String deviceName = '',
    String accountId = '',
    bool allowInsecureHttp = false,
  }) async {
    signIn();
    notifyListeners();
  }
}

void main() {
  late FakeClock clock;
  late _Store store;
  late _Host host;
  DiagnosticSession? current;
  late RuntimeDiagnostics logs;
  RuntimeDiagnostics build() => RuntimeDiagnostics(
    store: store,
    clock: clock,
    appVersion: () async =>
        const InstalledAppVersion(versionName: '1.3.1', versionCode: 14),
    session: () => current,
  );
  setUp(() {
    clock = FakeClock(DateTime.utc(2026, 12, 29));
    store = _Store();
    host = _Host();
    current = (account: 'alice', connection: host, online: true);
    logs = build();
  });
  tearDown(() async {
    logs.dispose();
    await host.close();
  });

  test(
    'encrypted preferences survive reload and fail closed on invalid storage',
    () async {
      await logs.initialize();
      expect(logs.recording && logs.automatic, isTrue);
      await logs.setRecording(false);
      await logs.setAutomatic(false);
      final before = jsonEncode(store.data);
      logs.dispose();
      logs = build();
      await logs.initialize();
      logs.flutterFailure(StackTrace.current, framework: true);
      expect(logs.recording || logs.automatic, isFalse);
      expect(jsonEncode(store.data), before);
      store.fail = true;
      logs.dispose();
      logs = build();
      await logs.initialize();
      expect(logs.failed, isTrue);
      expect(logs.recording || logs.automatic, isFalse);
      expect(await logs.uploadOnce(), DiagnosticUpload.offline);
      expect(host.requests, isEmpty);
    },
  );

  test('one-shot only sends strict events and excludes unbound and foreign partitions', () async {
    current = null;
    await logs.initialize();
    await logs.setAutomatic(false);
    logs.initializationFailed();
    expect(await logs.uploadOnce(), DiagnosticUpload.offline);
    current = (account: 'alice', connection: host, online: false);
    logs.sessionChanged();
    logs.flutterFailure(
      StackTrace.fromString(
        'package:client_flutter/features/chat/FORBIDDEN.dart?private=FORBIDDEN',
      ),
      framework: true,
    );
    expect(await logs.uploadOnce(), DiagnosticUpload.offline);
    current = (account: 'bob', connection: host, online: true);
    logs.sessionChanged();
    expect(await logs.uploadOnce(), DiagnosticUpload.sent);
    expect((host.requests.single['events'] as List).single['code'], 'ready');
    final other = _Host('https://two.invalid');
    addTearDown(other.close);
    current = (account: 'alice', connection: other, online: true);
    logs.sessionChanged();
    expect(await logs.uploadOnce(), DiagnosticUpload.sent);
    expect((other.requests.single['events'] as List).single['code'], 'ready');
    current = (account: 'alice', connection: host, online: true);
    logs.sessionChanged();
    expect(await logs.uploadOnce(), DiagnosticUpload.sent);
    expect(await logs.uploadOnce(), DiagnosticUpload.empty);
    final body = host.requests.last;
    expect(body.keys, ['events']);
    final events = body['events'] as List;
    expect(
      events.every(
        (row) =>
            ClientDiagnosticEvent.tryParseUpload(
              row,
              atMs: clock.now().millisecondsSinceEpoch,
            ) !=
            null,
      ),
      isTrue,
    );
    expect(events.every((row) => !row.containsKey('atMs')), isTrue);
    expect(events.any((row) => row['location'] == 'chat'), isTrue);
    expect(events.any((row) => row['code'] == 'init_failed'), isFalse);
    expect(events.every((row) => row['version'] == '1.3.1+14'), isTrue);
    for (final raw in ['FORBIDDEN', 'alice', 'bob', 'invalid', 'fixture']) {
      expect(jsonEncode(body), isNot(contains(raw)));
      expect(jsonEncode(store.data), isNot(contains(raw)));
    }
    expect(logs.automatic, isFalse);
  });

  test('malformed and legacy replies never acknowledge a batch; switches invalidate late responses', () async {
    await logs.initialize();
    await logs.setAutomatic(false);
    host.unsupported = true;
    expect(await logs.uploadOnce(), DiagnosticUpload.unsupported);
    host.unsupported = false;
    host.invalid = true;
    expect(await logs.uploadOnce(), DiagnosticUpload.failed);
    expect(host.requests.last, host.requests.first);
    host.invalid = false;
    host.blocker = Completer<void>();
    final inFlight = logs.uploadOnce();
    expect(await logs.uploadOnce(), DiagnosticUpload.busy);
    current = null;
    logs.sessionChanged();
    host.blocker!.complete();
    expect(await inFlight, DiagnosticUpload.cancelled);
    current = (account: 'alice', connection: host, online: true);
    logs.sessionChanged();
    expect(await logs.uploadOnce(), DiagnosticUpload.sent);
    expect(host.requests.last, host.requests.first);
  });

  test('journal drops unknown fields, expires at seven days, and caps queue and batch', () {
    final journal = DiagnosticJournal(clock: clock);
    final scope = DiagnosticJournal.scopeFor(host.base, 'alice');
    for (var i = 0; i < 300; i++) {
      journal.add(
        scope,
        ClientDiagnosticEvent(
          atMs: clock.now().millisecondsSinceEpoch,
          version: '1.3.1+14',
          module: 'app',
          code: 'ready',
        ),
      );
      clock.advance(const Duration(seconds: 1));
    }
    expect(journal.length, DiagnosticJournal.capacity);
    expect(journal.pending(scope), hasLength(ClientDiagnosticEvent.maxEvents));
    final data = journal.snapshot();
    final row = (data['events'] as List).first as Map;
    (row['event'] as Map)['body'] = 'FORBIDDEN';
    journal.restore(data);
    expect(journal.length, DiagnosticJournal.capacity - 1);
    expect(jsonEncode(journal.snapshot()), isNot(contains('FORBIDDEN')));
    clock.advance(const Duration(days: 7));
    expect(journal.pending(scope), isEmpty);
    expect(journal.length, 0);
  });

  test(
    'real HTTP adapter authenticates one POST without redirecting or replaying',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final conn = HttpOverrides.runWithHttpOverrides(
        () => HostConnection(
          Uri.parse('http://127.0.0.1:${server.port}'),
          'fixture',
        ),
        _LoopbackHttp(),
      );
      addTearDown(() async {
        await conn.close();
        await server.close(force: true);
      });
      var calls = 0;
      server.listen((request) async {
        calls++;
        expect(request.method, 'POST');
        expect(request.uri.path, Routes.clientDiagnostics);
        expect(
          request.headers.value(HttpHeaders.authorizationHeader),
          'Bearer fixture',
        );
        final body = jsonDecode(await utf8.decoder.bind(request).join()) as Map;
        expect(body.keys, ['events']);
        request.response.headers.set('location', '/ignored');
        request.response.statusCode = 307;
        await request.response.close();
      });
      current = (account: 'alice', connection: conn, online: true);
      await logs.initialize();
      expect(await logs.uploadOnce(), DiagnosticUpload.failed);
      expect(calls, 1);
    },
  );

  testWidgets(
    'signed-out users can opt out before login, even with a pending batch',
    (tester) async {
      // Leave a real pending batch for this account, then sign out before
      // the first automatic upload. An empty queue would hide a broken opt-out.
      logs.dispose();
      logs = build();
      await logs.initialize();
      current = null;
      logs.sessionChanged();
      final model = _OnboardingRuntime(logs, () {
        current = (account: 'alice', connection: host, online: true);
      });
      await tester.pumpWidget(
        MaterialApp(home: OnboardingScreen(model: model)),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('onboarding-local-agent-entry')),
        findsOneWidget,
      );
      final before = jsonEncode(store.data!['events']);
      await tester.tap(find.byKey(const Key('onboarding-runtime-diagnostics')));
      await tester.pumpAndSettle();
      final upload = find.byKey(const Key('diagnostics-upload-once'));
      await tester.ensureVisible(upload);
      expect(tester.widget<FilledButton>(upload).onPressed, isNull);
      for (final key in ['diagnostics-automatic', 'diagnostics-recording']) {
        final control = find.byKey(Key(key));
        await tester.ensureVisible(control);
        await tester.pumpAndSettle();
        await tester.tap(control);
        await tester.pumpAndSettle();
      }
      await tester.pageBack();
      await tester.pumpAndSettle();
      clock.advance(const Duration(minutes: 1));
      await tester.ensureVisible(find.text('已有账户'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('已有账户'));
      await tester.pumpAndSettle();
      for (final field in const {
        'host-address': 'https://one.invalid',
        'host-account-id': 'alice',
        'host-device-name': 'phone',
        'host-password': 'fixture',
      }.entries) {
        await tester.enterText(find.byKey(Key(field.key)), field.value);
      }
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('连接宿主'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('连接宿主'));
      await tester.pumpAndSettle();
      expect(find.text('选择你的形象'), findsOneWidget);
      expect(logs.online, isTrue);
      await tester.pump(const Duration(seconds: 11));
      expect(logs.recording || logs.automatic, isFalse);
      expect(jsonEncode(store.data!['events']), before);
      expect(host.requests, isEmpty);
      expect(await logs.uploadOnce(), DiagnosticUpload.sent);
      expect(host.requests, hasLength(1));
      expect(logs.automatic, isFalse);
      await tester.pumpWidget(const SizedBox.shrink());
      model.dispose();
      logs.dispose();
      logs = build();
    },
  );

  testWidgets(
    'controls toggle independently; auto-upload honors backoff and manual override',
    (tester) async {
      // SerialOperations owns a Future chain. Create it inside the widget
      // binding's fake-async zone, so the test can advance its timers.
      logs.dispose();
      logs = build();
      await logs.initialize();
      await tester.pumpWidget(
        MaterialApp(home: RuntimeDiagnosticsScreen(diagnostics: logs)),
      );
      host.unsupported = true;
      expect(logs.automatic && logs.online, isTrue);
      await tester.pump(const Duration(seconds: 11));
      await tester.pump();
      expect(
        host.requests,
        hasLength(1),
        reason:
            'result=${logs.lastUpload} ready=${logs.ready} busy=${logs.busy}',
      );
      expect(host.contracts.single, (
        'POST',
        Routes.clientDiagnostics,
        true,
        true,
        1024,
        200,
      ));
      expect(find.textContaining('当前宿主尚未提供日志接口'), findsOneWidget);
      await tester.pump(const Duration(minutes: 1));
      expect(host.requests, hasLength(1));
      await tester.tap(find.byKey(const Key('diagnostics-automatic')));
      await tester.pumpAndSettle();
      expect(logs.automatic, isFalse);
      expect(logs.recording, isTrue);
      await tester.tap(find.byKey(const Key('diagnostics-recording')));
      await tester.pumpAndSettle();
      expect(logs.recording, isFalse);
      host.unsupported = false;
      final button = find.byKey(const Key('diagnostics-upload-once'));
      await tester.ensureVisible(button);
      await tester.tap(button);
      await tester.pumpAndSettle();
      expect(host.requests, hasLength(2));
      expect(logs.lastUpload, DiagnosticUpload.sent);
      expect(logs.automatic, isFalse);
      await tester.pumpWidget(const SizedBox.shrink());
      logs.dispose();
      logs = build();
    },
  );
}
