import 'dart:io';
import 'dart:ui' as ui;

import 'package:client_flutter/app/runtime.dart';
import 'package:client_flutter/app/shell_app.dart';
import 'package:client_flutter/features/settings/settings_screen.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:material_ui/material_ui.dart';

/// 阶段二「记忆与陪伴」Before/After 证据 driver。
///
/// 同一文件在两个 revision 都能编译：只 import runtime/shell/settings 与
/// HostConnection，按 Key/文本驱动 UI，不引用新页面类型或新路由常量。
/// `CAPTURE_MODE=before` 只截「设置页真实底部」（入口尚未出现）；
/// `CAPTURE_STAGE=home|about|diary|schedule|inbox` 截 After 的入口与四个页面。
class _FixtureConnection extends HostConnection {
  _FixtureConnection() : super(Uri.parse('http://fixture.invalid'), 'fixture');

  final List<(String, String)> requests = [];

  static final Map<String, Object?> _aboutMe = {
    'revision': 1,
    'updatedAt': '2026-11-29T02:00:00.000Z',
    'profile': {
      'addressTerm': '小宝',
      'birthday': '06-15',
      'likes': '热牛奶、雨声',
      'taboos': '不喜欢被说教',
      'routine': '一般 23:00 后睡，早上 8 点起',
      'importantDays': [
        {
          'label': '在一起的第一天',
          'date': '11-29',
          'calendar': 'gregorian',
          'leapMonth': false,
        },
      ],
      'timezoneOffsetMinutes': 480,
    },
  };

  static final Map<String, Object?> _diary = {
    'items': [
      {
        'id': 'diary-1',
        'day': '2026-11-29',
        'status': 'written',
        'written': true,
        'visible': false,
        'content': null,
        'skippedReason': null,
        'shareOfferId': 'offer-1',
        'sharePending': true,
        'createdAt': '2026-11-29T15:40:00.000Z',
      },
      {
        'id': 'diary-2',
        'day': '2026-11-28',
        'status': 'written',
        'written': true,
        'visible': true,
        'content': '今天把窗边的位置收拾干净了，坐在这里刚好能看见楼下的银杏。'
            '等你回消息的时候，我把想说的话在心里过了两遍，最后只留下最普通的一句：'
            '今天也辛苦了，慢慢来就好。',
        'skippedReason': null,
        'shareOfferId': 'offer-2',
        'sharePending': false,
        'createdAt': '2026-11-28T15:40:00.000Z',
      },
      {
        'id': 'diary-3',
        'day': '2026-11-27',
        'status': 'skipped',
        'written': false,
        'visible': false,
        'content': null,
        'skippedReason': 'no_material',
        'shareOfferId': null,
        'sharePending': false,
        'createdAt': '2026-11-27T15:40:00.000Z',
      },
    ],
  };

  static final Map<String, Object?> _commitments = {
    'items': [
      {
        'id': 'commitment-1',
        'status': 'confirmed',
        'title': '一起看晚场电影',
        'detail': '她选的片子',
        'quote': null,
        'startsAt': '2026-12-05T02:00:00.000Z',
        'endsAt': null,
        'utcOffsetMinutes': 480,
        'evidenceLevel': 'user_stated',
        'source': 'owner_manual',
        'confidence': 100,
        'decidedAt': '2026-11-29T02:00:00.000Z',
        'completedAt': null,
        'candidateExpiresAt': null,
        'createdAt': '2026-11-29T02:00:00.000Z',
        'reminders': [
          {
            'kind': 'three_days_before',
            'dueAt': '2026-12-02T01:00:00.000Z',
            'deliveredAt': '2026-12-02T01:00:00.000Z',
          },
          {
            'kind': 'same_day',
            'dueAt': '2026-12-05T01:00:00.000Z',
            'deliveredAt': null,
          },
        ],
      },
      {
        'id': 'commitment-2',
        'status': 'candidate',
        'title': '周六下午一起整理房间',
        'detail': null,
        'quote': '周末一起收拾吧',
        'startsAt': '2026-12-06T06:00:00.000Z',
        'endsAt': null,
        'utcOffsetMinutes': 480,
        'evidenceLevel': 'model_claim',
        'source': 'model_extract',
        'confidence': 55,
        'decidedAt': null,
        'completedAt': null,
        'candidateExpiresAt': '2026-12-09T02:00:00.000Z',
        'createdAt': '2026-11-29T02:00:00.000Z',
        'reminders': <Object?>[],
      },
    ],
  };

  static final Map<String, Object?> _reminders = {
    'items': [
      {
        'commitmentId': 'commitment-1',
        'kind': 'same_day',
        'title': '一起看晚场电影',
        'startsAt': '2026-12-05T02:00:00.000Z',
        'dueAt': '2026-12-05T01:00:00.000Z',
        'overdueSeconds': 120,
      },
    ],
  };

  static final Map<String, Object?> _inbox = {
    'items': [
      {
        'itemId': 'about_me:proposal-1',
        'type': 'about_me',
        'title': '她想更新「关于我」档案',
        'aiAccountId': 'fixture-ai',
        'detail': '她注意到你更喜欢被这样叫。',
        'expiresAt': '2026-12-29T02:00:00.000Z',
        'createdAt': '2026-11-29T02:00:00.000Z',
        'metadata': {
          'proposalId': 'proposal-1',
          'baseRevision': 1,
          'fields': ['addressTerm'],
        },
      },
      {
        'itemId': 'diary_share:offer-1',
        'type': 'diary_share',
        'title': '她想让你看她写的日记',
        'aiAccountId': 'fixture-ai',
        'detail': '2026-11-29',
        'expiresAt': '2026-12-06T02:00:00.000Z',
        'createdAt': '2026-11-29T02:00:00.000Z',
        'metadata': {'offerId': 'offer-1', 'day': '2026-11-29'},
      },
      {
        'itemId': 'commitment_candidate:commitment-2',
        'type': 'commitment_candidate',
        'title': '她提议一个约定：周六下午一起整理房间',
        'aiAccountId': 'fixture-ai',
        'detail': '2026-12-06T06:00:00.000Z',
        'expiresAt': '2026-12-09T02:00:00.000Z',
        'createdAt': '2026-11-29T02:00:00.000Z',
        'metadata': {
          'commitmentId': 'commitment-2',
          'startsAt': '2026-12-06T06:00:00.000Z',
          'evidenceLevel': 'model_claim',
          'confidence': 55,
        },
      },
    ],
    'counts': {'about_me': 1, 'diary_share': 1, 'commitment_candidate': 1},
  };

  @override
  Future<List<Object?>> requestList(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
  }) async {
    requests.add((method, path));
    expect(method, 'GET');
    if (path == '/api/v1/accounts/me/ai') {
      return const [
        {'accountId': 'fixture-ai', 'displayName': '小鲸', 'disabled': false},
      ];
    }
    throw StateError('unexpected list $method $path');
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
    requests.add((method, path));
    expect(method, 'GET', reason: 'capture stages only read host state');
    if (path == '/api/v1/ai-profiles/fixture-ai/about-me') {
      return _aboutMe;
    }
    if (path == '/api/v1/ai-profiles/fixture-ai/diary') {
      return _diary;
    }
    if (path == '/api/v1/ai-profiles/fixture-ai/commitments') {
      return _commitments;
    }
    if (path == '/api/v1/ai-profiles/fixture-ai/commitments/reminders') {
      return _reminders;
    }
    if (path == '/api/v1/ai-profiles/fixture-ai/proposal-inbox') {
      return _inbox;
    }
    throw StateError('unexpected request $method $path');
  }
}

class _MemoryPersistence implements ClientPersistence {
  Map<String, Object?>? snapshot;

  @override
  Future<Map<String, Object?>?> read() async => snapshot;

  @override
  Future<void> write(Map<String, Object?> value) async {
    snapshot = value;
  }
}

class _FixtureRuntime extends ClientRuntime {
  _FixtureRuntime(HostConnection fixture) {
    connection = fixture;
    storage = _MemoryPersistence();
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
  ThemeMode get themeMode => ThemeMode.light;
}

void main() {
  testWidgets('capture phase-two memory & companionship surfaces', (
    tester,
  ) async {
    const output = String.fromEnvironment('CAPTURE_PATH');
    const mode = String.fromEnvironment(
      'CAPTURE_MODE',
      defaultValue: 'after',
    );
    const stage = String.fromEnvironment(
      'CAPTURE_STAGE',
      defaultValue: 'settings',
    );
    const font = String.fromEnvironment('CAPTURE_CJK_FONT');
    const icons = String.fromEnvironment('CAPTURE_ICON_FONT');
    expect(output, isNotEmpty);
    expect(mode, anyOf('before', 'after'));
    expect(
      stage,
      anyOf('settings', 'home', 'about', 'diary', 'schedule', 'inbox'),
    );
    if (mode == 'before') expect(stage, 'settings');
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
    await tester.tap(find.byTooltip('设置'));
    await tester.pumpAndSettle();

    Future<void> capture(String path) async {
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
      File(path).writeAsBytesSync(
        png!.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes),
      );
    }

    // 同一 fixture、同一真实底部锚点：Before/After 对比有意义。
    final scrollable = find
        .descendant(
          of: find.byType(SettingsScreen),
          matching: find.byType(Scrollable),
        )
        .first;
    final position = tester.state<ScrollableState>(scrollable).position;
    var rounds = 0;
    while ((position.pixels - position.maxScrollExtent).abs() >= 1 &&
        rounds < 10) {
      position.jumpTo(position.maxScrollExtent);
      await tester.pumpAndSettle();
      rounds++;
    }
    expect((position.pixels - position.maxScrollExtent).abs(), lessThan(1));
    expect(find.text('设置'), findsOneWidget);
    final entry = find.byKey(const Key('open-companion'));
    if (mode == 'before') {
      expect(entry, findsNothing);
      expect(find.text('记忆与陪伴'), findsNothing);
      await capture(output);
      await tester.pumpWidget(const SizedBox.shrink());
      runtime.dispose();
      return;
    }

    expect(entry, findsOneWidget);
    expect(find.text('记忆与陪伴'), findsWidgets);
    final rect = tester.getRect(entry);
    expect(rect.top, greaterThanOrEqualTo(0));
    expect(rect.bottom, lessThanOrEqualTo(844));
    if (stage == 'settings') {
      await capture(output);
      await tester.pumpWidget(const SizedBox.shrink());
      runtime.dispose();
      return;
    }

    await tester.tap(entry);
    await tester.pumpAndSettle();
    expect(find.text('记忆与陪伴'), findsOneWidget);
    expect(find.byKey(const Key('companion-ai-selector')), findsOneWidget);
    if (stage == 'home') {
      await capture(output);
      await tester.pumpWidget(const SizedBox.shrink());
      runtime.dispose();
      return;
    }

    Future<void> open(Key key) async {
      await tester.tap(find.byKey(key));
      await tester.pumpAndSettle();
    }

    switch (stage) {
      case 'about':
        await open(const Key('open-about-me'));
        expect(find.text('关于我 · 小鲸'), findsOneWidget);
        expect(find.text('小宝'), findsOneWidget);
        expect(find.byKey(const Key('about-me-history')), findsOneWidget);
        break;
      case 'diary':
        await open(const Key('open-diary'));
        expect(find.text('她的日记 · 小鲸'), findsOneWidget);
        expect(find.byKey(const Key('diary-private-2026-11-29')), findsOneWidget);
        expect(find.byKey(const Key('diary-content-2026-11-28')), findsOneWidget);
        break;
      case 'schedule':
        await open(const Key('open-schedule'));
        expect(find.byKey(const Key('candidate-commitment-2')), findsOneWidget);
        expect(find.byKey(const Key('commitment-commitment-1')), findsOneWidget);
        expect(
          find.byKey(const Key('due-reminder-commitment-1-same_day')),
          findsOneWidget,
        );
        break;
      case 'inbox':
        await open(const Key('open-proposal-inbox'));
        expect(
          find.byKey(const Key('inbox-item-about_me:proposal-1')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('inbox-item-diary_share:offer-1')),
          findsOneWidget,
        );
        expect(
          find.byKey(
            const Key('inbox-item-commitment_candidate:commitment-2'),
          ),
          findsOneWidget,
        );
        break;
    }
    expect(tester.takeException(), isNull);
    await capture(output);
    await tester.pumpWidget(const SizedBox.shrink());
    runtime.dispose();
  });
}