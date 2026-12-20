// R3/M4 Before/After evidence driver (shared, byte-identical in wt-base and
// wt-p1): renders the production `SearchScreen` through the real `SearchApi`
// and a read-only synthetic `HostConnection` answering GET /search.
//
// These are real Flutter widget renders (`matchesGoldenFile`), not device or
// real-host screenshots. Capture only writes PNGs with `--update-goldens`:
//
//   flutter test --no-pub --update-goldens `
//     --dart-define=SEARCH_M4_CAPTURE=true test/search_m4_evidence_test.dart
//
// The same driver/fixture runs on the baseline main worktree (wt-base) and on
// the M4 branch (wt-p1); only the output directory differs. See
// evidence/r3/batch2/M4/README.md.
import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/search/search_screen.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/search_api.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:material_ui/material_ui.dart';

const String _conversationId = 'conv-1';

Map<String, Object?> _hit({
  required String messageId,
  required int seq,
  required String senderId,
  required String text,
  required String sentAt,
  required String mode,
}) => {
  'conversationId': _conversationId,
  'messageId': messageId,
  'seq': seq,
  'senderId': senderId,
  'kind': 'text',
  'body': {'text': text},
  'sentAt': sentAt,
  'mode': mode,
};

final List<Map<String, Object?>> _firstPage = [
  _hit(
    messageId: 'msg-4180',
    seq: 4180,
    senderId: 'acc-2',
    text: '凌晨三点，第一次写下“鲸落”。',
    sentAt: '2026-11-14T09:00:00.000Z',
    mode: 'blind',
  ),
  _hit(
    messageId: 'msg-4192',
    seq: 4192,
    senderId: 'acc-2',
    text: '鲸落不是代号，是这段历史的名字。',
    sentAt: '2026-11-14T09:12:00.000Z',
    mode: 'blind',
  ),
  _hit(
    messageId: 'msg-4207',
    seq: 4207,
    senderId: 'acc-7',
    text: '把“鲸落”记在第五百条之后。',
    sentAt: '2026-11-14T09:27:00.000Z',
    mode: 'scan',
  ),
];

final List<Map<String, Object?>> _secondPage = [
  _hit(
    messageId: 'msg-4231',
    seq: 4231,
    senderId: 'acc-2',
    text: '鲸落之后，还会有新的潮汐。',
    sentAt: '2026-11-14T09:51:00.000Z',
    mode: 'blind',
  ),
  _hit(
    messageId: 'msg-4250',
    seq: 4250,
    senderId: 'acc-9',
    text: '最后一条“鲸落”记在四千二百五十条。',
    sentAt: '2026-11-14T10:10:00.000Z',
    mode: 'scan',
  ),
];

final String _nextCursor = base64Url.encode(
  utf8.encode(
    jsonEncode({
      'v': 1,
      'p': 'blind',
      'c': _conversationId,
      'a': 4207,
      'q': '鲸落',
      's': null,
      'k': null,
      'f': null,
      't': null,
    }),
  ),
);

/// Read-only synthetic host for the shared message fixture.
///
/// * Legacy request (no `paged`, baseline shape) → first three hits in the old
///   `{hits}` envelope; the old client cannot tell the result is truncated.
/// * Paged request (`paged=1`) → first three hits with `hasMore` + cursor, then
///   the last two on that cursor with `hasMore: false`.
class _SyntheticSearchHost extends HostConnection {
  _SyntheticSearchHost()
    : super(Uri.parse('http://fixture.invalid'), 'fixture');

  @override
  Future<Map<String, Object?>> request(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
    bool allowEmptySuccess = false,
  }) async {
    if (method != 'GET' || path != Routes.search) {
      throw StateError('synthetic evidence host only answers GET /search');
    }
    if (query?['paged'] != '1') {
      return {'hits': _firstPage};
    }
    final cursor = query?['cursor'];
    if (cursor == null) {
      return {'hits': _firstPage, 'hasMore': true, 'nextCursor': _nextCursor};
    }
    if (cursor == _nextCursor) {
      return {'hits': _secondPage, 'hasMore': false};
    }
    throw const HostRequestException(
      Failure(FailureCode.invalidArgument, 'bad cursor'),
    );
  }
}

Future<bool> _loadFonts() async {
  final font = File('${Platform.environment['WINDIR']}/Fonts/msyh.ttc');
  if (!font.existsSync()) return false;
  final bytes = font.readAsBytesSync();
  final flutterRoot = Platform.environment['FLUTTER_ROOT'];
  if (flutterRoot != null && flutterRoot.isNotEmpty) {
    for (final name in [
      'materialicons-regular.otf',
      'MaterialIcons-Regular.otf',
    ]) {
      final iconFont = File(
        '$flutterRoot/bin/cache/artifacts/material_fonts/$name',
      );
      if (iconFont.existsSync()) {
        await (FontLoader('MaterialIcons')..addFont(
              Future.value(ByteData.sublistView(iconFont.readAsBytesSync())),
            ))
            .load();
        break;
      }
    }
  }
  for (final family in ['Ahem', 'Roboto']) {
    await (FontLoader(
      family,
    )..addFont(Future.value(ByteData.sublistView(bytes)))).load();
  }
  return true;
}

ThemeData _evidenceTheme(Brightness brightness) {
  final base = buildAppTheme(brightness);
  return base.copyWith(textTheme: base.textTheme.apply(fontFamily: 'Roboto'));
}

Future<void> _pump(
  WidgetTester tester,
  _SyntheticSearchHost host, {
  required Size size,
  required Brightness brightness,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  addTearDown(host.close);
  await tester.pumpWidget(
    RepaintBoundary(
      key: const Key('search-evidence'),
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: _evidenceTheme(brightness),
        home: SearchScreen(search: SearchApi(host).searchMessages, pageSize: 3),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _search(WidgetTester tester, String query) async {
  await tester.enterText(find.byKey(const Key('search-query')), query);
  await tester.tap(find.byKey(const Key('search-submit')));
  await tester.pumpAndSettle();
}

void main() {
  const capture = bool.fromEnvironment('SEARCH_M4_CAPTURE');
  const after = bool.fromEnvironment('SEARCH_M4_AFTER');
  final side = after ? 'after' : 'before';
  late bool fontReady;
  setUpAll(() async {
    fontReady = await _loadFonts();
  });

  for (final (name, size, brightness) in [
    ('390x844-light', const Size(390, 844), Brightness.light),
    ('1280x960-dark', const Size(1280, 960), Brightness.dark),
  ]) {
    testWidgets('first page with truncation: $name', (tester) async {
      expect(fontReady, isTrue, reason: '需要 Windows 的 msyh.ttc 字体');
      await _pump(
        tester,
        _SyntheticSearchHost(),
        size: size,
        brightness: brightness,
      );
      await _search(tester, '鲸落');
      expect(find.textContaining('命中 3 条'), findsOneWidget);
      expect(find.byKey(const Key('search-hit-msg-4180')), findsOneWidget);
      expect(find.byKey(const Key('search-truncated')), findsOneWidget);
      expect(find.byKey(const Key('search-continue')), findsOneWidget);
      expect(tester.takeException(), isNull);
      await expectLater(
        find.byKey(const Key('search-evidence')),
        matchesGoldenFile(
          '../evidence/r3/batch2/M4/$side/search-first-page-$name.png',
        ),
      );
    }, skip: !capture);
  }
}
