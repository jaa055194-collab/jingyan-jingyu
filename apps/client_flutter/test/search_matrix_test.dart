import 'dart:async';

import 'package:client_flutter/features/search/search_screen.dart';
import 'package:client_flutter/net/search_api.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:material_ui/material_ui.dart';

MessageHit message(String id, {int seq = 1}) => MessageHit(
  conversationId: 'conv-1',
  messageId: id,
  seq: seq,
  senderId: 'acc-2',
  kind: MessageKind.text,
  body: {'text': '正文 $id'},
  sentAt: DateTime.utc(2026, 11, 14),
  mode: SearchHitMode.blind,
);

ConversationHit conversation() => const ConversationHit(
  conversationId: 'conv-1',
  title: '鲸落项目群',
  kind: ConversationKind.group,
);

FileHit file() => FileHit(
  attachmentId: 'att-1',
  conversationId: 'conv-1',
  name: '鲸落方案.pdf',
  kind: 'file',
  mime: 'application/pdf',
  size: 2048,
  createdAt: DateTime.utc(2026, 11, 14),
  snippet: '',
  mode: SearchHitMode.scan,
);

LinkHit link() => LinkHit(
  conversationId: 'conv-1',
  messageId: 'msg-link',
  seq: 8,
  senderId: 'acc-2',
  url: 'https://example.com/jingyu',
  domain: 'example.com',
  snippet: '项目链接',
  sentAt: DateTime.utc(2026, 11, 14),
  mode: SearchHitMode.scan,
);

FavoriteHit favorite({bool source = true}) => FavoriteHit(
  id: 'fav-1',
  kind: 'message',
  messageId: source ? 'msg-1' : null,
  conversationId: source ? 'conv-1' : null,
  title: '鲸落收藏',
  content: '收藏内容',
  tags: const ['项目'],
  note: null,
  createdAt: DateTime.utc(2026, 11, 14),
  mode: SearchHitMode.scan,
);

MomentHit moment() => MomentHit(
  momentId: 'moment-1',
  authorId: 'acc-2',
  authorName: '小鲸',
  text: '鲸落动态',
  topics: const ['海'],
  createdAt: DateTime.utc(2026, 11, 14),
  mode: SearchHitMode.scan,
);

class Request {
  Request(this.query, this.type, this.cursor, this.parameters);
  final String query;
  final String type;
  final String? cursor;
  final Map<String, Object?> parameters;
}

class Recorder {
  final requests = <Request>[];
  SearchOutcome outcome = const SearchLoaded(<SearchHit>[]);
  Future<SearchOutcome> Function(Request request)? respond;

  Future<SearchOutcome> call(
    String query, {
    required int limit,
    String? conversationId,
    String? senderId,
    Object? kind,
    String? tag,
    String? authorId,
    DateTime? from,
    DateTime? to,
    String type = 'message',
    bool paged = false,
    String? cursor,
  }) {
    final request = Request(query, type, cursor, {
      'limit': limit,
      'conversationId': conversationId,
      'senderId': senderId,
      'kind': kind,
      'tag': tag,
      'authorId': authorId,
      'from': from,
      'to': to,
      'paged': paged,
    });
    requests.add(request);
    final handler = respond;
    if (handler != null) return handler(request);
    return Future.value(outcome);
  }
}

Future<void> pumpSearch(
  WidgetTester tester,
  Recorder recorder, {
  SearchDomain initialDomain = SearchDomain.message,
  Future<void> Function(String conversationId)? onOpenConversation,
  Future<void> Function(SearchHit hit)? onOpenHit,
}) async {
  // Tall test surface: every section stays hit-testable without scrolling.
  tester.view.physicalSize = const Size(1000, 7000);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      home: SearchScreen(
        search: recorder.call,
        initialDomain: initialDomain,
        onOpenConversation: onOpenConversation,
        onOpenHit: onOpenHit,
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> submit(WidgetTester tester, [String query = '鲸落']) async {
  await tester.enterText(find.byKey(const Key('search-query')), query);
  await tester.tap(find.byKey(const Key('search-submit')));
  await tester.pumpAndSettle();
}

Future<void> domain(WidgetTester tester, SearchDomain value) async {
  await tester.ensureVisible(find.byKey(Key('search-domain-${value.wire}')));
  await tester.tap(find.byKey(Key('search-domain-${value.wire}')));
  await tester.pumpAndSettle();
}

Future<void> tapKey(WidgetTester tester, Key key) async {
  await tester.ensureVisible(find.byKey(key));
  await tester.tap(find.byKey(key));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('all six domain tabs and the grouped summary tab are present', (
    tester,
  ) async {
    await pumpSearch(tester, Recorder());
    expect(find.byKey(const Key('search-domain-all')), findsOneWidget);
    for (final value in SearchDomain.searchable) {
      expect(find.byKey(Key('search-domain-${value.wire}')), findsOneWidget);
    }
    expect(find.text('全部'), findsOneWidget);
  });

  testWidgets('switching domain emits the new type and never reuses a cursor', (
    tester,
  ) async {
    final recorder = Recorder()
      ..respond = (request) async => switch (request.type) {
        'message' => SearchLoaded(
          [message('msg-1')],
          hasMore: true,
          nextCursor: 'message-cursor',
        ),
        'file' => SearchLoaded([file()], domain: SearchDomain.file),
        _ => const SearchLoaded(<SearchHit>[]),
      };
    await pumpSearch(tester, recorder);
    await submit(tester);
    expect(find.byKey(const Key('search-hit-msg-1')), findsOneWidget);
    await domain(tester, SearchDomain.file);
    await submit(tester);
    expect(recorder.requests.map((request) => request.type), [
      'message',
      'file',
    ]);
    expect(recorder.requests.last.cursor, isNull);
    expect(find.byKey(const Key('search-hit-msg-1')), findsNothing);
    expect(find.text('鲸落方案.pdf'), findsOneWidget);
    expect(find.byKey(const Key('search-hit-att-1')), findsOneWidget);
  });

  testWidgets(
    'message filter matrix forwards conversation, sender, kind, time',
    (tester) async {
      final recorder = Recorder();
      await pumpSearch(tester, recorder);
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
      await tester.tap(find.byKey(const Key('search-filter-kind')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('图片').last);
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('search-filter-from')),
        '2026-11-01T00:00:00Z',
      );
      await tester.enterText(
        find.byKey(const Key('search-filter-to')),
        '2026-11-30T23:59:59Z',
      );
      await submit(tester);
      final parameters = recorder.requests.single.parameters;
      expect(parameters['conversationId'], 'conv-1');
      expect(parameters['senderId'], 'acc-2');
      expect(parameters['kind'], MessageKind.image);
      expect(parameters['from'], DateTime.utc(2026, 11, 1));
      expect(parameters['to'], DateTime.utc(2026, 11, 30, 23, 59, 59));
    },
  );

  testWidgets(
    'per-domain matrix exposes the contract fields and reset clears',
    (tester) async {
      final recorder = Recorder();
      await pumpSearch(tester, recorder, initialDomain: SearchDomain.favorite);
      await tester.tap(find.byKey(const Key('search-filters-toggle')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('search-filter-tag')), findsOneWidget);
      expect(find.byKey(const Key('search-filter-senderId')), findsNothing);
      await tester.enterText(
        find.byKey(const Key('search-filter-tag')),
        ' 项目 ',
      );
      await submit(tester);
      expect(recorder.requests.single.parameters['tag'], '项目');
      await tester.tap(find.byKey(const Key('search-filters-reset')));
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<TextField>(find.byKey(const Key('search-filter-tag')))
            .controller!
            .text,
        isEmpty,
      );
      await submit(tester, '另一个词');
      expect(recorder.requests.last.parameters['tag'], isNull);
    },
  );

  testWidgets('an inverted time range is rejected before any request', (
    tester,
  ) async {
    final recorder = Recorder();
    await pumpSearch(tester, recorder);
    await tester.tap(find.byKey(const Key('search-filters-toggle')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const Key('search-filter-from')),
      '2026-11-30T00:00:00Z',
    );
    await tester.enterText(
      find.byKey(const Key('search-filter-to')),
      '2026-11-01T00:00:00Z',
    );
    await submit(tester);
    expect(recorder.requests, isEmpty);
    expect(find.byKey(const Key('search-filter-invalid')), findsOneWidget);
  });

  testWidgets('a late response is dropped after the query changes', (
    tester,
  ) async {
    final recorder = Recorder();
    final first = Completer<SearchOutcome>();
    recorder.respond = (request) => request.query == 'old'
        ? first.future
        : Future.value(SearchLoaded([message('new')]));
    await pumpSearch(tester, recorder);
    await tester.enterText(find.byKey(const Key('search-query')), 'old');
    await tester.tap(find.byKey(const Key('search-submit')));
    await tester.pump();
    await tester.enterText(find.byKey(const Key('search-query')), 'new');
    await tester.pump();
    first.complete(SearchLoaded([message('stale')]));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('search-hit-stale')), findsNothing);
    expect(find.byKey(const Key('search-idle')), findsOneWidget);
    await submit(tester);
    expect(find.byKey(const Key('search-hit-new')), findsOneWidget);
  });

  testWidgets('a late response is dropped after domain and filter changes', (
    tester,
  ) async {
    final recorder = Recorder();
    final pending = Completer<SearchOutcome>();
    recorder.respond = (request) => pending.future;
    await pumpSearch(tester, recorder);
    await tester.enterText(find.byKey(const Key('search-query')), '鲸落');
    await tester.tap(find.byKey(const Key('search-submit')));
    await tester.pump();
    await domain(tester, SearchDomain.file);
    pending.complete(SearchLoaded([message('stale')]));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('search-hit-stale')), findsNothing);

    await tester.tap(find.byKey(const Key('search-filters-toggle')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const Key('search-filter-conversationId')),
      'conv-9',
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('search-idle')), findsOneWidget);
    expect(recorder.requests, hasLength(1));
  });

  testWidgets('a duplicate cursor is an explicit state, never a silent loop', (
    tester,
  ) async {
    final recorder = Recorder()
      ..respond = (request) async => const SearchLoaded(
        <SearchHit>[],
        hasMore: true,
        nextCursor: 'same-cursor',
      );
    await pumpSearch(tester, recorder);
    await submit(tester);
    await tester.tap(find.byKey(const Key('search-continue')));
    await tester.pumpAndSettle();
    expect(recorder.requests, hasLength(2));
    expect(find.byKey(const Key('search-cursor-duplicate')), findsOneWidget);
    expect(find.byKey(const Key('search-empty')), findsNothing);
    await tester.tap(find.byKey(const Key('search-continue')));
    await tester.pumpAndSettle();
    expect(recorder.requests, hasLength(2));
  });

  testWidgets(
    '全部 queries six domains in parallel with a small limit and groups outcomes',
    (tester) async {
      final recorder = Recorder()
        ..respond = (request) async => switch (request.type) {
          'message' => SearchLoaded(
            [message('msg-1')],
            hasMore: true,
            nextCursor: 'm2',
          ),
          'conversation' => SearchLoaded([
            conversation(),
          ], domain: SearchDomain.conversation),
          'link' => const SearchUnavailable(),
          'file' => const SearchLegacyUnsupported(SearchDomain.file),
          _ => SearchLoaded(
            const <SearchHit>[],
            domain: SearchDomain.fromWire(request.type) ?? SearchDomain.message,
          ),
        };
      await pumpSearch(tester, recorder, initialDomain: SearchDomain.all);
      await submit(tester);
      expect(recorder.requests, hasLength(6));
      expect(
        recorder.requests.every((request) => request.parameters['limit'] == 5),
        isTrue,
      );
      expect(find.byKey(const Key('search-summary')), findsOneWidget);
      expect(find.byKey(const Key('search-summary-message')), findsOneWidget);
      expect(find.textContaining('旧宿主不支持'), findsOneWidget);
      expect(find.textContaining('结果未知'), findsOneWidget);
      await tapKey(tester, const Key('search-summary-open-message'));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('search-results')), findsOneWidget);
      expect(find.byKey(const Key('search-hit-msg-1')), findsOneWidget);
      await tester.tap(find.byKey(const Key('search-continue')));
      await tester.pumpAndSettle();
      expect(recorder.requests.last.type, 'message');
      expect(recorder.requests.last.cursor, 'm2');
    },
  );

  testWidgets('legacy unsupported and legacy range-limited are honest states', (
    tester,
  ) async {
    final recorder = Recorder()
      ..outcome = const SearchLegacyUnsupported(SearchDomain.moment);
    await pumpSearch(tester, recorder, initialDomain: SearchDomain.moment);
    await submit(tester);
    expect(find.byKey(const Key('search-legacy-unsupported')), findsOneWidget);
    expect(find.byKey(const Key('search-empty')), findsNothing);

    recorder.outcome = const SearchLoaded(
      <SearchHit>[],
      legacyRangeLimited: true,
    );
    await domain(tester, SearchDomain.message);
    await submit(tester);
    expect(find.byKey(const Key('search-range-limited')), findsOneWidget);
    expect(find.textContaining('本次搜索范围有限'), findsOneWidget);
  });

  testWidgets(
    'conversation and message clicks invoke real navigation callbacks',
    (tester) async {
      final recorder = Recorder()
        ..respond = (request) async => switch (request.type) {
          'conversation' => SearchLoaded([
            conversation(),
          ], domain: SearchDomain.conversation),
          _ => SearchLoaded([message('msg-1')]),
        };
      final conversations = <String>[];
      final hits = <SearchHit>[];
      await pumpSearch(
        tester,
        recorder,
        initialDomain: SearchDomain.conversation,
        onOpenConversation: (id) async => conversations.add(id),
        onOpenHit: (hit) async => hits.add(hit),
      );
      await submit(tester);
      await tapKey(tester, const Key('search-act-conv-1'));
      await tester.pumpAndSettle();
      expect(conversations, ['conv-1']);
      expect(hits, isEmpty);
      await domain(tester, SearchDomain.message);
      await submit(tester);
      await tapKey(tester, const Key('search-act-msg-1'));
      await tester.pumpAndSettle();
      expect(hits.single, isA<MessageHit>());
    },
  );

  testWidgets('link hit locates its message and offers clipboard copy', (
    tester,
  ) async {
    final recorder = Recorder()
      ..outcome = SearchLoaded([link()], domain: SearchDomain.link);
    final hits = <SearchHit>[];
    String? clipboard;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          clipboard = call.arguments['text'] as String;
        }
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );
    await pumpSearch(
      tester,
      recorder,
      initialDomain: SearchDomain.link,
      onOpenHit: (hit) async => hits.add(hit),
    );
    await submit(tester);
    await tapKey(
      tester,
      const Key('search-act-msg-link|https://example.com/jingyu'),
    );
    await tester.pumpAndSettle();
    expect(hits.single, isA<LinkHit>());
    await tapKey(
      tester,
      const Key('search-link-copy-msg-link|https://example.com/jingyu'),
    );
    await tester.pumpAndSettle();
    expect(clipboard, 'https://example.com/jingyu');
    expect(find.textContaining('链接已复制'), findsWidgets);
  });

  testWidgets(
    'file hit opens its source conversation and stays honest on failure',
    (tester) async {
      final recorder = Recorder()
        ..outcome = SearchLoaded([file()], domain: SearchDomain.file);
      final conversations = <String>[];
      await pumpSearch(
        tester,
        recorder,
        initialDomain: SearchDomain.file,
        onOpenConversation: (id) async => conversations.add(id),
      );
      await submit(tester);
      await tapKey(tester, const Key('search-act-att-1'));
      await tester.pumpAndSettle();
      // The protocol carries attachmentId + conversationId, so the reliable
      // destination is the source conversation; the hit never pretends to
      // locate a specific message/ref.
      expect(conversations, ['conv-1']);
      expect(find.byKey(const Key('search-action-notice')), findsNothing);

      // No conversation opener wired: stay on Search and explain.
      await pumpSearch(tester, recorder, initialDomain: SearchDomain.file);
      await submit(tester);
      await tapKey(tester, const Key('search-act-att-1'));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('search-action-notice')), findsOneWidget);
      expect(find.textContaining('当前页面未连接会话打开入口'), findsOneWidget);
      expect(find.textContaining('conv-1'), findsWidgets);

      // Conversation no longer visible: the callback throws, Search stays put.
      await pumpSearch(
        tester,
        recorder,
        initialDomain: SearchDomain.file,
        onOpenConversation: (id) async => throw StateError('unavailable'),
      );
      await submit(tester);
      await tapKey(tester, const Key('search-act-att-1'));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('search-action-notice')), findsOneWidget);
      expect(find.textContaining('无法打开文件「鲸落方案.pdf」的来源会话'), findsOneWidget);
      expect(find.byKey(const Key('search-act-att-1')), findsOneWidget);
    },
  );

  testWidgets('favorite without source and moment show honest source notices', (
    tester,
  ) async {
    final recorder = Recorder()
      ..respond = (request) async => switch (request.type) {
        'file' => SearchLoaded([file()], domain: SearchDomain.file),
        'favorite' => SearchLoaded([
          favorite(source: false),
        ], domain: SearchDomain.favorite),
        'moment' => SearchLoaded([moment()], domain: SearchDomain.moment),
        _ => const SearchLoaded(<SearchHit>[]),
      };
    await pumpSearch(tester, recorder, initialDomain: SearchDomain.favorite);
    await submit(tester);
    await tapKey(tester, const Key('search-act-fav-1'));
    await tester.pumpAndSettle();
    expect(find.textContaining('没有可定位的原消息'), findsOneWidget);
    await domain(tester, SearchDomain.moment);
    await submit(tester);
    await tapKey(tester, const Key('search-act-moment-1'));
    await tester.pumpAndSettle();
    expect(find.textContaining('动态定位入口'), findsOneWidget);
  });

  testWidgets('favorite with a source locates it; no callback is unavailable', (
    tester,
  ) async {
    final recorder = Recorder()
      ..outcome = SearchLoaded([favorite()], domain: SearchDomain.favorite);
    final hits = <SearchHit>[];
    await pumpSearch(
      tester,
      recorder,
      initialDomain: SearchDomain.favorite,
      onOpenHit: (hit) async => hits.add(hit),
    );
    await submit(tester);
    await tapKey(tester, const Key('search-act-fav-1'));
    await tester.pumpAndSettle();
    expect(hits.single, isA<FavoriteHit>());

    await pumpSearch(tester, recorder, initialDomain: SearchDomain.favorite);
    await submit(tester);
    await tapKey(tester, const Key('search-act-fav-1'));
    await tester.pumpAndSettle();
    expect(find.textContaining('当前页面未连接定位入口'), findsOneWidget);
  });

  // U1: 200% text on a 360/390 phone must keep every action control reachable
  // and must not overflow the grouped summary action row or the link hit
  // action row.
  for (final width in [360.0, 390.0]) {
    testWidgets('summary and link hit action rows fit $width at 200% text', (
      tester,
    ) async {
      tester.platformDispatcher.textScaleFactorTestValue = 2;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      final recorder = Recorder()
        ..respond = (request) async => switch (request.type) {
          'link' => SearchLoaded([
            LinkHit(
              conversationId: 'conv-1',
              messageId: 'msg-link',
              seq: 8,
              senderId: 'acc-2',
              url: 'https://example.com/jingyu',
              domain: 'example.com',
              snippet:
                  '这是一段足够长的链接摘要，用来在窄屏和大字号下触发折叠，'
                  '从而同时显示定位、复制链接与展开三个操作。',
              sentAt: DateTime.utc(2026, 11, 14),
              mode: SearchHitMode.scan,
            ),
          ], domain: SearchDomain.link),
          _ => const SearchLoaded(<SearchHit>[]),
        };
      await pumpSearch(tester, recorder, initialDomain: SearchDomain.all);
      await tester.binding.setSurfaceSize(Size(width, 7000));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpAndSettle();
      await submit(tester);

      final summary = find.byKey(const Key('search-summary-message'));
      expect(summary, findsOneWidget);
      for (final value in SearchDomain.searchable) {
        expect(
          find.byKey(Key('search-summary-open-${value.wire}')),
          findsOneWidget,
        );
      }
      final summaryException = tester.takeException();
      final summaryWidth = tester.getSize(summary).width;
      // The honest status block must keep at least half the card width at
      // large text instead of being crushed beside the full-label button.
      final summaryTextWidth = tester
          .getSize(
            find.descendant(of: summary, matching: find.byType(Column)).first,
          )
          .width;

      await domain(tester, SearchDomain.link);
      await submit(tester);
      const hitKey = 'msg-link|https://example.com/jingyu';
      final hitException = tester.takeException();
      final hitReachable = <String, bool>{
        for (final key in [
          'search-act-$hitKey',
          'search-link-copy-$hitKey',
          'search-hit-expand-$hitKey',
        ])
          key: find.byKey(Key(key)).hitTestable().evaluate().isNotEmpty,
      };

      expect(
        <String, Object?>{
          'summary action row': summaryException,
          'summary text width fraction': summaryTextWidth / summaryWidth,
          'link hit action row': hitException,
          ...hitReachable,
        },
        {
          'summary action row': isNull,
          'summary text width fraction': greaterThanOrEqualTo(0.5),
          'link hit action row': isNull,
          'search-act-$hitKey': isTrue,
          'search-link-copy-$hitKey': isTrue,
          'search-hit-expand-$hitKey': isTrue,
        },
      );
    });
  }
}
