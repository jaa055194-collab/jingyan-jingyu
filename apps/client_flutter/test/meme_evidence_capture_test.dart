import 'dart:io';

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/companion/companion_home_screen.dart';
import 'package:client_flutter/features/companion/owner_meme_screen.dart';
import 'package:client_flutter/net/companion_api.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/own_ai_api.dart';
import 'package:client_flutter/net/owner_meme_api.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// Read-only evidence connection for the meme page.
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
  }) async {
    if (method != 'GET') throw StateError('evidence capture does not write');
    return {
      'available': true,
      'dailyCap': 2,
      'dailyUses': 1,
      'items': [
        {
          'memeId': 'm-1',
          'triggerTerms': '桂花, 秋天',
          'semanticDescription': '用户喜欢桂花',
          'responseTemplate': '你说过喜欢桂花。',
          'sourceAt': '2026-01-01T00:00:00.000Z',
          'enabled': true,
          'revision': 1,
          'cooldownMinutes': 720,
          'lastUsedAt': '2026-01-02T00:00:00.000Z',
          'nextEligibleAt': '2026-01-02T12:00:00.000Z',
          'reason': 'cooldown',
          'eligible': false,
        },
        {
          'memeId': 'm-2',
          'triggerTerms': '年糕',
          'semanticDescription': '猫的名字',
          'responseTemplate': '年糕今天怎么样？',
          'sourceAt': '2026-01-01T00:00:00.000Z',
          'enabled': false,
          'revision': 0,
          'cooldownMinutes': 720,
          'lastUsedAt': null,
          'nextEligibleAt': null,
          'reason': 'disabled',
          'eligible': false,
        },
      ],
    };
  }
}

Future<void> _loadFont() async {
  final font = File('${Platform.environment['WINDIR']}/Fonts/msyh.ttc');
  if (!font.existsSync()) return;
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
    )..addFont(Future.value(ByteData.sublistView(font.readAsBytesSync()))))
        .load();
  }
}

ThemeData _evidenceTheme() {
  final base = buildAppTheme(Brightness.light);
  return base.copyWith(
    textTheme: base.textTheme.apply(fontFamily: 'Roboto'),
    dialogTheme: base.dialogTheme.copyWith(
      titleTextStyle: base.dialogTheme.titleTextStyle?.copyWith(
        fontFamily: 'Roboto',
      ),
      contentTextStyle: base.dialogTheme.contentTextStyle?.copyWith(
        fontFamily: 'Roboto',
      ),
    ),
  );
}

Future<void> _pump(WidgetTester tester, Widget home) async {
  await _loadFont();
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    RepaintBoundary(
      key: const Key('meme-evidence'),
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: _evidenceTheme(),
        home: home,
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  const capture = bool.fromEnvironment('MEME_CAPTURE');

  testWidgets('companion home with the meme library entry', (tester) async {
    final connection = _EvidenceConnection();
    addTearDown(connection.close);
    await _pump(
      tester,
      CompanionHomeScreen(
        api: CompanionApi(connection),
        loadOwnedAi: () async => const [
          OwnedAiAccount(accountId: 'ai-1', displayName: '小鲸', disabled: false),
        ],
      ),
    );
    expect(find.byKey(const Key('open-owner-meme')), findsOneWidget);
    expect(tester.takeException(), isNull);
    await expectLater(
      find.byKey(const Key('meme-evidence')),
      matchesGoldenFile('../evidence/meme-library/after/companion-home-entry.png'),
    );
  }, skip: !capture);

  testWidgets('owner meme page', (tester) async {
    final connection = _EvidenceConnection();
    addTearDown(connection.close);
    await _pump(
      tester,
      OwnerMemeScreen(
        api: OwnerMemeApi(connection),
        aiAccountId: 'ai-1',
        aiDisplayName: '小鲸',
      ),
    );
    expect(find.byKey(const Key('owner-meme-body')), findsOneWidget);
    expect(tester.takeException(), isNull);
    await expectLater(
      find.byKey(const Key('meme-evidence')),
      matchesGoldenFile('../evidence/meme-library/after/owner-meme.png'),
    );
  }, skip: !capture);
}
