import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/features/model_hub/model_hub_screen.dart';
import 'package:client_flutter/features/settings/developer_settings_screen.dart';
import 'package:client_flutter/net/ai_config_write_api.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/model_diagnostics_api.dart';
import 'package:client_flutter/net/owner_ai_direct_api.dart';
import 'package:client_flutter/net/owner_ai_readiness_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:material_ui/material_ui.dart';

const _profileId = 'profile-hub';
const _owner = 'owner-current';
const _aiAccount = 'ai-selected';
const _profilePath = '/api/v1/ai-profiles/$_profileId';
const _identity = {
  'profileId': _profileId,
  'accountId': _aiAccount,
  'ownerAccountId': _owner,
};

Map<String, Object?> _binding(
  String capability,
  String provider,
  String model,
) => {
  'owner_id': _owner,
  'ai_profile_id': _profileId,
  'capability': capability,
  'provider_id': provider,
  'model': model,
};

/// Reads go through the real host-facing parsers; the writer is the only write
/// double because a widget test must not mutate a real provider or binding.
class _Host extends HostConnection {
  _Host() : super(Uri.parse('http://localhost'), 'fixture');

  int requestListCalls = 0;
  List<Map<String, Object?>> bindings = [
    _binding('chat', 'chat-provider', 'reef/chat/model-v1'),
    _binding('chatFast', 'fast-provider', 'reef/fast/model-v1'),
  ];

  @override
  Future<Map<String, Object?>> request(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
    bool allowEmptySuccess = false,
  }) async {
    if (method == 'POST' && path == Routes.aiProfileRegister) return _identity;
    if (method == 'GET' && path == _profilePath) return _identity;
    throw StateError('Unexpected fixture request $method $path');
  }

  @override
  Future<List<Object?>> requestList(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
  }) async {
    if (method == 'GET' && path == '$_profilePath/bindings') {
      requestListCalls++;
      return List<Object?>.from(bindings);
    }
    throw StateError('Unexpected fixture request $method $path');
  }
}

class _Model extends ShellViewModel {
  @override
  String get connectedAccountId => _owner;
  @override
  bool online = true;
  @override
  bool locked = false;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);

  @override
  List<ShellOwnedAi> get ownAiAccounts => const [
    ShellOwnedAi(accountId: _aiAccount, displayName: '琉璃鲸', disabled: false),
  ];
}

class _RecordingWriter implements AiConfigWriter {
  final calls = <String>[];
  final saved =
      <
        ({String profileId, String capability, String providerId, String model})
      >[];
  void Function(String capability, String providerId, String model)?
  onBindingSaved;

  @override
  Future<ProviderConfigView> createProvider({
    required String name,
    required String baseUrl,
    required String apiKey,
    required Set<String> capabilities,
    bool enabled = true,
  }) => throw UnimplementedError();

  @override
  Future<ProviderConfigView> updateProvider(
    String providerId, {
    String? name,
    String? baseUrl,
    String? apiKey,
    Set<String>? capabilities,
    bool? enabled,
  }) => throw UnimplementedError();

  @override
  Future<void> initializePersona(
    String aiProfileId, {
    required Map<String, String> p0,
    required Map<String, String> p1,
    required Map<String, String> p2,
  }) => throw UnimplementedError();

  @override
  Future<void> editPersona(
    String aiProfileId, {
    required int expectedVersion,
    required String reason,
    required Map<String, String?> p0,
    required Map<String, String?> p1,
    required Map<String, String?> p2,
  }) => throw UnimplementedError();

  @override
  Future<void> setChatBinding(
    String aiProfileId, {
    required String providerId,
    required String model,
  }) async {
    calls.add('setChatBinding');
    saved.add((
      profileId: aiProfileId,
      capability: 'chat',
      providerId: providerId,
      model: model,
    ));
    onBindingSaved?.call('chat', providerId, model);
  }

  @override
  Future<void> setChatFastBinding(
    String aiProfileId, {
    required String providerId,
    required String model,
  }) async {
    calls.add('setChatFastBinding');
    saved.add((
      profileId: aiProfileId,
      capability: 'chatFast',
      providerId: providerId,
      model: model,
    ));
    onBindingSaved?.call('chatFast', providerId, model);
  }

  @override
  Future<void> setImageBinding(
    String aiProfileId, {
    required String providerId,
    required String model,
  }) async {
    calls.add('setImageBinding');
    saved.add((
      profileId: aiProfileId,
      capability: 'imageGen',
      providerId: providerId,
      model: model,
    ));
    onBindingSaved?.call('imageGen', providerId, model);
  }

  @override
  Future<void> configureBudget(
    String aiProfileId, {
    required int dailyTokens,
    required Map<String, int> layerLimits,
    required Map<String, int> capabilityLimits,
    required int offsetMinutes,
  }) => throw UnimplementedError();
}

ProviderConfigView _provider(
  String id,
  String name,
  String capability, {
  bool enabled = true,
}) => ProviderConfigView(
  id: id,
  name: name,
  baseUrl: 'https://$id.example.test/v1',
  keyMask: '****z9y8',
  enabled: enabled,
  capabilities: [capability],
);

Future<
  ({_Model model, _Host host, _RecordingWriter writer, List<int> providerReads})
>
_pump(
  WidgetTester tester, {
  required _RecordingWriter writer,
  Future<DiagnosticsRead<List<ProviderConfigView>>> Function()? readProviders,
  Future<OwnedAiProfileIdentity> Function(String)? resolveIdentity,
  List<Map<String, Object?>>? bindings,
}) async {
  await tester.binding.setSurfaceSize(const Size(375, 844));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  final host = _Host();
  addTearDown(host.close);
  if (bindings != null) host.bindings = bindings;
  final model = _Model();
  addTearDown(model.dispose);
  final direct = OwnerAiDirectApi(host);
  final readiness = OwnerAiReadinessApi(host);
  final providerReads = <int>[];
  final customProviderRead = readProviders;

  await tester.pumpWidget(
    MaterialApp(
      home: ModelHubScreen(
        session: (model: model, isCurrent: () => !model.locked),
        ownedAiAccountIds: const [_aiAccount],
        writer: writer,
        resolveIdentity:
            resolveIdentity ??
            (account) => direct.registerOrResolve(
              account,
              expectedOwnerAccountId: _owner,
              retryAuthentication: false,
            ),
        readBindings: readiness.readBindings,
        readProviders: () async {
          providerReads.add(providerReads.length + 1);
          if (customProviderRead != null) return customProviderRead();
          return DiagnosticsRead.loaded([
            _provider('chat-provider', '聊天服务', 'chat'),
            _provider('fast-provider', '快速服务', 'chatFast'),
            _provider('image-provider', '生图服务', 'imageGen'),
            _provider('image-disabled', '生图停用', 'imageGen', enabled: false),
          ]);
        },
      ),
    ),
  );
  await tester.pumpAndSettle();
  return (
    model: model,
    host: host,
    writer: writer,
    providerReads: providerReads,
  );
}

Finder _key(String key) => find.byKey(Key(key));

Future<void> _openDropdown(WidgetTester tester, String key) async {
  final dropdown = _key(key);
  expect(dropdown, findsOneWidget);
  await tester.ensureVisible(dropdown);
  await tester.pumpAndSettle();
  await tester.tap(dropdown);
  await tester.pumpAndSettle();
}

Future<void> _selectProvider(
  WidgetTester tester, {
  required String key,
  required String label,
}) async {
  await _openDropdown(tester, key);
  expect(find.text(label), findsOneWidget);
  await tester.tap(find.text(label).last);
  await tester.pumpAndSettle();
}

Future<void> _selectTextCapability(
  WidgetTester tester,
  String capability,
) async {
  await _openDropdown(tester, 'text-capability-select');
  await tester.tap(find.text(capability).last);
  await tester.pumpAndSettle();
}

Future<void> _goToText(WidgetTester tester) async {
  await tester.tap(_key('model-hub-tab-text'));
  await tester.pumpAndSettle();
}

Future<void> _saveTextBinding(WidgetTester tester, String model) async {
  await tester.ensureVisible(_key('text-binding-model'));
  await tester.enterText(_key('text-binding-model'), model);
  await tester.pumpAndSettle();
  final save = _key('text-binding-save');
  expect(tester.widget<FilledButton>(save).onPressed, isNotNull);
  await tester.tap(save);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('developer settings opens the independent model hub route', (
    tester,
  ) async {
    final model = _Model();
    addTearDown(model.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: DeveloperSettingsScreen(model: model)),
      ),
    );

    final entry = _key('open-model-hub');
    await tester.scrollUntilVisible(
      entry,
      300,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    await tester.tap(entry);
    await tester.pumpAndSettle();

    expect(find.byType(ModelHubScreen), findsOneWidget);
    expect(_key('model-hub-tab-overview'), findsOneWidget);
    expect(find.text('没有可配置的自有 AI；请先在“我的 AI”刷新。'), findsOneWidget);
  });

  testWidgets(
    'overview shows providers and the selected AI binding summary across tabs',
    (tester) async {
      await _pump(tester, writer: _RecordingWriter());

      expect(find.text('模型接入'), findsOneWidget);
      expect(find.text('聊天服务'), findsOneWidget);
      expect(
        find.text('https://chat-provider.example.test/v1'),
        findsOneWidget,
      );
      expect(find.text('****z9y8'), findsWidgets);
      expect(find.text('已启用'), findsWidgets);
      expect(find.text('reef/chat/model-v1'), findsOneWidget);
      expect(find.text('reef/fast/model-v1'), findsOneWidget);

      await tester.tap(_key('model-hub-tab-text'));
      await tester.pumpAndSettle();
      expect(_key('text-capability-select'), findsOneWidget);
      await tester.tap(_key('model-hub-tab-overview'));
      await tester.pumpAndSettle();
      expect(find.text('聊天服务'), findsOneWidget);
    },
  );

  testWidgets(
    'chatFast save uses the dedicated writer method and re-reads bindings',
    (tester) async {
      final writer = _RecordingWriter();
      final fixture = await _pump(tester, writer: writer);
      fixture.writer.onBindingSaved = (capability, providerId, model) {
        fixture.host.bindings = [
          _binding('chat', 'chat-provider', 'reef/chat/model-v1'),
          _binding('chatFast', providerId, model),
        ];
      };
      final readsBefore = fixture.host.requestListCalls;

      await _goToText(tester);
      await _selectTextCapability(tester, 'chatFast');
      await _selectProvider(
        tester,
        key: 'text-binding-provider-select',
        label: '快速服务 · fast-provider',
      );
      await _saveTextBinding(tester, 'reef/fast/model-v2');

      expect(fixture.writer.calls, ['setChatFastBinding']);
      expect(fixture.writer.saved.single.profileId, _profileId);
      expect(fixture.writer.saved.single.providerId, 'fast-provider');
      expect(fixture.writer.saved.single.model, 'reef/fast/model-v2');
      expect(find.textContaining('chatFast 绑定已保存；已重新读取'), findsOneWidget);
      expect(fixture.host.requestListCalls, greaterThan(readsBefore));
      await tester.tap(_key('model-hub-tab-overview'));
      await tester.pumpAndSettle();
      expect(find.text('reef/fast/model-v2'), findsOneWidget);
    },
  );

  testWidgets('chat save reuses the existing writer with exact parameters', (
    tester,
  ) async {
    final writer = _RecordingWriter();
    final fixture = await _pump(tester, writer: writer);

    await _goToText(tester);
    await _selectProvider(
      tester,
      key: 'text-binding-provider-select',
      label: '聊天服务 · chat-provider',
    );
    await _saveTextBinding(tester, 'reef/chat/model-v2');

    expect(fixture.writer.calls, ['setChatBinding']);
    expect(fixture.writer.saved.single.profileId, _profileId);
    expect(fixture.writer.saved.single.providerId, 'chat-provider');
    expect(fixture.writer.saved.single.model, 'reef/chat/model-v2');
    expect(find.textContaining('chat 绑定已保存；已重新读取'), findsOneWidget);
  });

  testWidgets('image binding only offers enabled imageGen providers', (
    tester,
  ) async {
    final writer = _RecordingWriter();
    final fixture = await _pump(tester, writer: writer);
    fixture.writer.onBindingSaved = (capability, providerId, model) {
      fixture.host.bindings = [
        ...fixture.host.bindings,
        _binding('imageGen', providerId, model),
      ];
    };

    await tester.tap(_key('model-hub-tab-image'));
    await tester.pumpAndSettle();
    await _selectProvider(
      tester,
      key: 'image-binding-provider-select',
      label: '生图服务 · image-provider',
    );
    await tester.ensureVisible(_key('image-binding-model'));
    await tester.enterText(_key('image-binding-model'), 'reef/image/v1');
    await tester.pumpAndSettle();
    await tester.tap(_key('image-binding-save'));
    await tester.pumpAndSettle();

    expect(fixture.writer.calls, ['setImageBinding']);
    expect(fixture.writer.saved.single.profileId, _profileId);
    expect(fixture.writer.saved.single.providerId, 'image-provider');
    expect(fixture.writer.saved.single.model, 'reef/image/v1');
    await tester.tap(_key('model-hub-tab-overview'));
    await tester.pumpAndSettle();
    expect(find.text('reef/image/v1'), findsOneWidget);
  });

  testWidgets('a failed provider read stays retryable and recovers', (
    tester,
  ) async {
    final writer = _RecordingWriter();
    var attempts = 0;
    final fixture = await _pump(
      tester,
      writer: writer,
      readProviders: () async {
        attempts++;
        if (attempts == 1) {
          return const DiagnosticsRead<List<ProviderConfigView>>.unavailable();
        }
        return DiagnosticsRead.loaded([
          _provider('chat-provider', '聊天服务', 'chat'),
        ]);
      },
    );

    expect(_key('model-hub-provider-status'), findsOneWidget);
    expect(find.text('提供商列表未能读取，请稍后重试。'), findsOneWidget);
    expect(fixture.providerReads, hasLength(1));

    await tester.tap(_key('model-hub-providers-refresh'));
    await tester.pumpAndSettle();
    expect(find.text('聊天服务'), findsOneWidget);
    expect(find.text('提供商列表未能读取，请稍后重试。'), findsNothing);
    expect(fixture.providerReads, hasLength(2));
  });

  testWidgets('a failed AI identity read can be retried without switching AI', (
    tester,
  ) async {
    final identityHost = _Host();
    addTearDown(identityHost.close);
    final direct = OwnerAiDirectApi(identityHost);
    var attempts = 0;
    await _pump(
      tester,
      writer: _RecordingWriter(),
      resolveIdentity: (account) async {
        attempts++;
        if (attempts == 1) throw StateError('fixture identity offline');
        return direct.registerOrResolve(
          account,
          expectedOwnerAccountId: _owner,
          retryAuthentication: false,
        );
      },
    );

    expect(find.text('无法解析该 AI 档案；请重新选择或稍后重试。'), findsOneWidget);
    expect(find.text('reef/chat/model-v1'), findsNothing);
    expect(_key('model-hub-identity-retry'), findsOneWidget);

    await tester.tap(_key('model-hub-identity-retry'));
    await tester.pumpAndSettle();
    expect(find.text('reef/chat/model-v1'), findsOneWidget);
    expect(find.text('无法解析该 AI 档案；请重新选择或稍后重试。'), findsNothing);
    expect(attempts, 2);
  });

  testWidgets('blank or padded model text cannot submit a binding', (
    tester,
  ) async {
    final writer = _RecordingWriter();
    await _pump(tester, writer: writer);
    await _goToText(tester);
    await _selectProvider(
      tester,
      key: 'text-binding-provider-select',
      label: '聊天服务 · chat-provider',
    );
    await tester.enterText(_key('text-binding-model'), '  ');
    await tester.pumpAndSettle();
    expect(
      tester.widget<FilledButton>(_key('text-binding-save')).onPressed,
      isNull,
    );
    await tester.enterText(_key('text-binding-model'), ' padded ');
    await tester.pumpAndSettle();
    expect(
      tester.widget<FilledButton>(_key('text-binding-save')).onPressed,
      isNull,
    );
    expect(writer.calls, isEmpty);
  });
}
