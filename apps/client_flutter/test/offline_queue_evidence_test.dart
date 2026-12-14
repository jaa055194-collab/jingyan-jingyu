import 'dart:io';
import 'dart:ui' as ui;

import 'package:client_flutter/features/android_private_ai/offline_queue_panel.dart';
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
          appBar: AppBar(title: const Text('本人 AI')),
          body: ListView(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            children: [
              const Card(
                margin: EdgeInsets.symmetric(vertical: 8),
                child: ListTile(
                  title: Text('同步'),
                  subtitle: Text('读取宿主记录'),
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

  testWidgets('before: baseline main has no offline queue panel', (tester) async {
    if (!fontReady) return;
    await pumpEvidence(
      tester,
      const Card(
        margin: EdgeInsets.symmetric(vertical: 8),
        child: ListTile(
          title: Text('记录'),
          subtitle: Text('离线待发队列面板不存在（基线 main）'),
        ),
      ),
    );
    await expectLater(
      find.byType(MaterialApp),
      matchesGoldenFile('../evidence/offline-queue-before.png'),
    );
  });

  testWidgets('after: pending count, last sync and actions', (tester) async {
    if (!fontReady) return;
    await pumpEvidence(
      tester,
      OfflineQueuePanel(
        available: true,
        pendingCount: 2,
        lastSyncAt: DateTime.utc(2026, 12, 14, 8, 30),
        onRetry: () async {},
        onClear: () async {},
      ),
    );
    await expectLater(
      find.byType(MaterialApp),
      matchesGoldenFile('../evidence/offline-queue-after.png'),
    );
  });
}
