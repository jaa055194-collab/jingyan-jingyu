import 'package:client_flutter/features/ai_config/ai_config_draft_store.dart';
import 'package:client_flutter/features/ai_config/ai_config_editor.dart';
import 'package:client_flutter/net/ai_config_write_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

class _DraftWriter implements AiConfigWriter {
  final List<String> calls = <String>[];
  Map<String, Object?> last = <String, Object?>{};

  ProviderConfigView _view(String name) => ProviderConfigView(
    id: 'prov-9',
    name: name,
    baseUrl: 'https://provider.example/v1',
    keyMask: '****abcd',
    enabled: true,
    capabilities: const <String>['chat'],
  );

  @override
  Future<ProviderConfigView> createProvider({
    required String name,
    required String baseUrl,
    required String apiKey,
    required Set<String> capabilities,
    bool enabled = true,
  }) async {
    calls.add('createProvider');
    last = {
      'name': name,
      'baseUrl': baseUrl,
      'apiKey': apiKey,
      'capabilities': capabilities,
    };
    return _view(name);
  }

  @override
  Future<ProviderConfigView> updateProvider(
    String providerId, {
    String? name,
    String? baseUrl,
    String? apiKey,
    Set<String>? capabilities,
    bool? enabled,
  }) async {
    calls.add('updateProvider');
    last = {'providerId': providerId, 'apiKey': apiKey};
    return _view(name ?? 'P');
  }

  @override
  Future<void> initializePersona(
    String aiProfileId, {
    required Map<String, String> p0,
    required Map<String, String> p1,
    required Map<String, String> p2,
  }) async {
    throw UnimplementedError();
  }

  @override
  Future<void> editPersona(
    String aiProfileId, {
    required int expectedVersion,
    required String reason,
    required Map<String, String?> p0,
    required Map<String, String?> p1,
    required Map<String, String?> p2,
  }) async {
    throw UnimplementedError();
  }

  @override
  Future<void> setChatBinding(
    String aiProfileId, {
    required String providerId,
    required String model,
  }) async {
    calls.add('setChatBinding');
    last = {'profile': aiProfileId, 'providerId': providerId, 'model': model};
  }

  @override
  Future<void> setChatFastBinding(
    String aiProfileId, {
    required String providerId,
    required String model,
  }) async {
    calls.add('setChatFastBinding');
    last = {'profile': aiProfileId, 'providerId': providerId, 'model': model};
  }

  @override
  Future<void> setImageBinding(
    String aiProfileId, {
    required String providerId,
    required String model,
  }) async {
    calls.add('setImageBinding');
    last = {'profile': aiProfileId, 'providerId': providerId, 'model': model};
  }

  @override
  Future<void> configureBudget(
    String aiProfileId, {
    required int dailyTokens,
    required Map<String, int> layerLimits,
    required Map<String, int> capabilityLimits,
    required int offsetMinutes,
  }) async {
    throw UnimplementedError();
  }
}

Future<void> _pump(
  WidgetTester tester,
  _DraftWriter writer, {
  required AiConfigDraftStore drafts,
  List<String> owned = const <String>['ai-1'],
}) async {
  await tester.pumpWidget(
    MaterialApp(
      home: AiConfigEditor(
        writer: writer,
        resolveProfileId: (account) async => 'profile-$account',
        ownedAiAccountIds: owned,
        drafts: drafts,
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _to(WidgetTester tester, Key key) async {
  tester
      .state<ScrollableState>(find.byType(Scrollable).first)
      .position
      .jumpTo(0);
  await tester.pumpAndSettle();
  await tester.scrollUntilVisible(
    find.byKey(key),
    300,
    scrollable: find.byType(Scrollable).first,
  );
  await tester.pumpAndSettle();
}

Future<void> _enter(WidgetTester tester, String key, String text) async {
  await _to(tester, Key(key));
  await tester.enterText(find.byKey(Key(key)), text);
  await tester.pumpAndSettle();
}

Future<String> _text(WidgetTester tester, String key) async {
  await _to(tester, Key(key));
  return tester.widget<TextField>(find.byKey(Key(key))).controller!.text;
}

void main() {
  testWidgets('typed API fields survive leaving and reopening the editor', (
    tester,
  ) async {
    final drafts = AiConfigDraftStore();
    await _pump(tester, _DraftWriter(), drafts: drafts);
    await _enter(tester, 'provider-name', '我的 API');
    await _enter(tester, 'provider-base-url', 'https://draft.example/v1');
    await _enter(tester, 'provider-api-key', 'sk-draft-secret');
    await _enter(tester, 'provider-capabilities', 'chat,vision');

    expect(drafts.read('ai-1')?.baseUrl, 'https://draft.example/v1');

    // Popping the route disposes the editor; reopening it must restore the
    // in-memory draft instead of starting from an empty form.
    await tester.pumpWidget(const MaterialApp(home: SizedBox.shrink()));
    await tester.pumpAndSettle();
    await _pump(tester, _DraftWriter(), drafts: drafts);

    expect(await _text(tester, 'provider-name'), '我的 API');
    expect(
      await _text(tester, 'provider-base-url'),
      'https://draft.example/v1',
    );
    expect(await _text(tester, 'provider-api-key'), 'sk-draft-secret');
    await _to(tester, const Key('provider-api-key'));
    expect(
      tester
          .widget<TextField>(find.byKey(const Key('provider-api-key')))
          .obscureText,
      isTrue,
    );
    expect(await _text(tester, 'provider-capabilities'), 'chat,vision');
  });

  testWidgets('each AI keeps its own unsaved API draft', (tester) async {
    final drafts = AiConfigDraftStore();
    final writer = _DraftWriter();
    await _pump(
      tester,
      writer,
      drafts: drafts,
      owned: const <String>['ai-a', 'ai-b'],
    );
    await _enter(tester, 'provider-base-url', 'https://a.example/v1');
    await _enter(tester, 'provider-api-key', 'key-a');

    tester
        .state<ScrollableState>(find.byType(Scrollable).first)
        .position
        .jumpTo(0);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('ai-config-write-select')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('ai-b').last);
    await tester.pumpAndSettle();
    expect(await _text(tester, 'provider-base-url'), isEmpty);
    expect(await _text(tester, 'provider-api-key'), isEmpty);
    expect(await _text(tester, 'provider-capabilities'), 'chat');

    await _enter(tester, 'provider-base-url', 'https://b.example/v1');
    tester
        .state<ScrollableState>(find.byType(Scrollable).first)
        .position
        .jumpTo(0);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('ai-config-write-select')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('ai-a').last);
    await tester.pumpAndSettle();

    expect(await _text(tester, 'provider-base-url'), 'https://a.example/v1');
    expect(await _text(tester, 'provider-api-key'), 'key-a');
    expect(await _text(tester, 'provider-capabilities'), 'chat');
  });

  testWidgets('saving API fills the binding and clears the typed key', (
    tester,
  ) async {
    final drafts = AiConfigDraftStore();
    final writer = _DraftWriter();
    await _pump(tester, writer, drafts: drafts);
    await _enter(tester, 'provider-base-url', 'https://provider.example/v1');
    await _enter(tester, 'provider-api-key', 'sk-once');
    await _to(tester, const Key('provider-create'));
    await tester.tap(find.byKey(const Key('provider-create')));
    await tester.pumpAndSettle();

    expect(writer.calls, <String>['createProvider']);
    expect(writer.last['apiKey'], 'sk-once');
    expect(await _text(tester, 'binding-provider'), 'prov-9');
    expect(await _text(tester, 'provider-api-key'), isEmpty);
    expect(drafts.read('ai-1')?.providerId, 'prov-9');
    expect(drafts.read('ai-1')?.apiKey, isEmpty);
    expect(find.byKey(const Key('provider-next-step')), findsOneWidget);
    expect(find.textContaining('sk-once'), findsNothing);
  });

  testWidgets('name is optional and capability defaults to chat', (
    tester,
  ) async {
    final drafts = AiConfigDraftStore();
    final writer = _DraftWriter();
    await _pump(tester, writer, drafts: drafts);
    await _enter(tester, 'provider-base-url', 'https://provider.example/v1');
    await _enter(tester, 'provider-api-key', 'sk-default');
    await _to(tester, const Key('provider-create'));
    await tester.tap(find.byKey(const Key('provider-create')));
    await tester.pumpAndSettle();

    expect(writer.last['name'], 'provider.example');
    expect(writer.last['capabilities'], const <String>{'chat'});
  });
}
