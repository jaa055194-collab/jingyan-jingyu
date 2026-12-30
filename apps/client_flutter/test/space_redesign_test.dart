import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/moments/moments_screen.dart';
import 'package:client_flutter/features/space/space_screen.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/moments_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

import 'moments_screen_test.dart' show comment, feed, moment;

Future<void> _space(
  WidgetTester tester,
  MomentsScreen screen, {
  double scale = 1,
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(390, 844);
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      theme: buildAppTheme(Brightness.light),
      home: MediaQuery(
        data: MediaQueryData(
          textScaler: TextScaler.linear(scale),
          disableAnimations: true,
        ),
        child: SpaceScreen(
          moments: screen,
          onOpenWorld: () {},
          onOpenCompanion: () {},
          offline: screen.offline,
        ),
      ),
    ),
  );
  await tester.pump();
}

void main() {
  testWidgets('an uncertain comment requires a read before sending again', (
    tester,
  ) async {
    int writes = 0;
    int reads = 0;
    await _space(
      tester,
      MomentsScreen(
        loadFeed: ({afterSeq, limit = 20, topic}) async => feed([moment()]),
        myAccountId: 'owner',
        loadComments: (_) async {
          reads++;
          return writes == 0 ? [] : [comment(authorId: 'owner', text: '我的评论')];
        },
        addComment: (_, _) async {
          writes++;
          throw const FormatException();
        },
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('moments-comments-moment-1')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const Key('moments-comment-input')),
      '我的评论',
    );
    await tester.tap(find.byKey(const Key('moments-comment-send')));
    await tester.pumpAndSettle();
    expect(find.text('核对'), findsOneWidget);
    await tester.tap(find.text('核对'));
    await tester.pumpAndSettle();
    expect(writes, 1);
    expect(reads, 2);
    expect(find.text('我的评论'), findsOneWidget);
  });

  testWidgets(
    'space keeps each reaction beside its post, with no placeholder on text-only rows',
    (tester) async {
      final image = Completer<Uint8List>();
      final session = ValueNotifier<int>(1);
      addTearDown(session.dispose);
      var loads = 0;
      final illustrated = Moment(
        id: 'illustration',
        authorId: 'ai-1',
        authorName: '小鲸',
        text: '看今天的晚霞',
        visibility: MomentVisibility.friends,
        topics: const [],
        seq: 8,
        createdAt: DateTime.utc(2026, 12, 1),
        likeCount: 2,
        commentCount: 1,
        likedByMe: false,
        attachmentId: 'attachment-1',
        generated: true,
        generatedLabel: '生成',
      );
      await _space(
        tester,
        MomentsScreen(
          loadFeed: ({afterSeq, limit = 20, topic}) async =>
              feed([illustrated, moment(id: 'text', text: '纯文字的近况')]),
          myAccountId: 'owner',
          loadAttachment: (id) {
            loads++;
            return image.future;
          },
          sessionContext: () => session.value,
          sessionChanges: session,
        ),
      );
      expect(find.text('空间'), findsOneWidget);
      expect(find.byKey(const Key('moments-refresh')), findsOneWidget);
      expect(
        find.byKey(const Key('moments-like-illustration')),
        findsOneWidget,
      );
      expect(find.byKey(const Key('moments-comments-text')), findsOneWidget);
      expect(find.byKey(const Key('moments-image-box-text')), findsNothing);
      expect(find.byKey(const Key('moments-meta-text')), findsNothing);
      final box = find.byKey(const Key('moments-image-box-illustration'));
      final before = tester.getRect(box);
      expect(
        before.bottom,
        lessThan(tester.getTopLeft(find.text('小鲸').first).dy),
      );
      image.complete(
        File('test/fixtures/ac12_producers_illustration.png').readAsBytesSync(),
      );
      await tester.pumpAndSettle();
      expect(tester.getRect(box), before);
      expect(loads, 1);
      await tester.tap(find.byKey(const Key('moments-image-illustration')));
      await tester.pumpAndSettle();
      expect(find.byTooltip('关闭大图'), findsOneWidget);
      session.value = 2;
      await tester.pumpAndSettle();
      expect(find.byTooltip('关闭大图'), findsNothing);
      expect(find.text('纯文字的近况'), findsNothing);
      expect(find.byKey(const Key('moments-session-invalid')), findsOneWidget);
    },
  );

  testWidgets('a denied refresh removes previously visible rows', (
    tester,
  ) async {
    var denied = false;
    await _space(
      tester,
      MomentsScreen(
        loadFeed: ({afterSeq, limit = 20, topic}) async {
          if (denied) {
            throw const HostRequestException(
              Failure(FailureCode.forbidden, 'denied'),
            );
          }
          return feed([moment(text: '已失去访问权的动态')]);
        },
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('已失去访问权的动态'), findsOneWidget);
    denied = true;
    await tester.tap(find.byKey(const Key('moments-refresh')));
    await tester.pumpAndSettle();
    expect(find.text('已失去访问权的动态'), findsNothing);
    expect(find.byKey(const Key('moments-denied')), findsOneWidget);
  });

  testWidgets(
    'unknown publication is checked against new rows before another send',
    (tester) async {
      var posts = 0;
      var reads = 0;
      await _space(
        tester,
        MomentsScreen(
          loadFeed: ({afterSeq, limit = 20, topic}) async {
            reads++;
            return feed(posts == 0 ? [] : [moment(text: '给伙伴的近况')]);
          },
          publish:
              ({required text, required visibility, required topics}) async {
                posts++;
                expect(visibility, MomentVisibility.friends);
                throw const FormatException();
              },
          myAccountId: 'owner',
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('moments-open-compose')));
      await tester.pumpAndSettle();
      expect(find.textContaining('以本人身份发布 · owner'), findsOneWidget);
      await tester.enterText(
        find.byKey(const Key('moments-compose-text')),
        '给伙伴的近况',
      );
      await tester.tap(find.byKey(const Key('moments-compose-submit')));
      await tester.pumpAndSettle();
      expect(find.text('核对时间线'), findsOneWidget);
      await tester.tap(find.text('核对时间线'));
      await tester.pumpAndSettle();
      expect(posts, 1);
      expect(reads, 2);
      expect(find.textContaining('时间线中有相同内容'), findsOneWidget);
    },
  );

  testWidgets(
    'pending items have no network reactions and scale to 200 percent',
    (tester) async {
      await _space(
        tester,
        MomentsScreen(
          loadFeed: ({afterSeq, limit = 20, topic}) async => feed([moment()]),
          isPending: (_) => true,
          pendingCount: 1,
          like: (_) async => throw StateError('unexpected write'),
          loadComments: (_) async => throw StateError('unexpected read'),
          publish: ({
            required text,
            required visibility,
            required topics,
          }) async => moment(),
          myAccountId: 'owner',
        ),
        scale: 2,
      );
      await tester.pumpAndSettle();
      for (final action in ['like', 'comments']) {
        expect(
          tester
              .widget<TextButton>(find.byKey(Key('moments-$action-moment-1')))
              .onPressed,
          isNull,
        );
      }
      expect(tester.takeException(), isNull);
    },
  );
}
