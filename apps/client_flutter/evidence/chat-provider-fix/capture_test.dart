import 'dart:io';

import 'package:client_flutter/features/ai_config/ai_config_editor.dart';
import 'package:client_flutter/features/ai_config/owner_social_level_section.dart';
import 'package:client_flutter/net/ai_config_write_api.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/owner_social_level_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/services.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

const _phase = String.fromEnvironment('CAPTURE_PHASE', defaultValue: 'after');

Future<void> _show(WidgetTester tester, Key key) async {
  await tester.scrollUntilVisible(
    find.byKey(key),
    250,
    scrollable: find.byType(Scrollable).first,
  );
  await tester.pumpAndSettle();
}

Future<void> _capture(WidgetTester tester, String name) {
  return expectLater(
    find.byKey(const Key('chat-provider-capture')),
    matchesGoldenFile('$name-$_phase-390x844-light.png'),
  );
}

class _ProviderBoundary extends HostConnection {
  _ProviderBoundary()
    : super(Uri.parse('https://host.example.test'), 'synthetic');

  final requests = <String>[];

  @override
  Future<Map<String, Object?>> request(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
    bool allowEmptySuccess = false,
  }) async {
    requests.add('$method $path');
    if (method == 'POST') {
      return {
        'id': 'prov-current-host',
        'name': 'DeepSeek',
        'base_url': 'https://provider.example/v1',
        'key_mask': '****abcd',
        'enabled': true,
        'capabilities': ['chat'],
        'kind': 'cloud',
      };
    }
    return {
      'owner_id': 'owner',
      'ai_profile_id': 'profile',
      'capability': 'chat',
      'provider_id': 'prov-current-host',
      'model': 'deepseek-chat',
    };
  }
}

class _SocialBoundary extends HostConnection {
  _SocialBoundary()
    : super(Uri.parse('https://host.example.test'), 'synthetic');

  @override
  Future<Map<String, Object?>> requestBoundedObject(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    required int maxResponseBytes,
    required int expectedStatus,
    HostReadCancellation? cancellation,
  }) {
    throw const HostRequestException(
      Failure(FailureCode.notFound, 'private detail'),
    );
  }
}

void main() {
  setUpAll(() async {
    const fonts = [
      ('Ahem', String.fromEnvironment('CAPTURE_CJK_FONT')),
      ('MaterialIcons', String.fromEnvironment('CAPTURE_ICON_FONT')),
    ];
    for (final (family, path) in fonts) {
      final bytes = File(path).readAsBytesSync();
      await (FontLoader(
        family,
      )..addFont(Future.value(ByteData.sublistView(bytes)))).load();
    }
  });

  testWidgets('provider create and binding autofill', (tester) async {
    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final connection = _ProviderBoundary();
    addTearDown(connection.close);
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.light(useMaterial3: true),
        home: RepaintBoundary(
          key: const Key('chat-provider-capture'),
          child: AiConfigEditor(
            writer: AiConfigWriteApi(connection, retryAuthentication: false),
            resolveProfileId: (_) async => 'profile',
            ownedAiAccountIds: const ['ai-1'],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    Future<void> enter(Key key, String value) async {
      await _show(tester, key);
      await tester.enterText(find.byKey(key), value);
      await tester.pumpAndSettle();
    }

    await enter(const Key('provider-name'), 'DeepSeek');
    await enter(const Key('provider-base-url'), 'https://provider.example/v1');
    await enter(const Key('provider-api-key'), 'synthetic-api-key');
    await _show(tester, const Key('provider-create'));
    await tester.tap(find.byKey(const Key('provider-create')));
    await tester.pumpAndSettle();
    await _show(tester, const Key('binding-provider'));
    expect(connection.requests, ['POST /api/v1/model-providers']);
    await _capture(tester, 'provider-create');
  });

  testWidgets('missing AI social level error', (tester) async {
    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final boundary = _SocialBoundary();
    addTearDown(boundary.close);
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.light(useMaterial3: true),
        home: Scaffold(
          body: RepaintBoundary(
            key: const Key('chat-provider-capture'),
            child: ListView(
              children: [
                OwnerSocialLevelSection(
                  api: OwnerSocialLevelApi(boundary),
                  profileId: 'reef-ai',
                  isCurrent: () => true,
                  canContactHost: () => true,
                  onSaved: () {},
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.byKey(const Key('owner-social-level-read')));
    await tester.pumpAndSettle();
    expect(find.textContaining('private detail'), findsNothing);
    await _capture(tester, 'social-level-refused');
  });
}
