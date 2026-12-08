import 'dart:io';

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/group_tools/group_ai_settings_screen.dart';
import 'package:client_flutter/net/group_ai_api.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

GroupAiSettings _settings() => const GroupAiSettings(
  dailyCap: 10,
  maxPerRound: 2,
  minIntervalSeconds: 30,
  autonomousInterjection: false,
  interjectionGapSeconds: 600,
  hosting: false,
);

ThemeData _theme(Brightness brightness) {
  final base = buildAppTheme(brightness);
  return base.copyWith(
    textTheme: base.textTheme.apply(fontFamily: 'Ahem'),
    primaryTextTheme: base.primaryTextTheme.apply(fontFamily: 'Ahem'),
  );
}

void main() {
  setUpAll(() async {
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
  });

  testWidgets('capture group AI mute controls after', (tester) async {
    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        theme: _theme(Brightness.light),
        home: RepaintBoundary(
          key: const Key('decision-group-ai-mute-capture'),
          child: GroupAiSettingsScreen(
            conversationId: 'group-1',
            canEdit: true,
            loadSettings: () async => GroupAiSettingsLoaded(_settings()),
            saveSettings: ({required baseline, required draft}) async =>
                GroupAiSettingsSaved(_settings()),
            readMuted: (_) async => true,
            setMuted: (_, {required muted}) async =>
                const GroupAiMutationAccepted(),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.byKey(const Key('group-ai-mute-account-id')),
      240,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.enterText(
      find.byKey(const Key('group-ai-mute-account-id')),
      'ai-member',
    );
    await tester.tap(find.byKey(const Key('group-ai-mute-read')));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.byKey(const Key('group-ai-save')),
      240,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    await expectLater(
      find.byKey(const Key('decision-group-ai-mute-capture')),
      matchesGoldenFile('group-ai-mute-after-390x844-light.png'),
    );
  });
}
