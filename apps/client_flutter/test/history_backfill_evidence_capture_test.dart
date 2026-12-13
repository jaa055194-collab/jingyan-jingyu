import 'dart:io';

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/companion/companion_home_screen.dart';
import 'package:client_flutter/features/companion/history_backfill_screen.dart';
import 'package:client_flutter/net/companion_api.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/own_ai_api.dart';
import 'package:client_flutter/net/owner_history_backfill_api.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

Map<String, Object?> _unconfigured() => const {
  'configured': false,
  'consumed': false,
  'revision': 0,
  'rangeDays': null,
  'maxMessages': null,
  'maxBytes': null,
  'createdAt': null,
  'consumedAt': null,
  'targetMatches': false,
};

Map<String, Object?> _consumed() => const {
  'configured': true,
  'consumed': true,
  'revision': 2,
  'rangeDays': 7,
  'maxMessages': 50,
  'maxBytes': 4096,
  'createdAt': '2026-12-14T00:00:00.000Z',
  'consumedAt': '2026-12-14T00:01:00.000Z',
  'targetMatches': true,
};

Map<String, Object?> _estimate({int? rangeDays = 7, int messages = 12}) => {
  'messages': messages,
  'storedBytes': 4096,
  'approxBytes': 3072,
  'magnitude': 'small',
  'rangeDays': rangeDays,
  'maxMessages': 50,
  'maxBytes': 4096,
};

/// Read-only evidence connection: it answers the two backfill GET/POST shapes
/// used by the captures and refuses every mutation.
class _EvidenceConnection extends HostConnection {
  _EvidenceConnection({required this.consumed})
    : super(Uri.parse('http://fixture.invalid'), 'fixture');

  final bool consumed;

  @override
  Future<Map<String, Object?>> request(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
    bool allowEmptySuccess = false,
  }) async {
    if (method == 'GET') return consumed ? _consumed() : _unconfigured();
    if (method != 'POST') throw StateError('unexpected method');
    if (body?['action'] != 'estimate') {
      throw StateError('evidence capture does not write');
    }
    return _estimate(rangeDays: body?['rangeDays'] as int?);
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

Future<void> _setViewport(WidgetTester tester) async {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

Future<void> _pumpScreen(
  WidgetTester tester,
  Widget home, {
  required Key boundary,
}) async {
  await _loadFont();
  await _setViewport(tester);
  await tester.pumpWidget(
    RepaintBoundary(
      key: boundary,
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
  const capture = bool.fromEnvironment('HISTORY_BACKFILL_CAPTURE');

  testWidgets('companion home with the history backfill entry', (tester) async {
    final connection = _EvidenceConnection(consumed: false);
    addTearDown(connection.close);
    await _pumpScreen(
      tester,
      CompanionHomeScreen(
        api: CompanionApi(connection),
        loadOwnedAi: () async => const [
          OwnedAiAccount(accountId: 'ai-1', displayName: '小鲸', disabled: false),
        ],
      ),
      boundary: const Key('history-backfill-evidence'),
    );
    expect(find.byKey(const Key('open-history-backfill')), findsOneWidget);
    expect(tester.takeException(), isNull);
    await expectLater(
      find.byKey(const Key('history-backfill-evidence')),
      matchesGoldenFile(
        '../evidence/history-backfill/after/companion-home-entry.png',
      ),
    );
  }, skip: !capture);

  testWidgets('history backfill authorization form', (tester) async {
    final connection = _EvidenceConnection(consumed: false);
    addTearDown(connection.close);
    await _pumpScreen(
      tester,
      HistoryBackfillScreen(
        api: OwnerHistoryBackfillApi(connection),
        aiAccountId: 'ai-1',
        aiDisplayName: '小鲸',
      ),
      boundary: const Key('history-backfill-evidence'),
    );
    expect(find.byKey(const Key('history-backfill-estimate')), findsOneWidget);
    expect(tester.takeException(), isNull);
    await expectLater(
      find.byKey(const Key('history-backfill-evidence')),
      matchesGoldenFile('../evidence/history-backfill/after/backfill-form.png'),
    );
  }, skip: !capture);

  testWidgets('history backfill all-history second confirmation', (
    tester,
  ) async {
    final connection = _EvidenceConnection(consumed: false);
    addTearDown(connection.close);
    await _pumpScreen(
      tester,
      HistoryBackfillScreen(
        api: OwnerHistoryBackfillApi(connection),
        aiAccountId: 'ai-1',
        aiDisplayName: '小鲸',
      ),
      boundary: const Key('history-backfill-evidence'),
    );
    await tester.tap(find.byKey(const Key('history-backfill-range-all')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('history-backfill-create')));
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const Key('history-backfill-disclosure-confirm')),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const Key('history-backfill-all-confirm')),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
    await expectLater(
      find.byKey(const Key('history-backfill-evidence')),
      matchesGoldenFile(
        '../evidence/history-backfill/after/backfill-all-confirm.png',
      ),
    );
  }, skip: !capture);

  testWidgets('history backfill used state', (tester) async {
    final connection = _EvidenceConnection(consumed: true);
    addTearDown(connection.close);
    await _pumpScreen(
      tester,
      HistoryBackfillScreen(
        api: OwnerHistoryBackfillApi(connection),
        aiAccountId: 'ai-1',
        aiDisplayName: '小鲸',
      ),
      boundary: const Key('history-backfill-evidence'),
    );
    expect(find.text('已用（一次性）'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await expectLater(
      find.byKey(const Key('history-backfill-evidence')),
      matchesGoldenFile(
        '../evidence/history-backfill/after/backfill-consumed.png',
      ),
    );
  }, skip: !capture);
}
