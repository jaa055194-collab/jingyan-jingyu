import 'package:client_flutter/features/model_center/local_model_settings_screen.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/local_model_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

Map<String, Object?> statusJson({
  String backend = 'flash',
  bool configured = false,
  bool installed = false,
  String? model,
  String? displayName,
  String? endpointMasked,
}) => {
  'backend': backend,
  'configured': configured,
  'installed': installed,
  'model': model,
  'displayName': displayName,
  'endpointMasked': endpointMasked,
  'lastChangedAt': installed ? '2026-11-30T02:00:00.000Z' : null,
  'lastChangedBy': installed ? '主人' : null,
};

Map<String, Object?> installedJson({String backend = 'flash'}) => statusJson(
  backend: backend,
  configured: true,
  installed: true,
  model: 'qwen2.5-0.6b',
  displayName: '本机小模型',
  endpointMasked: '127.0.0.1:11434/v1',
);

class _FakeConnection extends HostConnection {
  _FakeConnection() : super(Uri.parse('http://local-ui.invalid'), 'synthetic');

  Map<String, Object?> status = statusJson();
  final writes = <(String method, String path, Map<String, Object?>? body)>[];

  /// Injected read failure: [HostRequestException] for 4xx/5xx,
  /// [FormatException] for an unparseable response, [StateError] for
  /// transport-level failures.
  Object? statusReadError;
  Object? switchError;

  @override
  Future<Map<String, Object?>> getBoundedJson(
    String path, {
    required int maxResponseBytes,
    HostReadCancellation? cancellation,
  }) async {
    expect(path, '/api/v1/model-providers/local/status');
    final error = statusReadError;
    if (error != null) throw error;
    return status;
  }

  @override
  Future<Map<String, Object?>> request(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
    bool allowEmptySuccess = false,
  }) async {
    writes.add((method, path, body));
    switch ((method, path)) {
      case ('PUT', '/api/v1/model-providers/local/setup'):
        status = installedJson();
        return status;
      case ('POST', '/api/v1/model-providers/local/switch'):
        final error = switchError;
        if (error != null) throw error;
        status = installedJson(backend: 'local');
        return status;
      case ('DELETE', '/api/v1/model-providers/local'):
        status = statusJson();
        return status;
      default:
        throw HostRequestException(
          const Failure(FailureCode.invalidArgument, 'synthetic'),
        );
    }
  }
}

Finder _key(String id) => find.byKey(Key(id));

Future<void> _tap(WidgetTester tester, String id) async {
  final finder = _key(id);
  await tester.ensureVisible(finder);
  await tester.pump();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

Future<void> _enter(WidgetTester tester, String id, String text) async {
  final finder = _key(id);
  await tester.ensureVisible(finder);
  await tester.enterText(finder, text);
  await tester.pump();
}

Future<void> _pump(WidgetTester tester, _FakeConnection host) async {
  await tester.pumpWidget(
    MaterialApp(home: LocalModelSettingsScreen(api: LocalModelApi(host))),
  );
  await tester.pumpAndSettle();
}

void main() {
  late _FakeConnection host;
  setUp(() {
    host = _FakeConnection();
  });
  tearDown(() async {
    await host.close();
  });

  testWidgets('shows the current backend and the no-runtime limitation', (
    t,
  ) async {
    await _pump(t, host);
    expect(find.textContaining('当前后端：云端 flash'), findsOneWidget);
    expect(find.textContaining('未内置推理运行时'), findsOneWidget);
    expect(find.textContaining('Ollama'), findsOneWidget);
    expect(find.textContaining('127.0.0.1'), findsWidgets);
    expect(find.textContaining('端点：未登记'), findsOneWidget);
  });

  testWidgets('installs then switches and uninstalls a local model', (t) async {
    await _pump(t, host);
    await _enter(t, 'local-model-port', '11434');
    await _enter(t, 'local-model-name', 'qwen2.5-0.6b');
    await _enter(t, 'local-model-display-name', '本机小模型');
    await _tap(t, 'local-model-setup');
    expect(find.text('确认登记本机模型？'), findsOneWidget);
    expect(host.writes, isEmpty);
    await _tap(t, 'local-model-setup-confirm');
    expect(host.writes.single.$1, 'PUT');
    expect(host.writes.single.$2, '/api/v1/model-providers/local/setup');
    expect(host.writes.single.$3, {
      'endpointPort': 11434,
      'model': 'qwen2.5-0.6b',
      'displayName': '本机小模型',
    });
    expect(find.textContaining('本机模型已登记'), findsOneWidget);
    expect(find.textContaining('端点（宿主脱敏）：127.0.0.1:11434/v1'), findsOneWidget);

    await _tap(t, 'local-model-switch-toggle');
    await _tap(t, 'local-model-switch');
    expect(find.text('确认切换到本机模型？'), findsOneWidget);
    await _tap(t, 'local-model-switch-confirm');
    expect(host.writes.last.$2, '/api/v1/model-providers/local/switch');
    expect(host.writes.last.$3, {'backend': 'local'});
    expect(find.textContaining('当前后端：本机 local'), findsOneWidget);

    await _tap(t, 'local-model-uninstall');
    expect(find.text('确认卸载本机模型？'), findsOneWidget);
    await _tap(t, 'local-model-uninstall-confirm');
    expect(host.writes.last.$2, '/api/v1/model-providers/local');
    expect(find.textContaining('端点：未登记'), findsOneWidget);
  });

  testWidgets('invalid setup form cannot open confirmation', (t) async {
    await _pump(t, host);
    expect(t.widget<FilledButton>(_key('local-model-setup')).onPressed, isNull);
    await _enter(t, 'local-model-port', '70000');
    await _enter(t, 'local-model-name', 'm');
    await _enter(t, 'local-model-display-name', 'n');
    expect(t.widget<FilledButton>(_key('local-model-setup')).onPressed, isNull);
    expect(host.writes, isEmpty);
  });

  testWidgets('offline screen never claims a local model is available', (
    tester,
  ) async {
    await tester.pumpWidget(
      const MaterialApp(home: LocalModelSettingsScreen(api: null)),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('local-model-offline')), findsOneWidget);
    expect(find.textContaining('连接宿主后'), findsOneWidget);
    expect(find.byType(TextField), findsNothing);
  });

  for (final (name, expected) in [
    ('refused', '没有可用的 AI 档案'),
    ('malformed', '宿主响应无法解析'),
    ('unavailable', '暂时无法读取'),
  ]) {
    testWidgets('$name status read names the real cause and stays retryable', (
      t,
    ) async {
      // 4xx is "no usable AI profile yet", a parse failure is a version
      // mismatch, and only transport failures are "cannot read right now".
      host.statusReadError = switch (name) {
        'refused' => HostRequestException(
          const Failure(FailureCode.notFound, 'synthetic'),
        ),
        'malformed' => const FormatException('bad response'),
        _ => StateError('closed'),
      };
      await _pump(t, host);
      expect(find.byKey(const Key('local-model-unavailable')), findsOneWidget);
      expect(find.textContaining(expected), findsOneWidget);
      expect(find.textContaining('宿主可能不支持'), findsNothing);
      expect(find.byKey(const Key('local-model-retry')), findsOneWidget);
      if (name == 'refused') expect(find.textContaining('我的 AI'), findsWidgets);
      host.statusReadError = null;
      await _tap(t, 'local-model-retry');
      expect(find.textContaining('当前后端：云端 flash'), findsOneWidget);
      expect(find.byKey(const Key('local-model-unavailable')), findsNothing);
    });
  }

  testWidgets('switch conflict towards local reports the missing local model', (
    t,
  ) async {
    host.status = installedJson();
    await _pump(t, host);
    host.switchError = HostRequestException(
      const Failure(FailureCode.conflict, 'synthetic'),
    );
    await _tap(t, 'local-model-switch-toggle');
    await _tap(t, 'local-model-switch');
    await _tap(t, 'local-model-switch-confirm');
    expect(find.textContaining('不能切到本机模型'), findsOneWidget);
    expect(find.textContaining('尚未登记或当前不可用'), findsOneWidget);
    expect(find.textContaining('回退绑定'), findsNothing);
  });

  testWidgets('switch conflict back to flash reports the missing fallback', (
    t,
  ) async {
    host.status = installedJson(backend: 'local');
    await _pump(t, host);
    host.switchError = HostRequestException(
      const Failure(FailureCode.conflict, 'synthetic'),
    );
    await _tap(t, 'local-model-switch-toggle');
    await _tap(t, 'local-model-switch');
    await _tap(t, 'local-model-switch-confirm');
    expect(find.textContaining('不能切回云端 flash'), findsOneWidget);
    expect(find.textContaining('没有可用的回退绑定'), findsOneWidget);
    expect(find.textContaining('尚未登记或当前不可用'), findsNothing);
  });
}
