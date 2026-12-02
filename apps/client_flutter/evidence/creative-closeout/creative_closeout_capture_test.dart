// Real headless Flutter captures for the creative closeout.
//
// Never picked up by `flutter test test/` (lives outside test/). Run it
// explicitly with dart-defines, once against the baseline revision
// (CAPTURE_PHASE=before, 78a1d77) and once against the changed working tree
// (CAPTURE_PHASE=after):
//
// flutter test --no-pub --reporter expanded evidence/creative-closeout/creative_closeout_capture_test.dart `
//   --dart-define=CAPTURE_DIR=<absolute evidence/creative-closeout dir> `
//   --dart-define=CAPTURE_PHASE=before `
//   --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf `
//   --dart-define=CAPTURE_ICON_FONT=<Flutter SDK>\bin\cache\artifacts\material_fonts\MaterialIcons-Regular.otf
//
// The screen is the production CreativeScreen with injected loaders (the same
// honest stand-in the unit tests use); nothing is mocked, generated or
// retouched. Viewport is 390x844 logical pixels at DPR 1, light theme.
import 'dart:io';
import 'dart:ui' as ui;

import 'package:client_flutter/features/creative/creative_screen.dart';
import 'package:client_flutter/net/creative_api.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _weeklyLetter = '这一周我们聊了很多。';

CreativeReportSummary _summary({
  required String kind,
  required String periodKey,
  String status = 'generated',
  List<CreativeTopicCount> topics = const [
    CreativeTopicCount(label: '旅行', count: 3),
    CreativeTopicCount(label: '电影', count: 1),
  ],
  bool withBody = true,
}) => CreativeReportSummary(
  aiId: 'capture-ai',
  kind: kind,
  periodKey: periodKey,
  status: status,
  report: withBody
      ? CreativeReport(
          kind: kind,
          periodKey: periodKey,
          windowStartDay: kind == 'annual' ? '2026-01-01' : '2026-11-09',
          windowEndDay: kind == 'annual' ? '2026-12-31' : '2026-11-15',
          generatedAt: DateTime.utc(2026, 11, 15, 13, 31),
          commonTopics: topics,
          completedAgreements: 2,
          checkinDays: 4,
          moodCurve: const {'2026-11-11': 4.0, '2026-11-12': 3.5},
          letter: _weeklyLetter,
          keywords: kind == 'annual' ? const ['旅行', '读书', '电影'] : const [],
          milestones: kind == 'annual' ? const ['2026-08-15 一起看海'] : const [],
          busiestDay: kind == 'annual' ? '2026-08-15' : null,
          sourceScopes: const ['privateChat', 'moments'],
        )
      : null,
);

CreativeRadioEpisode _episode({
  required String dateKey,
  required bool offline,
}) => CreativeRadioEpisode(
  aiId: 'capture-ai',
  dateKey: dateKey,
  scheduledFor: DateTime.utc(2026, 11, 16, 15),
  generatedAt: DateTime.utc(2026, 11, 16, 14, 50),
  voiceId: 'voice-1',
  offlineCacheKey: 'cache/$dateKey',
  playableOffline: offline,
  script: CreativeRadioScript(
    text: '晚安，慢慢呼吸。',
    segments: [CreativeRadioSegment(kind: 'comfort', text: '晚安，慢慢呼吸。')],
  ),
);

Future<void> _loadFonts() async {
  const cjk = String.fromEnvironment('CAPTURE_CJK_FONT');
  const icons = String.fromEnvironment('CAPTURE_ICON_FONT');
  expect(cjk, isNotEmpty, reason: 'CAPTURE_CJK_FONT missing');
  expect(icons, isNotEmpty, reason: 'CAPTURE_ICON_FONT missing');
  for (final (family, path) in [
    ('Ahem', cjk),
    ('Roboto', cjk),
    ('MaterialIcons', icons),
  ]) {
    await (FontLoader(family)..addFont(
          Future.value(ByteData.sublistView(File(path).readAsBytesSync())),
        ))
        .load();
  }
}

Future<void> _capture(
  WidgetTester tester,
  GlobalKey boundary,
  String path,
) async {
  expect(tester.takeException(), isNull);
  final render =
      boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  final png = await tester.runAsync(() async {
    final image = await render.toImage();
    try {
      expect((image.width, image.height), (390, 844));
      return await image.toByteData(format: ui.ImageByteFormat.png);
    } finally {
      image.dispose();
    }
  });
  File(path).writeAsBytesSync(
    png!.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes),
  );
}

Future<void> _pumpList(WidgetTester tester, GlobalKey boundary) async {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      theme: ThemeData.light(),
      home: RepaintBoundary(
        key: boundary,
        child: CreativeScreen(
          loadReports: () async => [
            _summary(kind: 'weekly', periodKey: '2026-11-15'),
            _summary(kind: 'annual', periodKey: '2026'),
            _summary(
              kind: 'weekly',
              periodKey: '2026-11-08',
              status: 'missed',
              withBody: false,
            ),
            _summary(
              kind: 'weekly',
              periodKey: '2026-11-01',
              status: 'deferred',
              withBody: false,
            ),
          ],
          loadRadio: () async => [
            _episode(dateKey: '2026-11-16', offline: true),
            _episode(dateKey: '2026-11-17', offline: false),
          ],
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  expect(find.text('关系周报 / 年报'), findsOneWidget);
  expect(find.text('深夜电台'), findsOneWidget);
  expect(find.text('周报 · 2026-11-15'), findsOneWidget);
  expect(find.text('年报 · 2026'), findsOneWidget);
}

void main() {
  const dir = String.fromEnvironment('CAPTURE_DIR');
  const phase = String.fromEnvironment('CAPTURE_PHASE');
  String path(String name) => '$dir/creative-closeout-$phase-$name';

  testWidgets('capture creative list, weekly detail and annual detail', (
    tester,
  ) async {
    expect(dir, isNotEmpty, reason: 'CAPTURE_DIR missing');
    expect(phase, isNotEmpty, reason: 'CAPTURE_PHASE missing');
    await _loadFonts();
    final boundary = GlobalKey();
    await _pumpList(tester, boundary);
    await _capture(tester, boundary, path('list-390x844-light.png'));

    await tester.tap(find.text('周报 · 2026-11-15'));
    await tester.pumpAndSettle();
    expect(find.text(_weeklyLetter).hitTestable(), findsOneWidget);
    await _capture(tester, boundary, path('weekly-detail-390x844-light.png'));
    await tester.tap(find.text('周报 · 2026-11-15'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('年报 · 2026'));
    await tester.pumpAndSettle();
    expect(find.text('2026-08-15 一起看海').hitTestable(), findsOneWidget);
    await _capture(tester, boundary, path('annual-detail-390x844-light.png'));
  });

  testWidgets('capture reduced motion and large text list states', (
    tester,
  ) async {
    expect(dir, isNotEmpty, reason: 'CAPTURE_DIR missing');
    expect(phase, isNotEmpty, reason: 'CAPTURE_PHASE missing');
    await _loadFonts();
    final boundary = GlobalKey();
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.light(),
        home: Builder(
          builder: (context) => MediaQuery(
            data: MediaQuery.of(context).copyWith(disableAnimations: true),
            child: RepaintBoundary(key: boundary, child: _list()),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await _capture(
      tester,
      boundary,
      path('reduced-motion-list-390x844-light.png'),
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.light(),
        home: Builder(
          builder: (context) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: TextScaler.linear(2.0)),
            child: RepaintBoundary(key: boundary, child: _list()),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await _capture(tester, boundary, path('large-text-list-390x844-light.png'));

    // The radio copy sits below the fold at 2.0x: scroll it into view and
    // capture the honest host-flag/client-ability rows at large text too.
    await tester.scrollUntilVisible(find.text('2026-11-17'), 120);
    await tester.pumpAndSettle();
    expect(find.text('2026-11-17'), findsOneWidget);
    await _capture(
      tester,
      boundary,
      path('large-text-radio-390x844-light.png'),
    );
  });

  testWidgets('capture the failed state with the manual retry action', (
    tester,
  ) async {
    expect(dir, isNotEmpty, reason: 'CAPTURE_DIR missing');
    expect(phase, isNotEmpty, reason: 'CAPTURE_PHASE missing');
    await _loadFonts();
    final boundary = GlobalKey();
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.light(),
        home: RepaintBoundary(
          key: boundary,
          child: CreativeScreen(
            loadReports: () async =>
                throw StateError('PRIVATE-UPSTREAM-SENTINEL'),
            loadRadio: () async => [],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('creative-retry')), findsOneWidget);
    expect(find.textContaining('读取失败，请稍后重试；不会自动重试'), findsOneWidget);
    await _capture(tester, boundary, path('failed-390x844-light.png'));
  });
}

/// Fresh loaders for every scene; the screen itself reads only these.
CreativeScreen _list() => CreativeScreen(
  loadReports: () async => [
    _summary(kind: 'weekly', periodKey: '2026-11-15'),
    _summary(kind: 'annual', periodKey: '2026'),
    _summary(
      kind: 'weekly',
      periodKey: '2026-11-08',
      status: 'missed',
      withBody: false,
    ),
    _summary(
      kind: 'weekly',
      periodKey: '2026-11-01',
      status: 'deferred',
      withBody: false,
    ),
  ],
  loadRadio: () async => [
    _episode(dateKey: '2026-11-16', offline: true),
    _episode(dateKey: '2026-11-17', offline: false),
  ],
);
