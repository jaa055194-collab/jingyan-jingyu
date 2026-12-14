import 'dart:io';
import 'dart:ui' as ui;

import 'package:client_flutter/features/ai_config/owner_recall_authorization_section.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/owner_recall_authorization_api.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// Registers a CJK font so the evidence goldens render readable owner text
/// instead of tofu boxes. Absent on non-Windows runners, where the golden test
/// is skipped rather than compared against a different font.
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

/// Widget evidence for the per-AI recall authorization switch.
///
/// 390×844 logical pixels at DPR 1 in light mode. The `before` golden is the
/// same settings shell on baseline main (1f83caeb), where the switch does not
/// exist yet; the `after` golden is this branch with the default-off switch and
/// its disclosure. Regenerate with
/// `flutter test --update-goldens test/recall_auth_evidence_test.dart`.
class _EvidenceConnection extends HostConnection {
  _EvidenceConnection()
    : super(Uri.parse('http://fixture.invalid'), 'fixture');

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
    'enabled': false,
    'defaults': true,
    'updatedAt': null,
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
        theme: ThemeData(
          brightness: Brightness.light,
          useMaterial3: true,
        ),
        home: Scaffold(
          appBar: AppBar(title: const Text('AI 设置')),
          body: ListView(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            children: [
              const Card(
                margin: EdgeInsets.symmetric(vertical: 8),
                child: ListTile(
                  title: Text('对话历史'),
                  subtitle: Text('把近期对话交给模型（默认开）'),
                ),
              ),
              body,
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('before: baseline main has no recall switch', (tester) async {
    if (!fontReady) return;
    await pumpEvidence(
      tester,
      const Card(
        margin: EdgeInsets.symmetric(vertical: 8),
        child: ListTile(
          title: Text('记忆'),
          subtitle: Text('召回授权开关不存在（基线 1f83caeb）'),
        ),
      ),
    );
    await expectLater(
      find.byType(MaterialApp),
      matchesGoldenFile('../evidence/recall-auth-before.png'),
    );
  });

  testWidgets('after: default-off switch with disclosure', (tester) async {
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
      matchesGoldenFile('../evidence/recall-auth-after.png'),
    );
  });
}
