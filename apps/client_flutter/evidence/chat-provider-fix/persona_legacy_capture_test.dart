import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/features/ai_config/persona_v2_card.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const phase = String.fromEnvironment('CAPTURE_PHASE', defaultValue: 'before');

Map<String, Object?> legacyCard() => {
  'p0': {'name': 'Nora'},
  'p1': {'tone': 'gentle'},
  'p2': {'mood': 'calm'},
};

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

  testWidgets('legacy persona card is displayed as a saved document', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.light(useMaterial3: true),
        home: Scaffold(
          body: RepaintBoundary(
            key: const Key('chat-provider-capture'),
            child: ListView(
              children: [
                PersonaV2Card(
                  aiLabel: '示例 AI',
                  load: () async =>
                      phase == 'before' ? null : jsonEncode(legacyCard()),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await expectLater(
      find.byKey(const Key('chat-provider-capture')),
      matchesGoldenFile('persona-legacy-$phase-390x844-light.png'),
    );
  });
}
