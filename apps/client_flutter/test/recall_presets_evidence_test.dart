import 'dart:io';
import 'dart:ui' as ui;

import 'package:client_flutter/features/ai_config/owner_recall_authorization_section.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/owner_recall_authorization_api.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// Registers a CJK font so the evidence goldens render readable owner text.
/// Absent on non-Windows runners, where the golden test is skipped.
Future<bool> _loadCjkFont() async {
  const candidates = [
    r'C:\Windows\Fonts\msyh.ttc',
    r'C:\Windows\Fonts\simhei.ttf',
  ];
  for (final path in candidates) {
    final file = File(path);
    if (!file.existsSync()) continue;
    final bytes = await file.readAsBytes();
    final loader = FontLoader('Roboto')
      ..addFont(Future.value(ByteData.sublistView(bytes)));
    await loader.load();
    return true;
  }
  return false;
}

class _EvidenceConnection extends HostConnection {
  _EvidenceConnection() : super(Uri.parse('http://fixture.invalid'), 'fixture');

  @override
  Future<Map<String, Object?>> request(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
    bool allowEmptySuccess = false,
  }) async => {
    'revision': 0,
    'enabled': true,
    'preset': 'safe',
    'defaults': false,
    'updatedAt': '2026-12-14T00:00:00.000Z',
  };
}

void main() {
  late bool fontReady;

  setUpAll(() async {
    fontReady = await _loadCjkFont();
  });

  Future<void> pumpEvidence(WidgetTester tester, Widget body) async {
    tester.view.physicalSize = const ui.Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(brightness: Brightness.light, useMaterial3: true),
        home: Scaffold(
          appBar: AppBar(title: const Text('AI 设置')),
          body: ListView(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            children: [body],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('before: baseline main has no preset selector', (tester) async {
    if (!fontReady) return;
    await pumpEvidence(
      tester,
      const Card(
        key: Key('recall-auth-card'),
        margin: EdgeInsets.symmetric(vertical: 8),
        child: ListTile(
          title: Text('允许该 AI 检索我的历史与记忆'),
          subtitle: Text('已开启：基线 main 只有开关，没有档位选择'),
        ),
      ),
    );
    await expectLater(
      find.byType(MaterialApp),
      matchesGoldenFile('../evidence/recall-presets-before.png'),
    );
  });

  testWidgets('after: three short-named tiers with the safe default', (
    tester,
  ) async {
    if (!fontReady) return;
    await pumpEvidence(
      tester,
      OwnerRecallAuthorizationSection(
        api: OwnerRecallAuthorizationApi(_EvidenceConnection()),
        profile: 'profile-a',
        aiLabel: '小鲸',
        isCurrent: () => true,
        canContactHost: () => true,
      ),
    );
    await expectLater(
      find.byType(MaterialApp),
      matchesGoldenFile('../evidence/recall-presets-after.png'),
    );
  });
}
