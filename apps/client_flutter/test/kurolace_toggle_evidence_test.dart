import 'dart:io';

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/ai_config/owner_auto_memory_section.dart';
import 'package:client_flutter/features/ai_config/owner_semantic_memory_section.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/owner_auto_memory_api.dart';
import 'package:client_flutter/net/owner_semantic_memory_api.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _target = {
  'providerId': 'fixture-provider',
  'model': 'fixture-model',
  'origin': 'https://provider.example.invalid:8443',
  'token': 'target-token-A',
};

Map<String, Object?> _settings() => {
  'revision': 1,
  'enabled': true,
  'target': _target,
};

Map<String, Object?> _entries() => {
  'revision': 1,
  'maxEntries': 50,
  'entries': [
    {
      'id': 'mem-a',
      'text': '记住我喜欢桂花',
      'tier': 't0',
      'status': 'active',
      'createdAt': '2026-01-01T09:00:00.000Z',
    },
    {
      'id': 'mem-b',
      'text': '我最近睡得很晚',
      'tier': 't1',
      'status': 'pending',
      'createdAt': '2026-01-01T09:01:00.000Z',
    },
  ],
};

Map<String, Object?> _privateEntries() => {
  'revision': 1,
  'maxEntries': 50,
  'entries': [
    {
      'id': 'mem-private',
      'text': '记住私密旧账',
      'tier': 't2',
      'status': 'active',
      'createdAt': '2026-01-01T09:02:00.000Z',
    },
  ],
};

class _EvidenceConnection extends HostConnection {
  _EvidenceConnection() : super(Uri.parse('http://fixture.invalid'), 'fixture');

  String _profileOf(String path) => path.split('/')[4];

  @override
  Future<Map<String, Object?>> getBoundedJson(
    String path, {
    required int maxResponseBytes,
    HostReadCancellation? cancellation,
  }) async {
    final profile = _profileOf(path);
    expect(profile, 'profile-a');
    return path.endsWith('/owner-auto-memory/settings')
        ? _settings()
        : path.endsWith('/owner-auto-memory/semantic')
        ? {
            'revision': 0,
            'semanticEnabled': false,
            'defaults': true,
            'updatedAt': null,
          }
        : path.endsWith('/owner-auto-memory/private')
        ? _privateEntries()
        : _entries();
  }

  @override
  Future<Map<String, Object?>> request(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
    bool allowEmptySuccess = false,
  }) async => throw StateError('evidence capture does not write');
}

Future<void> _loadFont() async {
  final font = File('${Platform.environment['WINDIR']}/Fonts/msyh.ttc');
  if (!font.existsSync()) return;
  final bytes = font.readAsBytesSync();
  final iconFont = File(
    '${Platform.environment['FLUTTER_ROOT']}/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
  );
  if (iconFont.existsSync()) {
    await (FontLoader('MaterialIcons')..addFont(
          Future.value(ByteData.sublistView(iconFont.readAsBytesSync())),
        ))
        .load();
  }
  for (final family in ['Ahem', 'Roboto']) {
    await (FontLoader(
      family,
    )..addFont(Future.value(ByteData.sublistView(bytes)))).load();
  }
}

void main() {
  const capture = bool.fromEnvironment('KURO_CAPTURE');
  const baseline = bool.fromEnvironment('KURO_BASELINE');
  testWidgets('Kurolace semantic retrieval switch 390x844 light', (
    tester,
  ) async {
    await _loadFont();
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final connection = _EvidenceConnection();
    addTearDown(connection.close);
    final scroll = ScrollController();
    addTearDown(scroll.dispose);
    const boundary = Key('kurolace-evidence');
    await tester.pumpWidget(
      RepaintBoundary(
        key: boundary,
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: buildAppTheme(Brightness.light),
          home: Scaffold(
            body: SafeArea(
              child: SingleChildScrollView(
                controller: scroll,
                padding: const EdgeInsets.all(16),
                child: Column(
                  children: [
                    OwnerAutoMemorySection(
                      api: OwnerAutoMemoryApi(connection),
                      profile: 'profile-a',
                      aiLabel: '示例 A',
                      isCurrent: () => true,
                      canContactHost: () => true,
                    ),
                    if (!baseline)
                      OwnerSemanticMemorySection(
                        api: OwnerSemanticMemoryApi(connection),
                        profile: 'profile-a',
                        aiLabel: '示例 A',
                        isCurrent: () => true,
                        canContactHost: () => true,
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('auto-memory-read')));
    if (!baseline) {
      await tester.ensureVisible(
        find.byKey(const Key('auto-memory-semantic-read')),
      );
      await tester.tap(find.byKey(const Key('auto-memory-semantic-read')));
    }
    await tester.pumpAndSettle();
    scroll.jumpTo(scroll.position.maxScrollExtent);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await expectLater(
      find.byKey(boundary),
      matchesGoldenFile(
        baseline
            ? '../evidence/kurolace-toggle-before.png'
            : '../evidence/kurolace-toggle-after.png',
      ),
    );
  }, skip: !capture);
}
