import 'dart:io';
import 'dart:ui' as ui;

import 'package:client_flutter/app/runtime.dart';
import 'package:client_flutter/app/shell_app.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// Renders the real production `WhaleChatApp` + `ClientRuntime` shell for the
/// FR-26/27 moments slice, with a fixture connection and no real host.
///
/// The same driver runs in both worktrees:
/// * `CAPTURE_MODE=before` (baseline revision, where 动态 is the CR-03/CR-07
///   creative surface and Settings has no 「创作与陪伴」 section),
/// * `CAPTURE_MODE=after` (delivered revision: 动态 is the moments feed, Settings
///   has the creative entry).
///
/// It deliberately imports neither the moments screen nor its types: the
/// baseline revision must still compile this file. All assertions use keys and
/// text only.
///
/// Fixtures serve both revisions from the same canned payloads, so the
/// before/after pairs differ only by the product surface itself.
class _FixtureConnection extends HostConnection {
  _FixtureConnection() : super(Uri.parse('http://fixture.invalid'), 'fixture');

  final requests = <(String, String, Map<String, String>?)>[];

  static Map<String, Object?> _moment({
    required String id,
    required String authorId,
    required String authorName,
    required String visibility,
    required String text,
    required List<String> topics,
    required int seq,
    required int likeCount,
    required int commentCount,
    required bool likedByMe,
  }) => {
    'id': id,
    'authorId': authorId,
    'authorName': authorName,
    'visibility': visibility,
    'text': text,
    'topics': topics,
    'seq': seq,
    'createdAt': '2026-11-20T0$seq:00:00.000Z',
    'likeCount': likeCount,
    'commentCount': commentCount,
    'likedByMe': likedByMe,
  };

  static final _feed = <String, Object?>{
    'moments': [
      _moment(
        id: 'moment-evidence-3',
        authorId: 'fixture-owner',
        authorName: '小鲸',
        visibility: 'friends',
        text: '傍晚散步时看到一只很胖的橘猫，蹲在路灯下面不肯走。',
        topics: ['日常', '猫'],
        seq: 3,
        likeCount: 4,
        commentCount: 2,
        likedByMe: true,
      ),
      _moment(
        id: 'moment-evidence-2',
        authorId: 'fixture-friend',
        authorName: '阿岚',
        visibility: 'all',
        text: '周末去了海边，风很大，但晚霞值得。',
        topics: ['旅行'],
        seq: 2,
        likeCount: 7,
        commentCount: 1,
        likedByMe: false,
      ),
      _moment(
        id: 'moment-evidence-1',
        authorId: 'fixture-owner',
        authorName: '小鲸',
        visibility: 'self',
        text: '只写给自己看的一句：今天也辛苦了。',
        topics: <String>[],
        seq: 1,
        likeCount: 0,
        commentCount: 0,
        likedByMe: false,
      ),
    ],
    'hasMore': false,
    'nextAfterSeq': 1,
  };

  static final _created = <String, Object?>{
    'id': 'moment-evidence-new',
    'authorId': 'fixture-owner',
    'authorName': '小鲸',
    'visibility': 'all',
    'text': '刚做好的桂花拿铁，第一口就很秋天。',
    'topics': <String>['咖啡', '秋天'],
    'seq': 4,
    'createdAt': '2026-11-20T09:10:00.000Z',
    'likeCount': 0,
    'commentCount': 0,
    'likedByMe': false,
  };

  static final _comments = <String, Object?>{
    'comments': [
      {
        'id': 'comment-evidence-1',
        'momentId': 'moment-evidence-3',
        'authorId': 'fixture-friend',
        'authorName': '阿岚',
        'text': '这只猫是不是住在 3 栋？',
        'createdAt': '2026-11-20T08:20:00.000Z',
      },
    ],
    'commentCount': 1,
  };

  static final _addedComment = <String, Object?>{
    'id': 'comment-evidence-new',
    'momentId': 'moment-evidence-new',
    'authorId': 'fixture-owner',
    'authorName': '小鲸',
    'text': '第一口确实很秋天。',
    'createdAt': '2026-11-20T09:20:00.000Z',
    'commentCount': 1,
  };

  @override
  Future<Map<String, Object?>> getBoundedJsonWithQuery(
    String path, {
    required Map<String, String> query,
    required int maxResponseBytes,
    HostReadCancellation? cancellation,
  }) async {
    requests.add(('GET', path, query));
    if (path == '/api/v1/moments') return _feed;
    throw const FormatException('unexpected bounded read');
  }

  @override
  Future<Map<String, Object?>> getBoundedJson(
    String path, {
    required int maxResponseBytes,
    HostReadCancellation? cancellation,
  }) async {
    requests.add(('GET', path, null));
    if (path.endsWith('/comments')) return _comments;
    throw const FormatException('unexpected bounded read');
  }

  @override
  Future<Map<String, Object?>> request(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
    bool allowEmptySuccess = false,
  }) async {
    requests.add((method, path, query));
    if (method == 'GET' && path == '/api/v1/creative/reports') {
      return {
        'reports': [
          {
            'aiId': 'fixture-ai',
            'kind': 'weekly',
            'periodKey': '2026-11-15',
            'status': 'generated',
            'report': {
              'kind': 'weekly',
              'periodKey': '2026-11-15',
              'windowStartDay': '2026-11-09',
              'windowEndDay': '2026-11-15',
              'generatedAt': '2026-11-15T13:31:00.000Z',
              'commonTopics': [
                {'label': '旅行', 'count': 3},
                {'label': '咖啡', 'count': 2},
              ],
              'completedAgreements': 1,
              'checkinDays': 5,
              'moodCurve': {'2026-11-11': 4.0, '2026-11-13': 3.5},
              'letter': '这一周我们聊了很多，也一起看了两次晚霞。',
              'keywords': <Object?>[],
              'milestones': <Object?>[],
              'busiestDay': null,
              'sourceScopes': <String>['privateChat'],
            },
          },
        ],
      };
    }
    if (method == 'GET' && path == '/api/v1/creative/radio') {
      return {
        'episodes': [
          {
            'aiId': 'fixture-ai',
            'dateKey': '2026-11-16',
            'scheduledFor': '2026-11-16T15:00:00.000Z',
            'generatedAt': '2026-11-16T14:50:00.000Z',
            'voiceId': 'voice-1',
            'offlineCacheKey': 'cache/2026-11-16',
            'playableOffline': true,
            'script': {
              'text': '晚安，今天辛苦了。',
              'segments': [
                {'kind': 'comfort', 'text': '晚安，今天辛苦了。'},
              ],
            },
          },
        ],
      };
    }
    if (method == 'POST' && path == '/api/v1/moments') return _created;
    if (method == 'POST' && path.endsWith('/comments')) return _addedComment;
    if (method == 'DELETE') return <String, Object?>{};
    return <String, Object?>{};
  }

  @override
  Future<List<Object?>> requestList(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
  }) async => const <Object?>[];
}

class _FixtureRuntime extends ClientRuntime {
  _FixtureRuntime(HostConnection fixture) {
    connection = fixture;
  }

  @override
  bool get ready => true;
  @override
  bool get onboarded => true;
  @override
  bool get chatEntered => true;
  @override
  bool get online => true;
  @override
  String? get connectedAccountId => 'fixture-owner';
  @override
  Object? get ownAiSessionContext => _sessionEpoch;
  static final Object _sessionEpoch = Object();
  @override
  bool get authenticated => true;
  @override
  bool get locked => false;
  @override
  bool get busy => false;
  @override
  String? get error => null;
  @override
  ThemeMode get themeMode => ThemeMode.light;
  @override
  double get fontScale => 1;
  @override
  bool get aiConsentGranted => false;
  @override
  bool get appLockEnabled => false;
  @override
  bool get hideNotificationBody => true;
  @override
  bool get autoStart => false;
}

void main() {
  testWidgets('capture the moments slice before/after surfaces', (
    tester,
  ) async {
    const mode = String.fromEnvironment('CAPTURE_MODE');
    const directory = String.fromEnvironment('CAPTURE_DIR');
    const font = String.fromEnvironment('CAPTURE_CJK_FONT');
    const icons = String.fromEnvironment('CAPTURE_ICON_FONT');
    expect(mode, anyOf('before', 'after'));
    expect(directory, isNotEmpty);
    // The default theme resolves unstyled text through `Roboto`; older
    // harnesses used `Ahem`, and the current test binding answers to
    // `FlutterTest`. Register the same CJK font under all three families (plus
    // MaterialIcons for icons) so Chinese text renders readably instead of tofu.
    for (final (family, path) in [
      ('Roboto', font),
      ('Ahem', font),
      ('FlutterTest', font),
      ('MaterialIcons', icons),
    ]) {
      final bytes = File(path).readAsBytesSync();
      await (FontLoader(
        family,
      )..addFont(Future.value(ByteData.sublistView(bytes)))).load();
    }
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final connection = _FixtureConnection();
    final runtime = _FixtureRuntime(connection);
    final boundary = GlobalKey();
    await tester.pumpWidget(
      RepaintBoundary(
        key: boundary,
        child: WhaleChatApp(model: runtime),
      ),
    );
    await tester.pumpAndSettle();

    Future<void> capture(String name) async {
      expect(tester.takeException(), isNull);
      final painter =
          boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
      final png = await tester.runAsync(() async {
        final pixels = await painter.toImage();
        try {
          expect((pixels.width, pixels.height), (390, 844));
          return await pixels.toByteData(format: ui.ImageByteFormat.png);
        } finally {
          pixels.dispose();
        }
      });
      File('$directory/moments-$mode-$name.png').writeAsBytesSync(
        png!.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes),
      );
    }

    // 动态 tab: the shared scenario. Before = creative surface; After = feed.
    await tester.tap(find.text('动态'));
    await tester.pumpAndSettle();
    if (mode == 'after') {
      expect(find.byKey(const Key('moments-feed')), findsOneWidget);
      expect(find.textContaining('傍晚散步时看到一只很胖的橘猫'), findsOneWidget);
      expect(find.text('#日常'), findsOneWidget);
      expect(
        connection.requests.where((call) => call.$2 == '/api/v1/moments'),
        hasLength(1),
      );
      await capture('feed');
    } else {
      expect(find.text('周报 · 2026-11-15'), findsOneWidget);
      expect(find.text('深夜电台'), findsOneWidget);
      expect(find.byKey(const Key('moments-feed')), findsNothing);
      await capture('feed');
    }

    if (mode == 'after') {
      // Publish sheet, then the host-receipted new moment at the top.
      await tester.tap(find.byKey(const Key('moments-open-compose')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('moments-compose-sheet')), findsOneWidget);
      await tester.enterText(
        find.byKey(const Key('moments-compose-text')),
        '刚做好的桂花拿铁，第一口就很秋天。',
      );
      await tester.enterText(
        find.byKey(const Key('moments-compose-topics')),
        '咖啡 秋天',
      );
      await tester.tap(find.byKey(const Key('moments-compose-all')));
      await tester.pumpAndSettle();
      await capture('compose');
      await tester.tap(find.byKey(const Key('moments-compose-submit')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('moments-compose-sheet')), findsNothing);
      expect(find.textContaining('刚做好的桂花拿铁'), findsOneWidget);
      expect(find.textContaining('已发布到动态'), findsOneWidget);
      expect(
        connection.requests.where(
          (call) => call.$1 == 'POST' && call.$2 == '/api/v1/moments',
        ),
        hasLength(1),
      );
      await capture('published');

      // Comments sheet: explicit publication of a comment, only after receipt.
      await tester.tap(
        find.byKey(const Key('moments-comments-moment-evidence-new')),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('moments-comments-sheet')), findsOneWidget);
      await tester.enterText(
        find.byKey(const Key('moments-comment-input')),
        '第一口确实很秋天。',
      );
      await tester.tap(find.byKey(const Key('moments-comment-send')));
      await tester.pumpAndSettle();
      expect(find.text('第一口确实很秋天。'), findsOneWidget);
      expect(
        connection.requests.where(
          (call) => call.$1 == 'POST' && call.$2.endsWith('/comments'),
        ),
        hasLength(1),
      );
      await capture('comments');
      // Dismiss the sheet through the real barrier before leaving the tab.
      await tester.tapAt(const Offset(195, 60));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('moments-comments-sheet')), findsNothing);
    }

    // Settings: Before has no 「创作与陪伴」 section; After has the entry.
    await tester.tap(find.byTooltip('设置'));
    await tester.pumpAndSettle();
    if (mode == 'after') {
      expect(find.text('创作与陪伴'), findsOneWidget);
      expect(find.byKey(const Key('open-creative-reports')), findsOneWidget);
    } else {
      expect(find.text('创作与陪伴'), findsNothing);
      expect(find.byKey(const Key('open-creative-reports')), findsNothing);
    }
    await capture('settings');

    await tester.pumpWidget(const SizedBox.shrink());
    runtime.dispose();
    connection.close();
  });
}
