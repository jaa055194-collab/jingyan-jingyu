import 'dart:async';

import 'package:client_flutter/app/shell_app.dart';
import 'package:client_flutter/features/search/search_screen.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/search_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:material_ui/material_ui.dart';

import 'ui_test.dart' show TestShellModel;

SearchHit _hit({
  String conversationId = 'conv-1',
  String messageId = 'msg-1',
  int seq = 12,
  String senderId = 'acc-2',
  MessageKind kind = MessageKind.text,
  Map<String, Object?> body = const {'text': '项目代号鲸落'},
  DateTime? sentAt,
  SearchHitMode mode = SearchHitMode.blind,
}) => MessageHit(
  conversationId: conversationId,
  messageId: messageId,
  seq: seq,
  senderId: senderId,
  kind: kind,
  body: body,
  sentAt: sentAt ?? DateTime.utc(2026, 11, 14, 9),
  mode: mode,
);

/// Records every call so tests can prove nothing is fetched on load and that an
/// empty query sends no request at all, and which page/cursor each call used.
class _Recorder {
  final List<String> queries = <String>[];
  final List<bool> pagedFlags = <bool>[];
  final List<String?> cursors = <String?>[];
  SearchOutcome outcome = const SearchLoaded(<SearchHit>[]);
  Future<SearchOutcome>? pending;
  Object? throwThis;

  /// Optional per-call override, e.g. to answer page two by cursor.
  Future<SearchOutcome> Function(String query, bool paged, String? cursor)?
  respond;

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
  }) async {
    queries.add(query);
    pagedFlags.add(paged);
    cursors.add(cursor);
    final handler = respond;
    if (handler != null) return handler(query, paged, cursor);
    if (throwThis != null) throw throwThis!;
    final response = pending;
    return response == null ? outcome : await response;
  }
}

class _SearchSession extends TestShellModel {
  _SearchSession() {
    connectedAccountId = 'fixture-account';
  }

  Object? epoch = 1;

  @override
  Object? get ownAiSessionContext => epoch;

  void changeLock(bool value) {
    locked = value;
    notifyListeners();
  }

  void changeSession(String? account, Object? context) {
    connectedAccountId = account;
    epoch = context;
    notifyListeners();
  }
}

Future<void> _openSearchRoute(
  WidgetTester tester,
  _Recorder recorder,
  _SearchSession session,
) async {
  await tester.pumpWidget(WhaleChatApp(model: session));
  final navigator = tester.state<NavigatorState>(find.byType(Navigator));
  navigator.push<void>(
    MaterialPageRoute<void>(
      builder: (_) => SearchScreen(search: recorder.call, session: session),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _pump(
  WidgetTester tester,
  _Recorder recorder, {
  bool bound = true,
}) async {
  await tester.pumpWidget(
    MaterialApp(home: SearchScreen(search: bound ? recorder.call : null)),
  );
  await tester.pumpAndSettle();
}

Future<void> _submit(WidgetTester tester, String text) async {
  await tester.enterText(find.byKey(const Key('search-query')), text);
  await tester.tap(find.byKey(const Key('search-submit')));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('nothing is fetched on screen load', (tester) async {
    final recorder = _Recorder();
    await _pump(tester, recorder);
    expect(recorder.queries, isEmpty);
    expect(find.byKey(const Key('search-idle')), findsOneWidget);
    expect(find.byKey(const Key('search-empty')), findsNothing);
    expect(find.byKey(const Key('search-results')), findsNothing);
  });

  testWidgets('an empty or whitespace query performs no request', (
    tester,
  ) async {
    final recorder = _Recorder();
    await _pump(tester, recorder);
    await _submit(tester, '   ');
    await _submit(tester, '');
    expect(recorder.queries, isEmpty);
    expect(find.byKey(const Key('search-idle')), findsOneWidget);
    expect(find.byKey(const Key('search-empty')), findsNothing);
  });

  testWidgets('an explicit submit renders conversation, sender, kind, seq and '
      'snippet for each hit', (tester) async {
    final recorder = _Recorder()
      ..outcome = SearchLoaded([
        _hit(),
        _hit(
          conversationId: 'conv-2',
          messageId: 'msg-2',
          seq: 3,
          senderId: 'acc-9',
          kind: MessageKind.image,
          body: const {'attachmentId': 'att-1'},
          mode: SearchHitMode.scan,
        ),
      ]);
    await _pump(tester, recorder);
    await _submit(tester, '  鲸落  ');
    expect(recorder.queries, ['  鲸落  ']);
    expect(find.byKey(const Key('search-results')), findsOneWidget);
    final first = find.byKey(const Key('search-hit-msg-1'));
    expect(first, findsOneWidget);
    expect(
      find.descendant(of: first, matching: find.textContaining('conv-1')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: first, matching: find.textContaining('acc-2')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: first, matching: find.textContaining('text')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: first, matching: find.textContaining('12')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: first, matching: find.textContaining('项目代号鲸落')),
      findsOneWidget,
    );
    final second = find.byKey(const Key('search-hit-msg-2'));
    expect(
      find.descendant(of: second, matching: find.textContaining('image')),
      findsOneWidget,
    );
    // A hit without a text body shows an honest placeholder, not invented text.
    expect(
      find.descendant(of: second, matching: find.textContaining('无文本正文')),
      findsOneWidget,
    );
  });

  testWidgets('tapping a hit opens nothing', (tester) async {
    final recorder = _Recorder()..outcome = SearchLoaded([_hit()]);
    await _pump(tester, recorder);
    await _submit(tester, '鲸落');
    await tester.tap(find.byKey(const Key('search-hit-msg-1')));
    await tester.pumpAndSettle();
    // Still the same screen: no conversation is opened and nothing re-fetched.
    expect(find.byType(SearchScreen), findsOneWidget);
    expect(recorder.queries, hasLength(1));
    expect(find.byKey(const Key('search-hit-msg-1')), findsOneWidget);
  });

  testWidgets('pushed search hides private data after rapid lock and unlock', (
    tester,
  ) async {
    final session = _SearchSession();
    final recorder = _Recorder()..outcome = SearchLoaded([_hit()]);
    await _openSearchRoute(tester, recorder, session);
    await _submit(tester, 'private query');
    expect(find.text('项目代号鲸落'), findsOneWidget);
    final field = find.byKey(const Key('search-query'));
    final submit = find.byKey(const Key('search-submit'));
    final controller = tester.widget<TextField>(field).controller!;
    final staleSubmit = tester.widget<FilledButton>(submit).onPressed!;

    // No frame separates the notifications: checking only during build misses
    // this transition. The old callback is still present until the next frame.
    session.changeLock(true);
    session.changeLock(false);
    staleSubmit();
    await tester.pumpAndSettle();

    expect(find.text('项目代号鲸落'), findsNothing);
    expect(controller.text, isEmpty);
    expect(field, findsNothing);
    expect(submit, findsNothing);
    expect(recorder.queries, ['private query']);

    await tester.pageBack();
    await tester.pumpAndSettle();
    await _openSearchRoute(tester, recorder, session);
    expect(tester.widget<TextField>(field).controller!.text, isEmpty);
    expect(find.text('项目代号鲸落'), findsNothing);
    expect(recorder.queries, ['private query']);
    await _submit(tester, 'new query');
    expect(recorder.queries, ['private query', 'new query']);
  });

  for (final (label, account, epoch) in [
    ('logout', null, null),
    ('account switch', 'different-account', 1),
    ('new session for the same account', 'fixture-account', 2),
  ]) {
    testWidgets('pushed search drops the in-flight result after $label', (
      tester,
    ) async {
      final session = _SearchSession();
      final pending = Completer<SearchOutcome>();
      final recorder = _Recorder()..pending = pending.future;
      await _openSearchRoute(tester, recorder, session);
      final field = find.byKey(const Key('search-query'));
      await tester.enterText(field, 'pending query');
      await tester.tap(find.byKey(const Key('search-submit')));
      await tester.pump();
      expect(recorder.queries, ['pending query']);

      session.changeSession(account, epoch);
      pending.complete(SearchLoaded([_hit()]));
      await tester.pumpAndSettle();

      expect(find.text('项目代号鲸落'), findsNothing);
      expect(field, findsNothing);
      expect(find.byKey(const Key('search-submit')), findsNothing);
      expect(recorder.queries, ['pending query']);
    });
  }

  testWidgets('zero hits is a distinct honest empty state', (tester) async {
    final recorder = _Recorder()..outcome = const SearchLoaded(<SearchHit>[]);
    await _pump(tester, recorder);
    await _submit(tester, 'nothing-matches');
    expect(find.byKey(const Key('search-empty')), findsOneWidget);
    expect(find.byKey(const Key('search-results')), findsNothing);
    expect(find.byKey(const Key('search-idle')), findsNothing);
    // A complete empty page offers no continue affordance.
    expect(find.byKey(const Key('search-truncated')), findsNothing);
    expect(find.byKey(const Key('search-continue')), findsNothing);
    // Honest wording: an empty page is not proof of complete coverage.
    expect(find.textContaining('不代表'), findsOneWidget);
  });

  testWidgets('unauthenticated and unavailable and malformed are distinct', (
    tester,
  ) async {
    for (final (outcome, key) in [
      (const SearchUnauthenticated(), 'search-denied'),
      (const SearchUnavailable(), 'search-unavailable'),
      (const SearchMalformed(), 'search-malformed'),
    ]) {
      final recorder = _Recorder()..outcome = outcome;
      await _pump(tester, recorder);
      await _submit(tester, '鲸落');
      expect(find.byKey(Key(key)), findsOneWidget, reason: key);
      expect(find.byKey(const Key('search-results')), findsNothing);
      expect(find.byKey(const Key('search-empty')), findsNothing);
    }
  });

  testWidgets('an unbound screen sends nothing and says so', (tester) async {
    await _pump(tester, _Recorder(), bound: false);
    expect(find.byKey(const Key('search-unbound')), findsOneWidget);
    expect(find.byKey(const Key('search-query')), findsNothing);
    expect(find.textContaining('请先登录并解锁后使用'), findsOneWidget);
    expect(find.textContaining('未接线'), findsNothing);
  });

  testWidgets('host invalid argument is actionable and not an outage', (
    tester,
  ) async {
    final recorder = _Recorder()
      ..throwThis = const HostRequestException(
        Failure(FailureCode.invalidArgument, 'bad query'),
      );
    await _pump(tester, recorder);
    await _submit(tester, '鲸落');
    expect(find.byKey(const Key('search-invalid')), findsOneWidget);
    expect(find.textContaining('搜索关键词或参数不合法，请修改后重试'), findsOneWidget);
    expect(find.byKey(const Key('search-unavailable')), findsNothing);
  });

  testWidgets('a transport throw is not surfaced raw and is not a success', (
    tester,
  ) async {
    final recorder = _Recorder()
      ..throwThis = const HostRequestException(
        Failure(FailureCode.internal, 'secret-transport-detail'),
      );
    await _pump(tester, recorder);
    await _submit(tester, '鲸落');
    expect(find.byKey(const Key('search-unavailable')), findsOneWidget);
    expect(find.textContaining('secret-transport-detail'), findsNothing);
    expect(find.byKey(const Key('search-results')), findsNothing);
  });

  testWidgets('the screen never claims an index, ranking or full coverage', (
    tester,
  ) async {
    final recorder = _Recorder()..outcome = SearchLoaded([_hit()]);
    await _pump(tester, recorder);
    await _submit(tester, '鲸落');
    // Affirmative capability words that would overclaim the host mechanism.
    for (final claim in ['FTS', 'BM25', '相关度', '排名', '打分', '已覆盖全部']) {
      expect(find.textContaining(claim), findsNothing, reason: claim);
    }
    // The honest note names the host mechanism and disclaims coverage instead.
    final note = tester.widget<Text>(
      find.byKey(const Key('search-mechanism-note')),
    );
    expect(note.data, contains('有界解密扫描'));
    expect(note.data, contains('盲索引'));
    expect(note.data, contains('不是客户端全文索引'));
    expect(note.data, contains('不保证覆盖全部历史'));
  });

  // --- P2-03/P2-04: truncation notice and cursor continuation ---------------

  testWidgets('a complete result adds no truncation notice or continue button', (
    tester,
  ) async {
    final recorder = _Recorder()..outcome = SearchLoaded([_hit()]);
    await _pump(tester, recorder);
    await _submit(tester, '鲸落');
    expect(find.byKey(const Key('search-results')), findsOneWidget);
    expect(find.byKey(const Key('search-truncated')), findsNothing);
    expect(find.byKey(const Key('search-continue')), findsNothing);
    expect(find.textContaining('继续搜索'), findsNothing);
    // The existing result header copy is unchanged for an un-truncated page.
    expect(
      find.textContaining('命中 1 条（宿主返回顺序，未排序、未评分；条数受上限约束，不代表全部匹配）'),
      findsOneWidget,
    );
    // The screen always asks for the paged contract, even when it is complete.
    expect(recorder.pagedFlags, [true]);
    expect(recorder.cursors, [null]);
  });

  testWidgets('a truncated page shows an honest notice and a continue button', (
    tester,
  ) async {
    final recorder = _Recorder()
      ..outcome = SearchLoaded(
        [
          _hit(messageId: 'msg-1', seq: 1),
          _hit(messageId: 'msg-2', seq: 2),
          _hit(messageId: 'msg-3', seq: 3),
        ],
        hasMore: true,
        nextCursor: 'cursor-page-2',
      );
    await _pump(tester, recorder);
    await _submit(tester, '鲸落');
    expect(find.byKey(const Key('search-results')), findsOneWidget);
    expect(find.byKey(const Key('search-hit-msg-3')), findsOneWidget);
    expect(find.byKey(const Key('search-truncated')), findsOneWidget);
    final hint = tester.widget<Text>(
      find.byKey(const Key('search-truncated-hint')),
    );
    expect(hint.data, contains('尚未检索完全部历史'));
    expect(hint.data, contains('当前仅显示部分结果'));
    expect(hint.data, contains('更多匹配'));
    expect(find.byKey(const Key('search-continue')), findsOneWidget);
    expect(find.text('继续搜索'), findsOneWidget);
    expect(recorder.pagedFlags, [true]);
    expect(recorder.cursors, [null]);
  });

  testWidgets(
    'continue appends the next page, dedupes by messageId and hides the notice',
    (tester) async {
      tester.view.physicalSize = const Size(800, 1600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final firstPage = [
        _hit(messageId: 'msg-1', seq: 1),
        _hit(messageId: 'msg-2', seq: 2),
        _hit(messageId: 'msg-3', seq: 3),
      ];
      final recorder = _Recorder()
        ..respond = (query, paged, cursor) async {
          expect(query, '鲸落');
          expect(paged, isTrue);
          if (cursor == null) {
            return SearchLoaded(
              firstPage,
              hasMore: true,
              nextCursor: 'cursor-page-2',
            );
          }
          expect(cursor, 'cursor-page-2');
          return SearchLoaded([
            _hit(messageId: 'msg-3', seq: 3), // duplicate across pages
            _hit(messageId: 'msg-4', seq: 4),
            _hit(messageId: 'msg-5', seq: 5),
          ]);
        };
      await _pump(tester, recorder);
      await _submit(tester, '鲸落');
      expect(find.byKey(const Key('search-continue')), findsOneWidget);
      await tester.tap(find.byKey(const Key('search-continue')));
      await tester.pumpAndSettle();
      expect(recorder.queries, ['鲸落', '鲸落']);
      expect(recorder.cursors, [null, 'cursor-page-2']);
      expect(recorder.pagedFlags, [true, true]);
      expect(find.textContaining('命中 5 条'), findsOneWidget);
      expect(find.byKey(const Key('search-hit-msg-3')), findsOneWidget);
      expect(find.byKey(const Key('search-hit-msg-4')), findsOneWidget);
      expect(find.byKey(const Key('search-hit-msg-5')), findsOneWidget);
      expect(find.byKey(const Key('search-truncated')), findsNothing);
      expect(find.byKey(const Key('search-continue')), findsNothing);
      // Appended after the first page, in host order, each message once.
      final keys = tester
          .widgetList(
            find.byWidgetPredicate((widget) {
              final key = widget.key;
              return key is ValueKey<String> &&
                  key.value.startsWith('search-hit-');
            }),
          )
          .map((widget) => (widget.key! as ValueKey<String>).value)
          .toList();
      expect(keys, [
        'search-hit-msg-1',
        'search-hit-msg-2',
        'search-hit-msg-3',
        'search-hit-msg-4',
        'search-hit-msg-5',
      ]);
    },
  );

  testWidgets(
    'a truncated empty page is not reported as a complete empty result',
    (tester) async {
      final recorder = _Recorder()
        ..respond = (query, paged, cursor) async {
          if (cursor == null) {
            return const SearchLoaded(
              <SearchHit>[],
              hasMore: true,
              nextCursor: 'cursor-2',
            );
          }
          return SearchLoaded([_hit(messageId: 'msg-late', seq: 4500)]);
        };
      await _pump(tester, recorder);
      await _submit(tester, '鲸落');
      expect(find.byKey(const Key('search-empty')), findsOneWidget);
      expect(find.byKey(const Key('search-truncated')), findsOneWidget);
      expect(find.byKey(const Key('search-continue')), findsOneWidget);
      expect(find.textContaining('当前仅显示部分结果'), findsOneWidget);
      await tester.tap(find.byKey(const Key('search-continue')));
      await tester.pumpAndSettle();
      expect(recorder.cursors, [null, 'cursor-2']);
      expect(find.byKey(const Key('search-empty')), findsNothing);
      expect(find.byKey(const Key('search-results')), findsOneWidget);
      expect(find.byKey(const Key('search-hit-msg-late')), findsOneWidget);
      expect(find.byKey(const Key('search-truncated')), findsNothing);
      expect(find.byKey(const Key('search-continue')), findsNothing);
    },
  );

  testWidgets(
    'an empty intermediate page keeps the notice and advances the cursor',
    (tester) async {
      final recorder = _Recorder()
        ..respond = (query, paged, cursor) async {
          switch (cursor) {
            case null:
              return SearchLoaded(
                [_hit(messageId: 'msg-1', seq: 1)],
                hasMore: true,
                nextCursor: 'cursor-2',
              );
            case 'cursor-2':
              return const SearchLoaded(
                <SearchHit>[],
                hasMore: true,
                nextCursor: 'cursor-3',
              );
            case 'cursor-3':
              return SearchLoaded([_hit(messageId: 'msg-2', seq: 2)]);
            default:
              fail('unexpected cursor $cursor');
          }
        };
      await _pump(tester, recorder);
      await _submit(tester, '鲸落');
      expect(find.byKey(const Key('search-hit-msg-1')), findsOneWidget);
      await tester.tap(find.byKey(const Key('search-continue')));
      await tester.pumpAndSettle();
      // The empty page neither drops page one nor pretends the search ended.
      expect(find.byKey(const Key('search-hit-msg-1')), findsOneWidget);
      expect(find.textContaining('命中 1 条'), findsOneWidget);
      expect(find.byKey(const Key('search-truncated')), findsOneWidget);
      expect(find.byKey(const Key('search-continue')), findsOneWidget);
      await tester.tap(find.byKey(const Key('search-continue')));
      await tester.pumpAndSettle();
      expect(recorder.cursors, [null, 'cursor-2', 'cursor-3']);
      expect(find.textContaining('命中 2 条'), findsOneWidget);
      expect(find.byKey(const Key('search-hit-msg-2')), findsOneWidget);
      expect(find.byKey(const Key('search-truncated')), findsNothing);
      expect(find.byKey(const Key('search-continue')), findsNothing);
    },
  );

  testWidgets(
    'a new submit replaces the old page and never reuses its cursor',
    (tester) async {
      final recorder = _Recorder()
        ..respond = (query, paged, cursor) async {
          if (query == 'old') {
            return SearchLoaded(
              [_hit(messageId: 'old-1', seq: 1)],
              hasMore: true,
              nextCursor: 'old-cursor',
            );
          }
          expect(query, 'new');
          expect(cursor, isNull);
          return SearchLoaded([_hit(messageId: 'new-1', seq: 2)]);
        };
      await _pump(tester, recorder);
      await _submit(tester, 'old');
      expect(find.byKey(const Key('search-hit-old-1')), findsOneWidget);
      expect(find.byKey(const Key('search-continue')), findsOneWidget);
      await _submit(tester, 'new');
      expect(recorder.queries, ['old', 'new']);
      expect(recorder.cursors, [null, null]);
      expect(find.byKey(const Key('search-hit-old-1')), findsNothing);
      expect(find.byKey(const Key('search-hit-new-1')), findsOneWidget);
      expect(find.byKey(const Key('search-truncated')), findsNothing);
      expect(find.byKey(const Key('search-continue')), findsNothing);
    },
  );

  testWidgets(
    'editing the field alone does not change what continue searches',
    (tester) async {
      final recorder = _Recorder()
        ..respond = (query, paged, cursor) async {
          expect(query, '鲸落');
          if (cursor == null) {
            return SearchLoaded(
              [_hit(messageId: 'msg-1', seq: 1)],
              hasMore: true,
              nextCursor: 'cursor-2',
            );
          }
          return SearchLoaded([_hit(messageId: 'msg-2', seq: 2)]);
        };
      await _pump(tester, recorder);
      await _submit(tester, '鲸落');
      expect(find.byKey(const Key('search-continue')), findsOneWidget);
      await tester.enterText(find.byKey(const Key('search-query')), '另一个词');
      await tester.pump();
      // The displayed result still belongs to the submitted query; editing the
      // field alone neither clears it nor re-points the cursor.
      expect(find.byKey(const Key('search-hit-msg-1')), findsOneWidget);
      await tester.tap(find.byKey(const Key('search-continue')));
      await tester.pumpAndSettle();
      expect(recorder.queries, ['鲸落', '鲸落']);
      expect(recorder.cursors, [null, 'cursor-2']);
      expect(find.byKey(const Key('search-hit-msg-2')), findsOneWidget);
    },
  );

  testWidgets(
    'a lock while continue is in flight discards the page and all results',
    (tester) async {
      final session = _SearchSession();
      final pending = Completer<SearchOutcome>();
      final recorder = _Recorder()
        ..respond = (query, paged, cursor) {
          if (cursor == null) {
            return Future.value(
              SearchLoaded(
                [_hit(messageId: 'msg-1', seq: 1)],
                hasMore: true,
                nextCursor: 'cursor-2',
              ),
            );
          }
          return pending.future;
        };
      await _openSearchRoute(tester, recorder, session);
      await _submit(tester, 'private query');
      expect(find.byKey(const Key('search-continue')), findsOneWidget);
      await tester.tap(find.byKey(const Key('search-continue')));
      await tester.pump();
      expect(recorder.queries, ['private query', 'private query']);
      expect(recorder.cursors, [null, 'cursor-2']);

      session.changeLock(true);
      pending.complete(SearchLoaded([_hit(messageId: 'msg-2', seq: 2)]));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('search-hit-msg-1')), findsNothing);
      expect(find.byKey(const Key('search-hit-msg-2')), findsNothing);
      expect(find.byKey(const Key('search-truncated')), findsNothing);
      expect(find.byKey(const Key('search-continue')), findsNothing);
      expect(find.byKey(const Key('search-invalidated')), findsOneWidget);
      expect(recorder.queries, ['private query', 'private query']);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'a stale continue callback after rapid lock and unlock sends nothing',
    (tester) async {
      final session = _SearchSession();
      final recorder = _Recorder()
        ..outcome = SearchLoaded(
          [_hit(messageId: 'msg-1', seq: 1)],
          hasMore: true,
          nextCursor: 'cursor-2',
        );
      await _openSearchRoute(tester, recorder, session);
      await _submit(tester, 'private query');
      final continueButton = find.byKey(const Key('search-continue'));
      expect(continueButton, findsOneWidget);
      final staleContinue = tester
          .widget<OutlinedButton>(continueButton)
          .onPressed!;

      session.changeLock(true);
      session.changeLock(false);
      staleContinue();
      await tester.pumpAndSettle();

      expect(recorder.queries, ['private query']);
      expect(recorder.cursors, [null]);
      expect(find.byKey(const Key('search-hit-msg-1')), findsNothing);
      expect(find.byKey(const Key('search-truncated')), findsNothing);
      expect(find.byKey(const Key('search-continue')), findsNothing);
      expect(find.byKey(const Key('search-invalidated')), findsOneWidget);
    },
  );

  testWidgets(
    'an account switch during continue drops the in-flight next page',
    (tester) async {
      final session = _SearchSession();
      final pending = Completer<SearchOutcome>();
      final recorder = _Recorder()
        ..respond = (query, paged, cursor) {
          if (cursor == null) {
            return Future.value(
              SearchLoaded(
                [_hit(messageId: 'msg-1', seq: 1)],
                hasMore: true,
                nextCursor: 'cursor-2',
              ),
            );
          }
          return pending.future;
        };
      await _openSearchRoute(tester, recorder, session);
      await _submit(tester, 'account query');
      await tester.tap(find.byKey(const Key('search-continue')));
      await tester.pump();
      expect(recorder.cursors, [null, 'cursor-2']);

      session.changeSession('different-account', 1);
      pending.complete(SearchLoaded([_hit(messageId: 'msg-2', seq: 2)]));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('search-hit-msg-1')), findsNothing);
      expect(find.byKey(const Key('search-hit-msg-2')), findsNothing);
      expect(find.byKey(const Key('search-continue')), findsNothing);
      expect(find.byKey(const Key('search-invalidated')), findsOneWidget);
      expect(recorder.queries, ['account query', 'account query']);
    },
  );

  testWidgets('continue is disabled while busy and cannot double-fetch', (
    tester,
  ) async {
    // The added domain/filter controls take vertical space; keep both pages'
    // rows built so the assertions exercise behavior rather than lazy layout.
    tester.view.physicalSize = const Size(800, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final pending = Completer<SearchOutcome>();
    final recorder = _Recorder()
      ..respond = (query, paged, cursor) {
        if (cursor == null) {
          return Future.value(
            SearchLoaded(
              [_hit(messageId: 'msg-1', seq: 1)],
              hasMore: true,
              nextCursor: 'cursor-2',
            ),
          );
        }
        return pending.future;
      };
    await _pump(tester, recorder);
    await _submit(tester, '鲸落');
    await tester.tap(find.byKey(const Key('search-continue')));
    await tester.pump();
    expect(recorder.queries, ['鲸落', '鲸落']);
    expect(recorder.cursors, [null, 'cursor-2']);

    // Busy: both actions are disabled and stale callbacks are inert.
    final submit = tester.widget<FilledButton>(
      find.byKey(const Key('search-submit')),
    );
    final again = tester.widget<OutlinedButton>(
      find.byKey(const Key('search-continue')),
    );
    expect(submit.onPressed, isNull);
    expect(again.onPressed, isNull);
    expect(find.text('搜索中…'), findsNWidgets(2));
    tester
        .widget<TextField>(find.byKey(const Key('search-query')))
        .onSubmitted!('another query');
    await tester.pump();
    expect(recorder.queries, ['鲸落', '鲸落']);
    // The first page stays visible while the next page is in flight.
    expect(find.byKey(const Key('search-hit-msg-1')), findsOneWidget);

    pending.complete(SearchLoaded([_hit(messageId: 'msg-2', seq: 2)]));
    await tester.pumpAndSettle();
    expect(recorder.queries, ['鲸落', '鲸落']);
    expect(find.byKey(const Key('search-hit-msg-1')), findsOneWidget);
    expect(find.byKey(const Key('search-hit-msg-2')), findsOneWidget);
    expect(find.byKey(const Key('search-continue')), findsNothing);
    expect(find.text('继续搜索'), findsNothing);
  });

  for (final (label, outcome, key) in [
    ('denied', const SearchUnauthenticated(), 'search-denied'),
    ('invalid', const SearchInvalidArgument(), 'search-invalid'),
    ('unavailable', const SearchUnavailable(), 'search-unavailable'),
    ('malformed', const SearchMalformed(), 'search-malformed'),
  ]) {
    testWidgets(
      'a failed continuation is reported as $label, not as completion',
      (tester) async {
        final recorder = _Recorder()
          ..respond = (query, paged, cursor) async {
            if (cursor == null) {
              return SearchLoaded(
                [_hit(messageId: 'msg-1', seq: 1)],
                hasMore: true,
                nextCursor: 'cursor-2',
              );
            }
            return outcome;
          };
        await _pump(tester, recorder);
        await _submit(tester, '鲸落');
        expect(find.byKey(const Key('search-hit-msg-1')), findsOneWidget);
        await tester.tap(find.byKey(const Key('search-continue')));
        await tester.pumpAndSettle();
        expect(find.byKey(Key(key)), findsOneWidget, reason: key);
        expect(find.byKey(const Key('search-results')), findsNothing);
        expect(find.byKey(const Key('search-hit-msg-1')), findsNothing);
        expect(find.byKey(const Key('search-truncated')), findsNothing);
        expect(find.byKey(const Key('search-continue')), findsNothing);
        expect(find.byKey(const Key('search-empty')), findsNothing);
        // Nothing is left half-trusted: an explicit search can start over.
        await _submit(tester, '鲸落');
        expect(find.byKey(const Key('search-results')), findsOneWidget);
        expect(find.byKey(const Key('search-hit-msg-1')), findsOneWidget);
      },
    );
  }

  for (final (code, key) in [
    (FailureCode.invalidArgument, 'search-invalid'),
    (FailureCode.unauthenticated, 'search-denied'),
    (FailureCode.forbidden, 'search-denied'),
    (FailureCode.internal, 'search-unavailable'),
  ]) {
    testWidgets(
      'a host error thrown by continue is classified as ${code.name}',
      (tester) async {
        final recorder = _Recorder()
          ..respond = (query, paged, cursor) async {
            if (cursor == null) {
              return SearchLoaded(
                [_hit(messageId: 'msg-1', seq: 1)],
                hasMore: true,
                nextCursor: 'cursor-2',
              );
            }
            throw HostRequestException(
              Failure(code, 'secret-transport-detail-${code.name}'),
            );
          };
        await _pump(tester, recorder);
        await _submit(tester, '鲸落');
        await tester.tap(find.byKey(const Key('search-continue')));
        await tester.pumpAndSettle();
        expect(find.byKey(Key(key)), findsOneWidget, reason: code.name);
        expect(find.byKey(const Key('search-results')), findsNothing);
        expect(find.byKey(const Key('search-continue')), findsNothing);
        expect(find.textContaining('secret-transport-detail'), findsNothing);
      },
    );
  }
}
