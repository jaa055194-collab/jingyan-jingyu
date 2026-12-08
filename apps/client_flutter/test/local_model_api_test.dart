import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/local_model_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';

Map<String, Object?> statusJson({
  String backend = 'flash',
  bool configured = false,
  bool installed = false,
  String? model,
  String? displayName,
  String? endpointMasked,
  String? lastChangedAt,
  String? lastChangedBy,
}) => {
  'backend': backend,
  'configured': configured,
  'installed': installed,
  'model': model,
  'displayName': displayName,
  'endpointMasked': endpointMasked,
  'lastChangedAt': lastChangedAt,
  'lastChangedBy': lastChangedBy,
};

Map<String, Object?> installedJson({
  String backend = 'flash',
  int port = 11434,
  String model = 'qwen2.5-0.6b',
  String displayName = '本机小模型',
}) => statusJson(
  backend: backend,
  configured: true,
  installed: true,
  model: model,
  displayName: displayName,
  endpointMasked: '127.0.0.1:$port/v1',
  lastChangedAt: '2026-11-30T02:00:00.000Z',
  lastChangedBy: '主人',
);

class _FakeConnection extends HostConnection {
  _FakeConnection() : super(Uri.parse('http://local.invalid'), 'synthetic');

  final calls = <(String method, String path, Map<String, Object?>? body)>[];
  Map<String, Object?> response = statusJson();
  int status = 200;
  bool staleDeleteReceipt = false;

  Never _throwHttp(int code) => throw HostRequestException(
    Failure(
      switch (code) {
        400 => FailureCode.invalidArgument,
        401 => FailureCode.unauthenticated,
        403 => FailureCode.forbidden,
        404 => FailureCode.notFound,
        409 => FailureCode.conflict,
        _ => FailureCode.unavailable,
      },
      'synthetic',
    ),
  );

  @override
  Future<Map<String, Object?>> request(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
    bool allowEmptySuccess = false,
  }) async {
    calls.add((method, path, body));
    expect(retryAuthentication, isFalse);
    if (status != 200) _throwHttp(status);
    if (method == 'DELETE') {
      return staleDeleteReceipt ? installedJson() : statusJson();
    }
    return response;
  }

  @override
  Future<Map<String, Object?>> getBoundedJson(
    String path, {
    required int maxResponseBytes,
    HostReadCancellation? cancellation,
  }) async {
    calls.add(('GET', path, null));
    if (status != 200) _throwHttp(status);
    return response;
  }
}

void main() {
  late _FakeConnection host;
  late LocalModelApi api;
  setUp(() {
    host = _FakeConnection();
    api = LocalModelApi(host);
  });
  tearDown(() async {
    await host.close();
  });

  test('reads flash status and local status without exposing raw endpoints',
      () async {
    final flash = await api.readStatus();
    expect(flash, isA<LocalModelLoaded>());
    final flashStatus = (flash as LocalModelLoaded).status;
    expect(
      (flashStatus.backend, flashStatus.configured, flashStatus.installed),
      (LocalModelBackend.flash, false, false),
    );
    expect(flashStatus.endpointMasked, isNull);

    host.response = installedJson(backend: 'local');
    final local = await api.readStatus();
    final localStatus = (local as LocalModelLoaded).status;
    expect(localStatus.backend, LocalModelBackend.local);
    expect(localStatus.model, 'qwen2.5-0.6b');
    expect(localStatus.endpointMasked, '127.0.0.1:11434/v1');
    expect(localStatus.lastChangedAt!.toIso8601String(), '2026-11-30T02:00:00.000Z');
    expect(host.calls.first.$2, '/api/v1/model-providers/local/status');
  });

  test('malformed statuses fail closed', () async {
    for (final invalid in [
      statusJson()..remove('backend'),
      statusJson(backend: 'cloud'),
      statusJson()..remove('configured'),
      statusJson()..remove('installed'),
      {...statusJson(), 'unexpected': true},
      installedJson()..remove('endpointMasked'),
      installedJson(backend: 'local')..['installed'] = false,
      installedJson()..['lastChangedAt'] = '2026-11-99T00:00:00.000Z',
      installedJson()..['model'] = '',
    ]) {
      host.response = invalid;
      final result = await api.readStatus();
      expect(result, isA<LocalModelUnavailable>(), reason: '$invalid');
      expect(
        (result as LocalModelUnavailable).problem,
        LocalModelProblem.malformed,
        reason: '$invalid',
      );
    }
  });

  test('setup sends exact body and verifies installed model', () async {
    host.response = installedJson();
    final result = await api.setup(
      endpointPort: 11434,
      model: 'qwen2.5-0.6b',
      displayName: '本机小模型',
    );
    expect(result, isA<LocalModelWritten>());
    expect(host.calls.single.$1, 'PUT');
    expect(host.calls.single.$2, '/api/v1/model-providers/local/setup');
    expect(host.calls.single.$3, {
      'endpointPort': 11434,
      'model': 'qwen2.5-0.6b',
      'displayName': '本机小模型',
    });
  });

  test('setup preflight refuses bad ports and empty values', () async {
    for (final (port, model, name) in [
      (0, 'm', 'n'),
      (65536, 'm', 'n'),
      (11434, '', 'n'),
      (11434, 'm', ''),
    ]) {
      final result = await api.setup(
        endpointPort: port,
        model: model,
        displayName: name,
      );
      expect((result as LocalModelUnavailable).problem, LocalModelProblem.refused);
    }
    expect(host.calls, isEmpty);
  });

  test('switch sends backend and verifies the receipt', () async {
    host.response = installedJson(backend: 'local');
    final result = await api.switchBackend(LocalModelBackend.local);
    expect(result, isA<LocalModelWritten>());
    expect(host.calls.single.$1, 'POST');
    expect(host.calls.single.$2, '/api/v1/model-providers/local/switch');
    expect(host.calls.single.$3, {'backend': 'local'});

    host.response = installedJson(backend: 'flash');
    expect(
      await api.switchBackend(LocalModelBackend.flash),
      isA<LocalModelWritten>(),
    );
  });

  test('switch conflict and mismatched receipt are distinct', () async {
    host.status = 409;
    final conflict = await api.switchBackend(LocalModelBackend.local);
    expect((conflict as LocalModelUnavailable).problem, LocalModelProblem.conflict);

    host.status = 200;
    host.response = installedJson(backend: 'flash');
    final mismatched = await api.switchBackend(LocalModelBackend.local);
    expect(
      (mismatched as LocalModelUnavailable).problem,
      LocalModelProblem.unknown,
    );
  });

  test('uninstall requires an installed status to become clear', () async {
    expect(await api.uninstall(), isA<LocalModelWritten>());
    expect(host.calls.single.$1, 'DELETE');
    expect(host.calls.single.$2, '/api/v1/model-providers/local');

    host.staleDeleteReceipt = true;
    final bad = await api.uninstall();
    expect((bad as LocalModelUnavailable).problem, LocalModelProblem.unknown);
  });
}
