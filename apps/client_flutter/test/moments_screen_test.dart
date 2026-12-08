import 'dart:async';

import 'package:client_flutter/features/moments/moments_screen.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/moments_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

Moment moment({
  String id = 'moment-1',
  String authorId = 'owner',
  String authorName = '小鲸',
  MomentVisibility visibility = MomentVisibility.friends,
  String text = '今天的晚霞很好看',
  List<String> topics = const ['旅行'],
  int seq = 1,
  int likeCount = 0,
  int commentCount = 0,
  bool likedByMe = false,
}) => Moment(
  id: id,
  authorId: authorId,
  authorName: authorName,
  visibility: visibility,
  text: text,
  topics: topics,
  seq: seq,
  createdAt: DateTime.utc(2026, 11, 20, 8),
  likeCount: likeCount,
  commentCount: commentCount,
  likedByMe: likedByMe,
);

MomentComment comment({
  String id = 'comment-1',
  String momentId = 'moment-1',
  String authorId = 'friend',
  String authorName = '好友',
  String text = '真好看',
}) => MomentComment(
  id: id,
  momentId: momentId,
  authorId: authorId,
  authorName: authorName,
  text: text,
  createdAt: DateTime.utc(2026, 11, 20, 9),
);

MomentFeed feed(List<Moment> moments) =>
    MomentFeed(moments: moments, hasMore: false, nextAfterSeq: null);

Future<void> pumpMoments(
  WidgetTester tester, {
  Future<MomentFeed> Function({int? afterSeq, int limit, String? topic})?
  loadFeed,
  Future<Moment> Function({
    required String text,
    required MomentVisibility visibility,
    required List<String> topics,
  })?
  publish,
  Future<void> Function(String momentId)? deleteMoment,
  Future<MomentLikeState> Function(String momentId)? like,
  Future<MomentLikeState> Function(String momentId)? unlike,
  Future<List<MomentComment>> Function(String momentId)? loadComments,
  Future<MomentComment> Function(String momentId, String text)? addComment,
  Future<void> Function(String momentId, String commentId)? deleteComment,
  String? myAccountId = 'owner',
  Object? Function()? sessionContext,
  Listenable? sessionChanges,
  bool offline = false,
  DateTime? cachedAt,
  bool Function(String id)? isPending,
  int pendingCount = 0,
  int failedCount = 0,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: MomentsScreen(
          key: UniqueKey(),
          loadFeed:
              loadFeed ??
              ({afterSeq, limit = 20, topic}) async => feed(const []),
          publish: publish,
          deleteMoment: deleteMoment,
          like: like,
          unlike: unlike,
          loadComments: loadComments,
          addComment: addComment,
          deleteComment: deleteComment,
          myAccountId: myAccountId,
          sessionContext: sessionContext,
          sessionChanges: sessionChanges,
          offline: offline,
          cachedAt: cachedAt,
          isPending: isPending,
          pendingCount: pendingCount,
          failedCount: failedCount,
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('without a host loader the surface is an honest unbound state', (
    tester,
  ) async {
    await tester.pumpWidget(const MaterialApp(home: MomentsScreen()));
    await tester.pumpAndSettle();
    expect(find.textContaining('当前未连接宿主'), findsOneWidget);
    expect(find.byKey(const Key('moments-open-compose')), findsNothing);
  });

  testWidgets('renders the host feed with author, time, topics and counts', (
    tester,
  ) async {
    await pumpMoments(
      tester,
      loadFeed: ({afterSeq, limit = 20, topic}) async => feed([
        moment(
          likeCount: 3,
          commentCount: 2,
          likedByMe: true,
          topics: ['旅行', '晚霞'],
        ),
      ]),
    );
    expect(find.byKey(const Key('moments-feed')), findsOneWidget);
    expect(find.text('小鲸'), findsOneWidget);
    expect(find.text('今天的晚霞很好看'), findsOneWidget);
    expect(find.text('#旅行'), findsOneWidget);
    expect(find.text('#晚霞'), findsOneWidget);
    expect(find.textContaining('好友可见'), findsOneWidget);
    expect(find.textContaining('2026-11-20 08:00 UTC'), findsOneWidget);
    expect(find.textContaining('已赞 3'), findsOneWidget);
    expect(find.textContaining('评论 2'), findsOneWidget);
  });

  testWidgets('empty feed is reported honestly', (tester) async {
    await pumpMoments(
      tester,
      loadFeed: ({afterSeq, limit = 20, topic}) async => feed(const []),
    );
    expect(find.byKey(const Key('moments-empty')), findsOneWidget);
    expect(find.textContaining('还没有动态'), findsOneWidget);
  });

  testWidgets('denied, offline and malformed reads stay distinct', (
    tester,
  ) async {
    await pumpMoments(
      tester,
      loadFeed: ({afterSeq, limit = 20, topic}) async =>
          throw const HostRequestException(
            Failure(FailureCode.unauthenticated, 'upstream-secret'),
          ),
    );
    expect(find.textContaining('未认证或无权限'), findsOneWidget);
    expect(find.textContaining('upstream-secret'), findsNothing);

    await pumpMoments(
      tester,
      loadFeed: ({afterSeq, limit = 20, topic}) async =>
          throw const HostRequestException(
            Failure(FailureCode.unavailable, 'offline'),
          ),
    );
    expect(find.textContaining('暂时无法读取动态'), findsOneWidget);

    await pumpMoments(
      tester,
      loadFeed: ({afterSeq, limit = 20, topic}) async =>
          throw const FormatException('private-upstream'),
    );
    expect(find.textContaining('动态响应无效'), findsOneWidget);
    expect(find.textContaining('private-upstream'), findsNothing);
  });

  testWidgets('an internal host failure is not reported as an outage', (
    tester,
  ) async {
    await pumpMoments(
      tester,
      loadFeed: ({afterSeq, limit = 20, topic}) async =>
          throw const HostRequestException(
            Failure(FailureCode.internal, 'upstream-secret'),
          ),
    );
    expect(find.textContaining('宿主内部错误，请稍后重试'), findsOneWidget);
    expect(find.textContaining('宿主暂不可用'), findsNothing);
    expect(find.textContaining('upstream-secret'), findsNothing);
  });

  testWidgets('publish validates locally and only updates after host receipt', (
    tester,
  ) async {
    final calls = <(String, MomentVisibility, List<String>)>[];
    final created = moment(
      id: 'moment-new',
      text: '新发布的动态',
      visibility: MomentVisibility.all,
      topics: ['旅行'],
      seq: 2,
    );
    await pumpMoments(
      tester,
      loadFeed: ({afterSeq, limit = 20, topic}) async => feed(const []),
      publish: ({required text, required visibility, required topics}) async {
        calls.add((text, visibility, topics));
        return created;
      },
    );
    await tester.tap(find.byKey(const Key('moments-open-compose')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('moments-compose-sheet')), findsOneWidget);

    await tester.tap(find.byKey(const Key('moments-compose-submit')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('moments-compose-error')), findsOneWidget);
    expect(calls, isEmpty);

    await tester.enterText(
      find.byKey(const Key('moments-compose-text')),
      'x' * 2001,
    );
    await tester.tap(find.byKey(const Key('moments-compose-submit')));
    await tester.pumpAndSettle();
    expect(find.textContaining('正文不能超过 2000 字'), findsOneWidget);
    expect(calls, isEmpty);

    await tester.enterText(
      find.byKey(const Key('moments-compose-text')),
      '新发布的动态',
    );
    await tester.enterText(
      find.byKey(const Key('moments-compose-topics')),
      'a b c d e f',
    );
    await tester.tap(find.byKey(const Key('moments-compose-submit')));
    await tester.pumpAndSettle();
    expect(find.textContaining('话题最多 5 个'), findsOneWidget);
    expect(calls, isEmpty);

    await tester.enterText(
      find.byKey(const Key('moments-compose-topics')),
      '旅行',
    );
    await tester.tap(find.byKey(const Key('moments-compose-all')));
    await tester.tap(find.byKey(const Key('moments-compose-submit')));
    await tester.pumpAndSettle();
    expect(calls, hasLength(1));
    expect(calls.single.$1, '新发布的动态');
    expect(calls.single.$2, MomentVisibility.all);
    expect(calls.single.$3, ['旅行']);
    expect(find.byKey(const Key('moments-compose-sheet')), findsNothing);
    expect(find.text('新发布的动态'), findsOneWidget);
  });

  testWidgets(
    'publish failure keeps the sheet open and shows no fake success',
    (tester) async {
      await pumpMoments(
        tester,
        loadFeed: ({afterSeq, limit = 20, topic}) async => feed(const []),
        publish:
            ({required text, required visibility, required topics}) async =>
                throw const HostRequestException(
                  Failure(FailureCode.unavailable, 'offline-secret'),
                ),
      );
      await tester.tap(find.byKey(const Key('moments-open-compose')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('moments-compose-text')),
        '会失败的动态',
      );
      await tester.tap(find.byKey(const Key('moments-compose-submit')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('moments-compose-sheet')), findsOneWidget);
      expect(find.textContaining('发布失败'), findsOneWidget);
      expect(find.textContaining('offline-secret'), findsNothing);
      expect(find.text('会失败的动态'), findsOneWidget); // still the draft field
    },
  );

  testWidgets('like only updates the count after the host receipt', (
    tester,
  ) async {
    final completer = Completer<MomentLikeState>();
    await pumpMoments(
      tester,
      loadFeed: ({afterSeq, limit = 20, topic}) async =>
          feed([moment(likeCount: 1)]),
      like: (_) => completer.future,
    );
    expect(find.textContaining('赞 1'), findsOneWidget);
    await tester.tap(find.byKey(const Key('moments-like-moment-1')));
    await tester.pump();
    expect(find.textContaining('赞 1'), findsOneWidget);
    expect(find.textContaining('已赞'), findsNothing);
    completer.complete(const MomentLikeState(liked: true, likeCount: 2));
    await tester.pumpAndSettle();
    expect(find.textContaining('已赞 2'), findsOneWidget);
  });

  testWidgets('like failure leaves the previous state and hides details', (
    tester,
  ) async {
    var calls = 0;
    await pumpMoments(
      tester,
      loadFeed: ({afterSeq, limit = 20, topic}) async =>
          feed([moment(likeCount: 1)]),
      like: (_) async {
        calls++;
        throw const HostRequestException(
          Failure(FailureCode.unavailable, 'secret-detail'),
        );
      },
    );
    await tester.tap(find.byKey(const Key('moments-like-moment-1')));
    await tester.pumpAndSettle();
    expect(calls, 1);
    expect(find.textContaining('赞 1'), findsOneWidget);
    expect(find.textContaining('点赞失败'), findsOneWidget);
    expect(find.textContaining('secret-detail'), findsNothing);
  });

  testWidgets('comments sheet loads, posts and deletes only after receipts', (
    tester,
  ) async {
    final added = <String>[];
    final deleted = <String>[];
    await pumpMoments(
      tester,
      loadFeed: ({afterSeq, limit = 20, topic}) async =>
          feed([moment(commentCount: 1)]),
      loadComments: (_) async => [comment()],
      addComment: (momentId, text) async {
        added.add('$momentId:$text');
        return comment(
          id: 'comment-2',
          text: text,
          authorId: 'owner',
          authorName: '我',
        );
      },
      deleteComment: (momentId, commentId) async {
        deleted.add('$momentId:$commentId');
      },
    );
    await tester.tap(find.byKey(const Key('moments-comments-moment-1')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('moments-comments-sheet')), findsOneWidget);
    expect(find.text('真好看'), findsOneWidget);
    await tester.enterText(
      find.byKey(const Key('moments-comment-input')),
      '新评论',
    );
    await tester.tap(find.byKey(const Key('moments-comment-send')));
    await tester.pumpAndSettle();
    expect(added, ['moment-1:新评论']);
    expect(find.text('新评论'), findsOneWidget);
    await tester.tap(find.byKey(const Key('moments-comment-delete-comment-2')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const Key('moments-comment-delete-confirmation')),
      findsOneWidget,
    );
    await tester.tap(find.byKey(const Key('moments-comment-delete-confirm')));
    await tester.pumpAndSettle();
    expect(deleted, ['moment-1:comment-2']);
    expect(find.text('新评论'), findsNothing);
  });

  testWidgets('deleting a moment needs explicit confirmation', (tester) async {
    final deleted = <String>[];
    await pumpMoments(
      tester,
      loadFeed: ({afterSeq, limit = 20, topic}) async => feed([moment()]),
      deleteMoment: (id) async => deleted.add(id),
    );
    await tester.tap(find.byKey(const Key('moments-delete-moment-1')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const Key('moments-delete-confirmation')),
      findsOneWidget,
    );
    await tester.tap(find.byKey(const Key('moments-delete-cancel')));
    await tester.pumpAndSettle();
    expect(deleted, isEmpty);
    expect(find.text('今天的晚霞很好看'), findsOneWidget);
    await tester.tap(find.byKey(const Key('moments-delete-moment-1')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('moments-delete-confirm')));
    await tester.pumpAndSettle();
    expect(deleted, ['moment-1']);
    expect(find.text('今天的晚霞很好看'), findsNothing);
  });

  testWidgets('other authors do not get a delete action', (tester) async {
    await pumpMoments(
      tester,
      loadFeed: ({afterSeq, limit = 20, topic}) async =>
          feed([moment(authorId: 'friend')]),
    );
    expect(find.byKey(const Key('moments-delete-moment-1')), findsNothing);
  });

  testWidgets('a changed session clears loaded content', (tester) async {
    final changes = ValueNotifier<int>(0);
    var context = Object();
    await pumpMoments(
      tester,
      loadFeed: ({afterSeq, limit = 20, topic}) async => feed([moment()]),
      sessionContext: () => context,
      sessionChanges: changes,
    );
    expect(find.text('今天的晚霞很好看'), findsOneWidget);
    context = Object();
    changes.value++;
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('moments-session-invalid')), findsOneWidget);
    expect(find.text('今天的晚霞很好看'), findsNothing);
  });

  group('offline states', () {
    testWidgets('offline banner shows last sync, pending and failed counts', (
      tester,
    ) async {
      await pumpMoments(
        tester,
        offline: true,
        cachedAt: DateTime.utc(2026, 11, 20, 8, 30),
        pendingCount: 2,
        failedCount: 1,
        loadFeed: ({afterSeq, limit = 20, topic}) async =>
            feed([moment()]),
      );
      expect(find.byKey(const Key('moments-offline-banner')), findsOneWidget);
      expect(find.textContaining('离线：显示本机加密缓存'), findsOneWidget);
      expect(find.textContaining('上次同步 11-20 08:30 UTC'), findsOneWidget);
      expect(find.textContaining('2 条动态待联网同步'), findsOneWidget);
      expect(find.textContaining('1 条同步失败'), findsOneWidget);
      expect(find.textContaining('点赞与评论需联网'), findsWidgets);
      expect(find.textContaining('离线：只展示本机加密缓存'), findsOneWidget);
    });

    testWidgets('pending rows get a 待同步 tag and synced rows do not', (
      tester,
    ) async {
      await pumpMoments(
        tester,
        isPending: (id) => id == 'mine-1',
        loadFeed: ({afterSeq, limit = 20, topic}) async => feed([
          moment(id: 'mine-1', text: '待同步的动态'),
          moment(id: 'mine-2', text: '已同步的动态'),
        ]),
      );
      expect(
        find.byKey(const ValueKey('moments-pending-mine-1')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('moments-pending-mine-2')),
        findsNothing,
      );
      expect(find.text('待同步'), findsOneWidget);
      // No banner when online with nothing queued.
      expect(find.byKey(const Key('moments-offline-banner')), findsNothing);
    });

    testWidgets('online pending count gets a sync banner without offline text', (
      tester,
    ) async {
      await pumpMoments(
        tester,
        pendingCount: 3,
        loadFeed: ({afterSeq, limit = 20, topic}) async =>
            feed([moment()]),
      );
      expect(find.byKey(const Key('moments-offline-banner')), findsOneWidget);
      expect(find.textContaining('3 条动态待联网同步'), findsOneWidget);
      expect(find.textContaining('离线：'), findsNothing);
    });

    testWidgets('offline disables like and comment while keeping delete', (
      tester,
    ) async {
      await pumpMoments(
        tester,
        offline: true,
        loadFeed: ({afterSeq, limit = 20, topic}) async =>
            feed([moment()]),
        like: (_) async => const MomentLikeState(liked: true, likeCount: 1),
        unlike: (_) async => const MomentLikeState(liked: false, likeCount: 0),
        loadComments: (_) async => [comment()],
        deleteMoment: (_) async {},
      );
      final likeButton = tester.widget<TextButton>(
        find.byKey(const Key('moments-like-moment-1')),
      );
      expect(likeButton.onPressed, isNull);
      final commentButton = tester.widget<TextButton>(
        find.byKey(const Key('moments-comments-moment-1')),
      );
      expect(commentButton.onPressed, isNull);
      expect(
        find.byKey(const Key('moments-delete-moment-1')),
        findsOneWidget,
      );
    });

    testWidgets('offline publish is available and reports local persistence', (
      tester,
    ) async {
      final calls = <String>[];
      final queued = moment(
        id: 'm1-1',
        authorId: 'owner',
        text: '新发布的离线动态',
        visibility: MomentVisibility.all,
        seq: 1,
      );
      await pumpMoments(
        tester,
        offline: true,
        isPending: (id) => id == 'm1-1',
        loadFeed: ({afterSeq, limit = 20, topic}) async => feed(const []),
        publish: ({required text, required visibility, required topics}) async {
          calls.add(text);
          return queued;
        },
      );
      await tester.tap(find.byKey(const Key('moments-open-compose')));
      await tester.pumpAndSettle();
      expect(
        find.textContaining('离线：发布会先存本机加密缓存'),
        findsOneWidget,
      );
      await tester.enterText(
        find.byKey(const Key('moments-compose-text')),
        '新发布的离线动态',
      );
      await tester.tap(find.byKey(const Key('moments-compose-submit')));
      await tester.pumpAndSettle();
      expect(calls, ['新发布的离线动态']);
      expect(find.text('新发布的离线动态'), findsOneWidget);
      expect(find.textContaining('已保存到本机，联网后自动同步'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('moments-pending-m1-1')),
        findsOneWidget,
      );
    });

    testWidgets('an offline empty cache is reported honestly', (tester) async {
      await pumpMoments(
        tester,
        offline: true,
        loadFeed: ({afterSeq, limit = 20, topic}) async => feed(const []),
      );
      expect(find.textContaining('本机还没有缓存动态'), findsOneWidget);
      expect(find.textContaining('当天没有可见动态'), findsNothing);
    });
  });
}
