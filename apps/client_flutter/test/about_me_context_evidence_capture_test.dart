import 'dart:io';

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/companion/about_me_screen.dart';
import 'package:client_flutter/net/companion_api.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

Map<String, Object?> _profileJson() => {
  'revision': 1,
  'updatedAt': '2026-12-14T00:00:00.000Z',
  'profile': {
    'addressTerm': '小鲸',
    'birthday': '06-15',
    'likes': '热牛奶',
    'taboos': '不说教',
    'routine': '早睡',
    'importantDays': <Object?>[],
    'timezoneOffsetMinutes': 480,
  },
};

Map<String, Object?> _contextJson({required bool enabled}) => {
  'revision': enabled ? 0 : 2,
  'enabled': enabled,
  'defaults': enabled,
  'updatedAt': enabled ? null : '2026-12-14T00:00:00.000Z',
};

/// Read-only evidence connection: it answers the two about-me GETs and refuses
/// every write, so a capture can never mutate host state.
class _EvidenceConnection extends HostConnection {
  _EvidenceConnection({required this.enabled})
    : super(Uri.parse('http://fixture.invalid'), 'fixture');

  final bool enabled;

  @override
  Future<Map<String, Object?>> request(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
    bool allowEmptySuccess = false,
  }) async {
    if (method != 'GET') {
      throw StateError('evidence capture does not write');
    }
    if (path.endsWith('/about-me-context')) {
      return _contextJson(enabled: enabled);
    }
    if (path.endsWith('/about-me')) {
      return _profileJson();
    }
    throw StateError('unexpected GET $path');
  }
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

/// The app theme with every text style pinned to the loaded CJK family, so the
/// dialog title/content resolve to the same font as the page body in the
/// headless renderer. Glyphs are identical to the page text; only the family
/// resolution is made explicit for the capture.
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

Future<void> _pump(WidgetTester tester, _EvidenceConnection connection) async {
  await _loadFont();
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    RepaintBoundary(
      key: const Key('about-me-context-evidence'),
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: _evidenceTheme(),
        home: AboutMeScreen(
          api: CompanionApi(connection),
          aiAccountId: 'ai-1',
          aiDisplayName: '小鲸',
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  const capture = bool.fromEnvironment('ABOUT_ME_CAPTURE');

  testWidgets('about-me context switch card 390x844 light', (tester) async {
    final connection = _EvidenceConnection(enabled: true);
    addTearDown(connection.close);
    await _pump(tester, connection);
    expect(tester.takeException(), isNull);
    await expectLater(
      find.byKey(const Key('about-me-context-evidence')),
      matchesGoldenFile(
        '../evidence/about-me-context/after/about-me-switch-card.png',
      ),
    );
  }, skip: !capture);

  testWidgets('about-me context disclosure dialog 390x844 light', (
    tester,
  ) async {
    final connection = _EvidenceConnection(enabled: false);
    addTearDown(connection.close);
    await _pump(tester, connection);
    await tester.tap(find.byKey(const Key('about-me-context-switch')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('about-me-context-disclosure')), findsOneWidget);
    expect(tester.takeException(), isNull);
    await expectLater(
      find.byKey(const Key('about-me-context-evidence')),
      matchesGoldenFile(
        '../evidence/about-me-context/after/about-me-disclosure.png',
      ),
    );
  }, skip: !capture);
}
