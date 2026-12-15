// Evidence capture for P2-03/P2-04: a truncated search result and its cursor
// continuation, rendered with the production `SearchScreen` driven through the
// real `SearchApi` and a read-only synthetic `HostConnection`.
//
// These are real Flutter widget renders (`matchesGoldenFile`), not device or
// real-host screenshots. Capture only writes PNGs with `--update-goldens`:
//
//   flutter test --no-pub --update-goldens `
//     --dart-define=SEARCH_CONTINUATION_CAPTURE=true `
//     test/search_continuation_evidence_test.dart
//
// The paired Before image is rendered by the same driver on the baseline main
// working tree (64c2bcc1); see evidence/p2-03-search-continuation/README.md.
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

/// Synthetic long conversation: five matching messages at seq 4180..4250 of
/// `conv-1`, far beyond an old client's first page.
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

/// First page of the synthetic search (3 hits).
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

/// Second page (2 hits), reachable only through the host's next cursor.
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

/// Host-shaped opaque cursor after seq 4207 (the client never decodes it).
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

/// Read-only synthetic search host; it answers only `GET /api/v1/search`.
///
/// The same five matching messages come back in two shapes:
/// * a legacy request (no `paged`, what baseline `64c2bcc1` sends) gets the
///   first three hits in the old `{hits}` envelope: the host stopped at
///   `limit`, and the old client cannot tell;
/// * a paged request (`paged=1`, what the fixed client sends) gets the first
///   three hits with `hasMore: true` and a cursor, then the last two on that
///   cursor with `hasMore: false`.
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

/// Loads the Windows CJK font as the render families and the Material icon
/// font, so the headless render shows real glyphs rather than placeholder boxes.
Future<bool> _loadFonts() async {
  final font = File('${Platform.environment['WINDIR']}/Fonts/msyh.ttc');
  if (!font.existsSync()) return false;
  final bytes = font.readAsBytesSync();
  final flutterRoot = Platform.environment['FLUTTER_ROOT'];
  if (flutterRoot != null && flutterRoot.isNotEmpty) {
    final iconFont = File(
      '$flutterRoot/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
    );
    if (iconFont.existsSync()) {
      await (FontLoader('MaterialIcons')..addFont(
            Future.value(ByteData.sublistView(iconFont.readAsBytesSync())),
          ))
          .load();
    }
  }
  for (final family in ['Ahem', 'Roboto']) {
    await (FontLoader(
      family,
    )..addFont(Future.value(ByteData.sublistView(bytes)))).load();
  }
  return true;
}

/// The app theme with every text style explicitly resolved to the loaded CJK
/// family, so the headless renderer uses the same glyphs as the page body.
ThemeData _evidenceTheme() {
  final base = buildAppTheme(Brightness.light);
  return base.copyWith(textTheme: base.textTheme.apply(fontFamily: 'Roboto'));
}

Future<void> _pump(WidgetTester tester, _SyntheticSearchHost host) async {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  addTearDown(host.close);
  await tester.pumpWidget(
    RepaintBoundary(
      key: const Key('search-evidence'),
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: _evidenceTheme(),
        home: SearchScreen(
          search: SearchApi(host).searchMessages,
          pageSize: 3,
        ),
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
  const capture = bool.fromEnvironment('SEARCH_CONTINUATION_CAPTURE');
  late bool fontReady;
  setUpAll(() async {
    fontReady = await _loadFonts();
  });

  testWidgets('first page: truncated result 390x844 light', (tester) async {
    expect(fontReady, isTrue, reason: '需要 Windows 的 msyh.ttc 字体');
    await _pump(tester, _SyntheticSearchHost());
    await _search(tester, '鲸落');
    expect(find.textContaining('命中 3 条'), findsOneWidget);
    expect(find.byKey(const Key('search-hit-msg-4180')), findsOneWidget);
    expect(find.byKey(const Key('search-hit-msg-4207')), findsOneWidget);
    expect(find.byKey(const Key('search-truncated')), findsOneWidget);
    expect(find.byKey(const Key('search-continue')), findsOneWidget);
    expect(tester.takeException(), isNull);
    await expectLater(
      find.byKey(const Key('search-evidence')),
      matchesGoldenFile(
        '../evidence/p2-03-search-continuation/after/search-first-page.png',
      ),
    );
  }, skip: !capture);

  testWidgets('second page after continue 390x844 light', (tester) async {
    expect(fontReady, isTrue, reason: '需要 Windows 的 msyh.ttc 字体');
    await _pump(tester, _SyntheticSearchHost());
    await _search(tester, '鲸落');
    await tester.ensureVisible(find.byKey(const Key('search-continue')));
    await tester.tap(find.byKey(const Key('search-continue')));
    await tester.pumpAndSettle();
    expect(find.textContaining('命中 5 条'), findsOneWidget);
    expect(find.byKey(const Key('search-hit-msg-4231')), findsOneWidget);
    expect(find.byKey(const Key('search-hit-msg-4250')), findsOneWidget);
    expect(find.byKey(const Key('search-truncated')), findsNothing);
    expect(find.byKey(const Key('search-continue')), findsNothing);
    expect(tester.takeException(), isNull);
    await expectLater(
      find.byKey(const Key('search-evidence')),
      matchesGoldenFile(
        '../evidence/p2-03-search-continuation/after/search-continued.png',
      ),
    );
  }, skip: !capture);
}
