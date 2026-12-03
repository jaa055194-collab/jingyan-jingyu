// v3 视觉行为测试：时光（动态）feed 的焦点、按时间组织、一次展开、大字号与
// 减少动效。只断言结构与可见状态；数据全部来自测试注入的 host 回执。
import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/moments/moments_screen.dart';
import 'package:client_flutter/net/moments_api.dart';
import 'package:client_flutter/ui/jy_presence.dart';
import 'package:client_flutter/ui/jy_surfaces.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

Moment _moment({
  String id = 'm-1',
  String authorId = 'owner',
  String authorName = '小鲸',
  MomentVisibility visibility = MomentVisibility.friends,
  String text = '今天的晚霞很好看',
  List<String> topics = const [],
  int seq = 1,
  DateTime? createdAt,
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
  createdAt: createdAt ?? DateTime.utc(2026, 11, 20, 8),
  likeCount: likeCount,
  commentCount: commentCount,
  likedByMe: likedByMe,
);

MomentFeed _feed(List<Moment> moments) =>
    MomentFeed(moments: moments, hasMore: false, nextAfterSeq: null);

Future<void> _pumpMoments(
  WidgetTester tester, {
  required List<Moment> moments,
  double width = 390,
  double height = 844,
  double textScale = 1,
  bool reduceMotion = false,
  bool offline = false,
  bool settle = true,
}) async {
  tester.view.physicalSize = Size(width, height);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      theme: buildAppTheme(Brightness.light),
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(
          textScaler: TextScaler.linear(textScale),
          disableAnimations: reduceMotion,
        ),
        child: child!,
      ),
      home: Scaffold(
        body: MomentsScreen(
          key: UniqueKey(),
          loadFeed: ({afterSeq, limit = 20, topic}) async => _feed(moments),
          publish: ({
            required text,
            required visibility,
            required topics,
          }) async => _moment(id: 'composed', text: text, authorId: 'owner'),
          deleteMoment: (_) async {},
          myAccountId: 'owner',
          offline: offline,
          cachedAt: offline ? DateTime.utc(2026, 11, 20, 8, 30) : null,
        ),
      ),
    ),
  );
  if (settle) await tester.pumpAndSettle();
}

void main() {
  group('feed hierarchy', () {
    testWidgets('the newest entry is the single open focal item', (
      tester,
    ) async {
      await _pumpMoments(
        tester,
        moments: [
          _moment(
            id: 'm-1',
            text: '最新一条的完整正文',
            topics: ['日常'],
            likeCount: 3,
            commentCount: 2,
          ),
          _moment(
            id: 'm-2',
            authorName: '阿岚',
            text: '更早一条的预览正文',
            seq: 2,
            createdAt: DateTime.utc(2026, 11, 19, 9),
          ),
          _moment(
            id: 'm-3',
            authorName: '林雾',
            text: '同一天的更早一条。',
            seq: 3,
            createdAt: DateTime.utc(2026, 11, 19, 7),
          ),
        ],
      );

      // The newest entry says so in plain text and is open with its actions.
      expect(find.textContaining('最新 · 2026-11-20 08:00 UTC'), findsOneWidget);
      expect(find.text('最新一条的完整正文'), findsOneWidget);
      expect(find.byKey(const ValueKey('moments-like-m-1')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('moments-comments-m-1')),
        findsOneWidget,
      );
      // The older entries are previews: no actions until one is opened.
      expect(find.text('更早一条的预览正文'), findsOneWidget);
      expect(find.byKey(const ValueKey('moments-like-m-2')), findsNothing);
      expect(find.byKey(const ValueKey('moments-like-m-3')), findsNothing);

      // The list is organised by the rows' own UTC dates: one heading per day.
      expect(find.textContaining('2026-11-20 · 周'), findsOneWidget);
      expect(find.textContaining('2026-11-19 · 周'), findsOneWidget);

      // Ordinary circular initials, not the companion light core.
      expect(find.byType(JyPresenceOrb), findsNothing);
      expect(find.byType(JyAvatar), findsNWidgets(3));
      // Hairline separators between entries, no slab-card wall.
      expect(find.byType(Divider), findsWidgets);
      expect(find.byType(JySlab), findsNothing);
    });

    testWidgets('the focal entry uses the larger title role', (tester) async {
      await _pumpMoments(
        tester,
        moments: [
          _moment(id: 'm-1', authorName: '小鲸'),
          _moment(
            id: 'm-2',
            authorName: '阿岚',
            seq: 2,
            createdAt: DateTime.utc(2026, 11, 19, 9),
          ),
        ],
      );
      final focalTitle = tester.widget<Text>(find.text('小鲸'));
      final olderTitle = tester.widget<Text>(find.text('阿岚'));
      expect(focalTitle.style?.fontSize, 20);
      expect(olderTitle.style?.fontSize, 16);
    });
  });

  group('one-at-a-time detail', () {
    testWidgets('opening an older entry keeps the focal open', (tester) async {
      await _pumpMoments(
        tester,
        moments: [
          _moment(id: 'm-1', text: '焦点正文'),
          _moment(id: 'm-2', text: '第二条正文', seq: 2),
          _moment(id: 'm-3', text: '第三条正文', seq: 3),
        ],
      );

      await tester.tap(find.byKey(const ValueKey('moment-m-2')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('moments-like-m-2')), findsOneWidget);
      // The focal entry never closes; the third entry stays collapsed.
      expect(find.byKey(const ValueKey('moments-like-m-1')), findsOneWidget);
      expect(find.byKey(const ValueKey('moments-like-m-3')), findsNothing);

      await tester.tap(find.byKey(const ValueKey('moment-m-3')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('moments-like-m-3')), findsOneWidget);
      expect(find.byKey(const ValueKey('moments-like-m-2')), findsNothing);
      expect(find.byKey(const ValueKey('moments-like-m-1')), findsOneWidget);

      // 收起 closes the opened entry and leaves the focal entry alone.
      await tester.tap(find.byKey(const ValueKey('moments-collapse-m-3')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('moments-like-m-3')), findsNothing);
      expect(find.byKey(const ValueKey('moments-like-m-1')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('expanding and collapsing keeps the list position', (
      tester,
    ) async {
      await _pumpMoments(
        tester,
        moments: [
          for (var i = 0; i < 10; i++)
            _moment(
              id: 'm-$i',
              text: '第 $i 条动态的正文，长度足够占据列表中的一段高度。',
              seq: i + 1,
              createdAt: DateTime.utc(2026, 11, 20 - i, 8),
            ),
        ],
      );
      final feed = find.byKey(const Key('moments-feed'));
      final scrollableFinder = find.descendant(
        of: feed,
        matching: find.byType(Scrollable),
      );
      final row = find.byKey(const ValueKey('moment-m-4'));
      await tester.scrollUntilVisible(row, 200, scrollable: scrollableFinder);
      await tester.pumpAndSettle();
      final scrollable = tester.state<ScrollableState>(scrollableFinder);
      final before = scrollable.position.pixels;
      expect(before, greaterThan(0));

      await tester.tap(row);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('moments-like-m-4')), findsOneWidget);
      expect(scrollable.position.pixels, closeTo(before, 0.5));

      await tester.tap(find.byKey(const ValueKey('moments-collapse-m-4')));
      await tester.pumpAndSettle();
      expect(scrollable.position.pixels, closeTo(before, 0.5));
    });
  });

  group('large text and reduced motion', () {
    testWidgets('200% text on a phone does not overflow', (tester) async {
      await _pumpMoments(
        tester,
        width: 390,
        height: 844,
        textScale: 2,
        offline: true,
        moments: [
          _moment(
            id: 'm-1',
            text: '很长的焦点正文，用来确认大字号下正文会换行而不是被裁切。',
            topics: ['日常', '旅行'],
            likeCount: 12,
            commentCount: 3,
          ),
          _moment(id: 'm-2', text: '第二条动态正文。', seq: 2),
        ],
      );
      expect(find.byKey(const Key('moments-refresh')), findsOneWidget);
      expect(find.byKey(const Key('moments-open-compose')), findsOneWidget);
      expect(find.byKey(const Key('moments-offline-banner')), findsOneWidget);
      expect(find.byKey(const ValueKey('moments-delete-m-1')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('reduced motion still opens and closes one entry', (
      tester,
    ) async {
      await _pumpMoments(
        tester,
        reduceMotion: true,
        moments: [
          _moment(id: 'm-1', text: '焦点正文'),
          _moment(id: 'm-2', text: '第二条正文', seq: 2),
        ],
      );
      expect(tester.binding.transientCallbackCount, 0);
      await tester.tap(find.byKey(const ValueKey('moment-m-2')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('moments-like-m-2')), findsOneWidget);
      expect(tester.binding.transientCallbackCount, 0);
      expect(tester.takeException(), isNull);
    });
  });
}
