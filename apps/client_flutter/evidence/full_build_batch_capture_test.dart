// Consolidated Before/After capture driver for the full-product build batch:
// FR-26/27 moments (new main 动态 tab), and the settings 「创作与陪伴」 section
// that hosts the moved CR-03/CR-07 surfaces plus CR-06 goals and CR-02 capsules.
//
// Both modes compile against the baseline revision: the driver only imports the
// production shell/runtime/connection types and interacts through visible text
// and stable keys, never the new screens' classes.
//
//   flutter test --no-pub evidence/full_build_batch_capture_test.dart \
//     --dart-define=CAPTURE_MODE=before|after \
//     --dart-define=CAPTURE_DIR=<absolute directory> \
//     --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf \
//     --dart-define=CAPTURE_ICON_FONT=<material icons otf>
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:client_flutter/app/runtime.dart';
import 'package:client_flutter/app/shell_app.dart';
import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _mode = String.fromEnvironment('CAPTURE_MODE');
const _dir = String.fromEnvironment('CAPTURE_DIR');
const _cjk = String.fromEnvironment('CAPTURE_CJK_FONT');
const _icons = String.fromEnvironment('CAPTURE_ICON_FONT');

Map<String, Object?> _moment({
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
  'createdAt': '2026-11-29T03:0${seq}:00.000Z',
  'likeCount': likeCount,
  'commentCount': commentCount,
  'likedByMe': likedByMe,
};

Map<String, Object?> _goalDay(String day, bool checked) => {
  'day': day,
  'checked': checked,
};

Map<String, Object?> _goal({
  required String id,
  required String subject,
  required String displayName,
  required String title,
  required int current,
  required int best,
  required bool checkedToday,
  String? note,
}) => {
  'id': id,
  'subjectAccountId': subject,
  'subjectDisplayName': displayName,
  'cadence': 'daily',
  'utcOffsetMinutes': 480,
  'title': title,
  'note': note,
  'createdAt': '2026-11-20T01:00:00.000Z',
  'archivedAt': null,
  'checkDay': '2026-11-29',
  'checkedToday': checkedToday,
  'currentStreak': current,
  'bestStreak': best,
  'recentDays': [
    _goalDay('2026-11-23', false),
    _goalDay('2026-11-24', false),
    _goalDay('2026-11-25', false),
    _goalDay('2026-11-26', false),
    _goalDay('2026-11-27', true),
    _goalDay('2026-11-28', true),
    _goalDay('2026-11-29', checkedToday),
  ],
};

Map<String, Object?> _capsule({
  required String id,
  required String aiAccountId,
  required String openAt,
  required String status,
}) => {
  'id': id,
  'aiAccountId': aiAccountId,
  'openAt': openAt,
  'status': status,
  'createdAt': '2026-11-25T02:00:00.000Z',
};

Map<String, Object?> _report() => {
  'kind': 'weekly',
  'periodKey': '2026-11-15',
  'windowStartDay': '2026-11-09',
  'windowEndDay': '2026-11-15',
  'generatedAt': '2026-11-15T13:31:00.000Z',
  'commonTopics': [
    {'label': '旅行', 'count': 3},
  ],
  'completedAgreements': 1,
  'checkinDays': 2,
  'moodCurve': {'2026-11-11': 4.0},
  'letter': '这一周我们聊了很多。',
  'keywords': <Object?>[],
  'milestones': <Object?>[],
  'busiestDay': null,
  'sourceScopes': ['privateChat'],
};

Map<String, Object?> _episode() => {
  'aiId': 'ai-fixture-01',
  'dateKey': '2026-11-16',
  'scheduledFor': '2026-11-16T15:00:00.000Z',
  'generatedAt': '2026-11-16T14:50:00.000Z',
  'voiceId': 'voice-1',
  'offlineCacheKey': 'cache/2026-11-16',
  'playableOffline': true,
  'script': {
    'text': '晚安。',
    'segments': [
      {'kind': 'comfort', 'text': '晚安。'},
    ],
  },
};

/// In-memory connection that serves only the fixtures this capture needs. It
/// records requests so the driver can assert the feed/entry paths were used.
class _FixtureConnection extends HostConnection {
  _FixtureConnection() : super(Uri.parse('http://fixture.invalid'), 'fixture');

  final requests = <String>[];

  @override
  Future<List<Object?>> requestList(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
  }) async {
    requests.add('$method $path');
    if (path == '/api/v1/goals') {
      return [
        _goal(
          id: 'goal-fixture-01',
          subject: 'fixture-owner',
          displayName: 'Fixture Owner',
          title: '每天读书 20 分钟',
          current: 3,
          best: 9,
          checkedToday: true,
        ),
        _goal(
          id: 'goal-fixture-02',
          subject: 'ai-fixture-01',
          displayName: '小鲸',
          title: '这周读完一本书',
          current: 2,
          best: 2,
          checkedToday: false,
        ),
      ];
    }
    if (path == '/api/v1/accounts/me/ai') {
      return const [
        {'accountId': 'ai-fixture-01', 'displayName': '小鲸', 'disabled': false},
      ];
    }
    throw UnsupportedError('unexpected list request $method $path');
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
    requests.add('$method $path');
    if (path == '/api/v1/creative/reports') {
      return {
        'reports': [
          {
            'aiId': 'ai-fixture-01',
            'kind': 'weekly',
            'periodKey': '2026-11-15',
            'status': 'generated',
            'report': _report(),
          },
        ],
      };
    }
    if (path == '/api/v1/creative/radio') {
      return {
        'episodes': [_episode()],
      };
    }
    if (path == '/api/v1/time-capsules') {
      return {
        'capsules': [
          _capsule(
            id: 'capsule-fixture-01',
            aiAccountId: 'ai-fixture-01',
            openAt: '2030-01-01T04:00:00.000Z',
            status: 'sealed',
          ),
          _capsule(
            id: 'capsule-fixture-02',
            aiAccountId: 'ai-fixture-01',
            openAt: '2026-11-21T04:00:00.000Z',
            status: 'sealed',
          ),
        ],
        'now': '2026-11-29T04:10:00.000Z',
      };
    }
    throw UnsupportedError('unexpected request $method $path');
  }

  @override
  Future<Map<String, Object?>> getBoundedJsonWithQuery(
    String path, {
    required Map<String, String> query,
    required int maxResponseBytes,
    HostReadCancellation? cancellation,
  }) async {
    requests.add('GET $path $query');
    if (path == '/api/v1/moments') {
      return {
        'moments': [
          _moment(
            id: 'moment-fixture-01',
            authorId: 'fixture-owner',
            authorName: '本机主人',
            visibility: 'friends',
            text: '傍晚散步时看到一只很胖的橘猫，蹲在路灯下面不肯走。',
            topics: const ['日常', '猫'],
            seq: 3,
            likeCount: 4,
            commentCount: 2,
            likedByMe: true,
          ),
          _moment(
            id: 'moment-fixture-02',
            authorId: 'ai-fixture-01',
            authorName: '小鲸',
            visibility: 'all',
            text: '周末去了海边，风很大，但晚霞值得。',
            topics: const ['旅行'],
            seq: 2,
            likeCount: 7,
            commentCount: 1,
            likedByMe: false,
          ),
        ],
        'hasMore': false,
        'nextAfterSeq': null,
      };
    }
    throw UnsupportedError('unexpected bounded request $path');
  }
}

/// Minimal runtime double exposing the shell surfaces this capture needs.
class _FixtureRuntime extends ClientRuntime {
  _FixtureRuntime(HostConnection live) {
    connection = live;
  }

  @override
  bool get ready => true;
  @override
  bool get busy => false;
  @override
  bool get onboarded => true;
  @override
  bool get chatEntered => true;
  @override
  bool get online => true;
  @override
  bool get authenticated => true;
  @override
  bool get locked => false;
  @override
  bool get appLockEnabled => false;
  @override
  bool get hideNotificationBody => false;
  @override
  bool get aiConsentGranted => false;
  @override
  bool get autoStart => false;
  @override
  String? get connectedAccountId => 'fixture-owner';
  @override
  Object? get ownAiSessionContext => _session;
  final Object _session = Object();
  @override
  ThemeMode get themeMode => ThemeMode.light;
  @override
  double get fontScale => 1;
  @override
  String? get roomPreview => null;
  @override
  bool get canAddMembersToSelectedGroup => false;
  @override
  bool get canMentionAi => false;
  @override
  String? get selectedConversationId => null;
  @override
  List<ShellConversation> get conversations => const [];
  @override
  List<ShellMessage> get messages => const [];
  @override
  int get queuedCount => 0;
  @override
  String get draft => '';
}

Future<void> _tapNav(WidgetTester tester, String label) async {
  final finder = find.text(label);
  if (finder.evaluate().length > 1) {
    // Once the destination is selected the app bar repeats the label; tap the
    // navigation item (the last match in tree order is the app bar title, so
    // the first match stays the navigation label in both layouts).
    await tester.tap(finder.first);
  } else {
    await tester.tap(finder);
  }
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('capture the integrated full-build batch at $_mode', (
    tester,
  ) async {
    expect(_mode, anyOf('before', 'after'));
    expect(_dir, isNotEmpty);
    for (final (family, path) in [
      ('Roboto', _cjk),
      ('Ahem', _cjk),
      ('FlutterTest', _cjk),
      ('MaterialIcons', _icons),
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
      File('$_dir/$name').writeAsBytesSync(png!.buffer.asUint8List());
    }

    // 1. Main 动态 destination: baseline shows the CR-03/CR-07 creative screens;
    //    the integrated revision shows the FR-26/27 moments feed.
    await _tapNav(tester, '动态');
    if (_mode == 'after') {
      expect(find.textContaining('橘猫'), findsOneWidget);
      expect(
        connection.requests.where((r) => r.startsWith('GET /api/v1/moments')),
        hasLength(1),
      );
      await capture('after-moments-feed.png');
    } else {
      expect(find.textContaining('周报'), findsWidgets);
      await capture('before-moments-tab-1008f05.png');
    }

    // 2. Settings: same bottom anchor in both modes. Baseline ends at the own-AI
    //    section; the integrated revision adds 「创作与陪伴」 right above it.
    await tester.tap(find.byTooltip('设置'));
    await tester.pumpAndSettle();
    final listView = find.byType(ListView);
    expect(listView, findsOneWidget);
    if (_mode == 'after') {
      final capsulesEntry = find.byKey(const Key('open-time-capsules'));
      await tester.scrollUntilVisible(capsulesEntry, 260);
      await tester.pumpAndSettle();
      // Pull one more step so the whole group (plus the own-AI header) is in
      // frame, mirroring the baseline bottom capture below.
      await tester.drag(listView, const Offset(0, -120));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('open-creative-reports')), findsOneWidget);
      expect(find.byKey(const Key('open-goals')), findsOneWidget);
      expect(find.byKey(const Key('open-time-capsules')), findsOneWidget);
      await capture('after-settings-creative.png');

      // CR-06 goals surface from the same entry.
      await tester.tap(find.byKey(const Key('open-goals')));
      await tester.pumpAndSettle();
      expect(find.text('每天读书 20 分钟'), findsOneWidget);
      await capture('after-goals.png');
      await tester.pageBack();
      await tester.pumpAndSettle();

      // CR-02 capsules surface (opened entries are re-revealed after popping).
      final capsulesEntry2 = find.byKey(const Key('open-time-capsules'));
      await tester.scrollUntilVisible(capsulesEntry2, 260);
      await tester.pumpAndSettle();
      await tester.tap(capsulesEntry2);
      await tester.pumpAndSettle();
      expect(find.textContaining('未到开启时间'), findsOneWidget);
      await capture('after-capsules.png');
    } else {
      // Scroll to the real bottom: the baseline has no 「创作与陪伴」 section.
      await tester.drag(listView, const Offset(0, -4000));
      await tester.pumpAndSettle();
      await tester.drag(listView, const Offset(0, -2000));
      await tester.pumpAndSettle();
      expect(find.text('创作与陪伴'), findsNothing);
      await capture('before-settings-bottom-1008f05.png');
    }
    expect(tester.takeException(), isNull);
    // The fixture never receives a write during this read-only capture.
    expect(
      connection.requests.any((r) => !r.startsWith('GET')),
      isFalse,
      reason: 'capture must not trigger writes: ${connection.requests}',
    );
  });
}
