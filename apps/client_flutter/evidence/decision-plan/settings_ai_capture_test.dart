import 'dart:io';

import 'package:client_flutter/features/settings/settings_screen.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../../test/ui_test.dart' show TestShellModel;

const _phase = String.fromEnvironment('CAPTURE_PHASE', defaultValue: 'after');

Future<void> _loadFonts() async {
  const cjk = String.fromEnvironment('CAPTURE_CJK_FONT');
  if (cjk.isNotEmpty) {
    final bytes = File(cjk).readAsBytesSync();
    await (FontLoader('Ahem')
          ..addFont(Future.value(ByteData.sublistView(bytes))))
        .load();
  }
  const icons = String.fromEnvironment('CAPTURE_ICON_FONT');
  if (icons.isNotEmpty) {
    final bytes = File(icons).readAsBytesSync();
    await (FontLoader('MaterialIcons')
          ..addFont(Future.value(ByteData.sublistView(bytes))))
        .load();
  }
}

void main() {
  setUpAll(_loadFonts);

  testWidgets('settings AI/voice/meme entries before/after', (tester) async {
    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(
          brightness: Brightness.light,
          useMaterial3: true,
          fontFamily: 'Ahem',
        ),
        home: RepaintBoundary(
          key: const Key('decision-settings-capture'),
          child: Scaffold(
            body: SettingsScreen(model: TestShellModel(), onBack: () {}),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final anchor = _phase == 'after'
        ? find.text('AI 与语音', skipOffstage: false)
        : find.text('创作与陪伴', skipOffstage: false).first;
    await tester.scrollUntilVisible(
      anchor,
      260,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    await expectLater(
      find.byKey(const Key('decision-settings-capture')),
      matchesGoldenFile('settings-ai-$_phase-390x844-light.png'),
    );
  });
}