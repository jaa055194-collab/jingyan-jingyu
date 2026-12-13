import 'dart:io';

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/ai_config/owner_history_context_section.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/owner_history_context_api.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

Map<String, Object?> _json({required bool enabled}) => {
  'revision': enabled ? 0 : 2,
  'enabled': enabled,
  'defaults': enabled,
  'updatedAt': enabled ? null : '2026-12-14T00:00:00.000Z',
};

/// Read-only evidence connection: it answers the settings GET and refuses every
/// write, so a capture can never mutate host state.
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
    if (method != 'GET') throw StateError('evidence capture does not write');
    if (!path.endsWith('/owner-history-context')) {
      throw StateError('unexpected GET $path');
    }
    return _json(enabled: enabled);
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
      key: const Key('history-context-evidence'),
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: _evidenceTheme(),
        home: Scaffold(
          body: Padding(
            padding: const EdgeInsets.all(16),
            child: OwnerHistoryContextSection(
              api: OwnerHistoryContextApi(connection),
              profile: 'profile-a',
              aiLabel: '小鲸',
              isCurrent: () => true,
              canContactHost: () => true,
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  const capture = bool.fromEnvironment('HISTORY_CONTEXT_CAPTURE');

  testWidgets('history context switch card 390x844 light', (tester) async {
    final connection = _EvidenceConnection(enabled: true);
    addTearDown(connection.close);
    await _pump(tester, connection);
    expect(tester.takeException(), isNull);
    await expectLater(
      find.byKey(const Key('history-context-evidence')),
      matchesGoldenFile(
        '../evidence/history-context/after/history-context-switch.png',
      ),
    );
  }, skip: !capture);

  testWidgets('history context disclosure dialog 390x844 light', (tester) async {
    final connection = _EvidenceConnection(enabled: false);
    addTearDown(connection.close);
    await _pump(tester, connection);
    await tester.tap(find.byKey(const Key('history-context-switch')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('history-context-disclosure')), findsOneWidget);
    expect(tester.takeException(), isNull);
    await expectLater(
      find.byKey(const Key('history-context-evidence')),
      matchesGoldenFile(
        '../evidence/history-context/after/history-context-disclosure.png',
      ),
    );
  }, skip: !capture);
}
