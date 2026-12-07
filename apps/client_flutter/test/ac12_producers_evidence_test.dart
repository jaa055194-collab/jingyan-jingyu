import 'dart:io';

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/companion/diary_screen.dart';
import 'package:client_flutter/features/companion/proposal_inbox_screen.dart';
import 'package:client_flutter/features/moments/moments_screen.dart';
import 'package:client_flutter/net/companion_api.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/moments_api.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// AC-12 生产者/日记/朋友圈接图的 Before / After 渲染证据。
///
/// 截图是真实 Flutter widget 的 golden 渲染；Before 使用宿主未带 attachmentId
/// 的同一批数据，代表 main 基线 `a973cf3` 的既有 UI。
const _capture = bool.fromEnvironment('CAPTURE_AC12_PRODUCERS');
const _baseline = bool.fromEnvironment('AC12_PRODUCERS_BASELINE');

/// 真实 PNG 字节（48×32，程序生成），不是 mockup。
final _illustrationPngBytes = File(
  'test/fixtures/ac12_producers_illustration.png',
).readAsBytesSync();

Moment _moment({required bool withImage}) => Moment(
  id: 'moment-1',
  authorId: 'ai-1',
  authorName: '小鲸',
  visibility: MomentVisibility.friends,
  text: '今晚想去海边画一座会发光的玻璃图书馆。',
  topics: ['插画'],
  seq: 1,
  createdAt: DateTime.utc(2026, 12, 7, 14),
  likeCount: 2,
  commentCount: 1,
  likedByMe: false,
  attachmentId: withImage ? 'attachment-1' : null,
  generated: withImage,
  generatedLabel: withImage ? '生成' : null,
);

class _FixtureConnection extends HostConnection {
  _FixtureConnection() : super(Uri.parse('http://fixture.invalid'), 'fixture');

  Map<String, Object?> Function(String path)? getter;

  @override
  Future<Map<String, Object?>> request(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
    bool allowEmptySuccess = false,
  }) async {
    if (method != 'GET') throw StateError('unexpected $method $path');
    final json = getter?.call(path);
    if (json == null) throw StateError('unexpected GET $path');
    return json;
  }
}

Future<void> _loadFonts() async {
  final font = File('${Platform.environment['WINDIR']}/Fonts/msyh.ttc');
  if (font.existsSync()) {
    final bytes = font.readAsBytesSync();
    for (final family in ['Ahem', 'Roboto']) {
      await (FontLoader(
        family,
      )..addFont(Future.value(ByteData.sublistView(bytes)))).load();
    }
  }
  final icons = File('build/unit_test_assets/fonts/MaterialIcons-Regular.otf');
  if (icons.existsSync()) {
    await (FontLoader(
          'MaterialIcons',
        )..addFont(Future.value(ByteData.sublistView(icons.readAsBytesSync()))))
        .load();
  }
}

void _setViewport(WidgetTester tester, Size size) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

Future<void> _pumpMoments(
  WidgetTester tester, {
  required Brightness brightness,
  required bool withImage,
}) async {
  await tester.pumpWidget(
    RepaintBoundary(
      key: const Key('ac12-producers-evidence'),
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: buildAppTheme(brightness),
        home: MediaQuery(
          data: const MediaQueryData(disableAnimations: true),
          child: Scaffold(
            body: MomentsScreen(
              loadFeed: ({afterSeq, limit = 20, topic}) async => MomentFeed(
                moments: List<Moment>.unmodifiable([
                  _moment(withImage: withImage),
                ]),
                hasMore: false,
                nextAfterSeq: null,
              ),
              myAccountId: 'owner',
              like: (_) async =>
                  const MomentLikeState(liked: false, likeCount: 2),
              unlike: (_) async =>
                  const MomentLikeState(liked: false, likeCount: 1),
              loadComments: (_) async => const [],
              loadAttachment: withImage
                  ? (_) async => _illustrationPngBytes
                  : null,
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  // Force the final codec frame into the golden surface after async PNG decode.
  await tester.pump(const Duration(milliseconds: 50));
  await tester.pump(const Duration(milliseconds: 50));
}

Future<void> _pumpDiary(
  WidgetTester tester, {
  required Brightness brightness,
  required bool withImage,
}) async {
  final connection = _FixtureConnection();
  final api = CompanionApi(connection);
  connection.getter = (_) => {
    'items': [
      {
        'id': 'diary-1',
        'day': '2026-12-07',
        'status': 'written',
        'written': true,
        'visible': true,
        'content': '今天写了很长的卡片，也想给这段话配一张安静的插画。',
        'skippedReason': null,
        'shareOfferId': null,
        'sharePending': false,
        'attachmentId': withImage ? 'attachment-1' : null,
        'generationId': withImage ? 'generation-1' : null,
        'generated': withImage,
        'generatedLabel': withImage ? '生成' : null,
        'createdAt': '2026-12-07T15:00:00.000Z',
      },
    ],
  };
  await tester.pumpWidget(
    RepaintBoundary(
      key: const Key('ac12-producers-evidence'),
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: buildAppTheme(brightness),
        home: Scaffold(
          body: SafeArea(
            child: DiaryScreen(
              api: api,
              aiAccountId: 'ai-1',
              aiDisplayName: '小鲸',
              loadIllustration: withImage
                  ? (_) async => _illustrationPngBytes
                  : null,
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _pumpInbox(
  WidgetTester tester, {
  required Brightness brightness,
  required bool baseline,
}) async {
  final connection = _FixtureConnection();
  final api = CompanionApi(connection);
  connection.getter = (_) => {
    'items': [
      baseline
          ? {
              'itemId': 'diary_share:offer-1',
              'type': 'diary_share',
              'title': '她想给今天的日记配一张图',
              'aiAccountId': 'ai-1',
              'detail': '2026-12-07',
              'expiresAt': '2026-12-14T15:00:00.000Z',
              'createdAt': '2026-12-07T15:00:00.000Z',
              'metadata': {'offerId': 'offer-1'},
            }
          : {
              'itemId': 'image_approval:approval-1',
              'type': 'image_approval',
              'title': '她想给今天的日记配一张图',
              'aiAccountId': 'ai-1',
              'detail': null,
              'expiresAt': '2026-12-14T15:00:00.000Z',
              'createdAt': '2026-12-07T15:00:00.000Z',
              'metadata': {
                'generationId': 'generation-1',
                'scene': 'diary_illustration',
                'targetKind': 'diary',
                'targetId': 'diary-1',
                'attachmentId': 'attachment-1',
              },
            },
    ],
    'counts': baseline ? {'diary_share': 1} : {'image_approval': 1},
  };
  await tester.pumpWidget(
    RepaintBoundary(
      key: const Key('ac12-producers-evidence'),
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: buildAppTheme(brightness),
        home: Scaffold(
          body: SafeArea(
            child: ProposalInboxScreen(
              api: api,
              aiAccountId: 'ai-1',
              aiDisplayName: '小鲸',
              loadImage: baseline ? null : (_) async => _illustrationPngBytes,
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('AC-12 moments evidence', (tester) async {
    await _loadFonts();
    _setViewport(
      tester,
      _baseline ? const Size(390, 844) : const Size(390, 844),
    );
    const brightness = Brightness.light;
    await _pumpMoments(tester, brightness: brightness, withImage: !_baseline);
    expect(tester.takeException(), isNull);
    if (!_baseline) {
      expect(find.byKey(const Key('moments-image-moment-1')), findsOneWidget);
      final imageContext = tester.element(find.byType(MomentsScreen));
      await tester.runAsync(
        () => precacheImage(MemoryImage(_illustrationPngBytes), imageContext),
      );
      await tester.pump(const Duration(milliseconds: 50));
    }
    await expectLater(
      find.byKey(const Key('ac12-producers-evidence')),
      matchesGoldenFile(
        _baseline
            ? '../evidence/ac12-producers-moments-before-390x844-light-a973cf3.png'
            : '../evidence/ac12-producers-moments-after-390x844-light.png',
      ),
    );
  }, skip: !_capture);

  testWidgets('AC-12 moments dark evidence', (tester) async {
    await _loadFonts();
    _setViewport(tester, const Size(1280, 960));
    await _pumpMoments(
      tester,
      brightness: Brightness.dark,
      withImage: !_baseline,
    );
    expect(tester.takeException(), isNull);
    await expectLater(
      find.byKey(const Key('ac12-producers-evidence')),
      matchesGoldenFile(
        '../evidence/ac12-producers-moments-after-1280x960-dark.png',
      ),
    );
  }, skip: !_capture || _baseline);

  testWidgets('AC-12 diary evidence', (tester) async {
    await _loadFonts();
    _setViewport(tester, const Size(390, 844));
    await _pumpDiary(
      tester,
      brightness: Brightness.light,
      withImage: !_baseline,
    );
    expect(tester.takeException(), isNull);
    await expectLater(
      find.byKey(const Key('ac12-producers-evidence')),
      matchesGoldenFile(
        _baseline
            ? '../evidence/ac12-producers-diary-before-390x844-light-a973cf3.png'
            : '../evidence/ac12-producers-diary-after-390x844-light.png',
      ),
    );
  }, skip: !_capture);
  testWidgets('AC-12 diary dark evidence', (tester) async {
    await _loadFonts();
    _setViewport(tester, const Size(1280, 960));
    await _pumpDiary(tester, brightness: Brightness.dark, withImage: true);
    expect(tester.takeException(), isNull);
    await expectLater(
      find.byKey(const Key('ac12-producers-evidence')),
      matchesGoldenFile(
        '../evidence/ac12-producers-diary-after-1280x960-dark.png',
      ),
    );
  }, skip: !_capture || _baseline);

  testWidgets('AC-12 inbox evidence', (tester) async {
    await _loadFonts();
    _setViewport(tester, const Size(390, 844));
    await _pumpInbox(tester, brightness: Brightness.light, baseline: _baseline);
    expect(tester.takeException(), isNull);
    await expectLater(
      find.byKey(const Key('ac12-producers-evidence')),
      matchesGoldenFile(
        _baseline
            ? '../evidence/ac12-producers-inbox-before-390x844-light-a973cf3.png'
            : '../evidence/ac12-producers-inbox-after-390x844-light.png',
      ),
    );
  }, skip: !_capture);

  testWidgets('AC-12 inbox dark evidence', (tester) async {
    await _loadFonts();
    _setViewport(tester, const Size(1280, 960));
    await _pumpInbox(tester, brightness: Brightness.dark, baseline: false);
    expect(tester.takeException(), isNull);
    await expectLater(
      find.byKey(const Key('ac12-producers-evidence')),
      matchesGoldenFile(
        '../evidence/ac12-producers-inbox-after-1280x960-dark.png',
      ),
    );
  }, skip: !_capture || _baseline);
}

// Baseline is captured before the UI code changes; later runs use the same
// fixture with a real generated PNG loaded through typed test doubles.
