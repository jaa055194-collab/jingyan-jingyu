// R3/M4 After-only evidence (new UI states that have no baseline equivalent):
// a filter applied on the link domain, and the six-domain grouped summary.
//
//   flutter test --no-pub --update-goldens `
//     --dart-define=SEARCH_M4_CAPTURE=true test/search_m4_after_evidence_test.dart
//
// Real Flutter widget renders through the production `SearchScreen` and
// `SearchApi` against a read-only synthetic `HostConnection`. See
// evidence/r3/batch2/M4/README.md.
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

Map<String, Object?> _messageHit() => const {
  'conversationId': 'conv-1',
  'messageId': 'msg-4180',
  'seq': 4180,
  'senderId': 'acc-2',
  'kind': 'text',
  'body': {'text': '凌晨三点，第一次写下“鲸落”。'},
  'sentAt': '2026-11-14T09:00:00.000Z',
  'mode': 'blind',
};

Map<String, Object?> _conversationHit() => const {
  'conversationId': 'conv-1',
  'title': '鲸落项目群',
  'kind': 'group',
};

Map<String, Object?> _fileHit() => const {
  'attachmentId': 'att-1',
  'conversationId': 'conv-1',
  'name': '鲸落方案.pdf',
  'kind': 'file',
  'mime': 'application/pdf',
  'size': 2048,
  'createdAt': '2026-11-14T09:00:00.000Z',
  'snippet': '鲸落方案正文摘要',
  'mode': 'scan',
};

Map<String, Object?> _linkHit() => const {
  'conversationId': 'conv-1',
  'messageId': 'msg-link',
  'seq': 9,
  'senderId': 'acc-2',
  'url': 'https://example.com/jingyu',
  'domain': 'example.com',
  'snippet': '鲸落相关资料 https://example.com/jingyu',
  'sentAt': '2026-11-14T09:00:00.000Z',
  'mode': 'scan',
};

Map<String, Object?> _favoriteHit() => const {
  'id': 'fav-1',
  'kind': 'message',
  'messageId': 'msg-4180',
  'conversationId': 'conv-1',
  'title': '鲸落收藏',
  'content': '鲸落不是代号，是这段历史的名字。',
  'tags': ['项目', '鲸落'],
  'note': '周会引用',
  'createdAt': '2026-11-14T09:00:00.000Z',
  'mode': 'scan',
};

Map<String, Object?> _momentHit() => const {
  'momentId': 'moment-1',
  'authorId': 'acc-2',
  'authorName': '小鲸',
  'text': '今天的潮汐叫鲸落。',
  'topics': ['海', '鲸落'],
  'createdAt': '2026-11-14T09:00:00.000Z',
  'mode': 'scan',
};

/// Synthetic host for the After-only states. Records the last query so the
/// filter capture proves the filter values really crossed the wire.
class _AfterHost extends HostConnection {
  _AfterHost() : super(Uri.parse('http://fixture.invalid'), 'fixture');

  Map<String, String>? lastQuery;

  @override
  Future<Map<String, Object?>> request(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
    bool allowEmptySuccess = false,
  }) async {
    if (method != 'GET' || path != Routes.search || query == null) {
      throw StateError('synthetic evidence host only answers GET /search');
    }
    lastQuery = query;
    final type = query['type'] ?? 'message';
    return switch (type) {
      'message' => {
        'hits': [_messageHit()],
        'hasMore': true,
        'nextCursor': 'message-cursor-2',
      },
      'conversation' => {
        'type': 'conversation',
        'hits': [_conversationHit()],
        'hasMore': false,
      },
      'file' => {
        'type': 'file',
        'hits': [_fileHit()],
        'hasMore': false,
      },
      'link' => {
        'type': 'link',
        'hits': [_linkHit()],
        'hasMore': false,
      },
      'favorite' => {
        'type': 'favorite',
        'hits': [_favoriteHit()],
        'hasMore': false,
      },
      'moment' => {
        'type': 'moment',
        'hits': [_momentHit()],
        'hasMore': false,
      },
      _ => throw const HostRequestException(
        Failure(FailureCode.invalidArgument, 'unsupported type'),
      ),
    };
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

Future<void> _pump(
  WidgetTester tester,
  _AfterHost host, {
  required SearchDomain initialDomain,
  Size size = const Size(1280, 960),
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  addTearDown(host.close);
  final base = buildAppTheme(Brightness.light);
  await tester.pumpWidget(
    RepaintBoundary(
      key: const Key('search-evidence'),
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: base.copyWith(
          textTheme: base.textTheme.apply(fontFamily: 'Roboto'),
        ),
        home: SearchScreen(
          search: SearchApi(host).searchMessages,
          pageSize: 3,
          initialDomain: initialDomain,
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _submit(WidgetTester tester, String query) async {
  await tester.enterText(find.byKey(const Key('search-query')), query);
  await tester.ensureVisible(find.byKey(const Key('search-submit')));
  await tester.tap(find.byKey(const Key('search-submit')));
  await tester.pumpAndSettle();
}

void main() {
  const capture = bool.fromEnvironment('SEARCH_M4_CAPTURE');
  late bool fontReady;
  setUpAll(() async {
    fontReady = await _loadFonts();
  });

  testWidgets('After-only: link domain with filters applied', (tester) async {
    expect(fontReady, isTrue, reason: '需要 Windows 的 msyh.ttc 字体');
    final host = _AfterHost();
    await _pump(tester, host, initialDomain: SearchDomain.link);
    await tester.ensureVisible(find.byKey(const Key('search-filters-toggle')));
    await tester.tap(find.byKey(const Key('search-filters-toggle')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const Key('search-filter-conversationId')),
      'conv-1',
    );
    await tester.enterText(
      find.byKey(const Key('search-filter-senderId')),
      'acc-2',
    );
    await tester.pumpAndSettle();
    await _submit(tester, '鲸落');
    expect(host.lastQuery?['type'], 'link');
    expect(host.lastQuery?['conversationId'], 'conv-1');
    expect(host.lastQuery?['senderId'], 'acc-2');
    expect(find.byKey(const Key('search-filters')), findsOneWidget);
    expect(find.byKey(const Key('search-results')), findsOneWidget);
    expect(find.textContaining('https://example.com/jingyu'), findsWidgets);
    expect(tester.takeException(), isNull);
    await expectLater(
      find.byKey(const Key('search-evidence')),
      matchesGoldenFile(
        '../evidence/r3/batch2/M4/after/search-filter-applied-link-1280x960-light.png',
      ),
    );
  }, skip: !capture);

  testWidgets('After-only: six-domain grouped summary', (tester) async {
    expect(fontReady, isTrue, reason: '需要 Windows 的 msyh.ttc 字体');
    final host = _AfterHost();
    await _pump(tester, host, initialDomain: SearchDomain.all);
    await _submit(tester, '鲸落');
    expect(find.byKey(const Key('search-summary')), findsOneWidget);
    for (final domain in SearchDomain.searchable) {
      expect(find.byKey(Key('search-summary-${domain.wire}')), findsOneWidget);
    }
    expect(tester.takeException(), isNull);
    await expectLater(
      find.byKey(const Key('search-evidence')),
      matchesGoldenFile(
        '../evidence/r3/batch2/M4/after/search-all-summary-1280x960-light.png',
      ),
    );
  }, skip: !capture);
}
