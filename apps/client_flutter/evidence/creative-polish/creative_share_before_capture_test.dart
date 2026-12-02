// Real headless BEFORE captures for CR-03 / REQ-118 (report share image, PNG + watermark).
//
// This driver must compile against the PRE-feature baseline (the revision before
// the share-image feature): it references no new production symbols. Run it on
// the baseline tree to produce the "before" images, and never edit those pixels.
//
// Not picked up by `flutter test test/` (lives outside test/). Run explicitly:
//
// flutter test --no-pub --reporter expanded evidence/creative-polish/creative_share_before_capture_test.dart `
//   --dart-define=CAPTURE_DIR=<absolute evidence/creative-polish dir> `
//   --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf `
//   --dart-define=CAPTURE_ICON_FONT=<Flutter SDK>\bin\cache\artifacts\material_fonts\MaterialIcons-Regular.otf
//
// The screen is the production CreativeScreen with injected loaders (the same
// honest stand-in the unit tests use); nothing is mocked, generated or retouched.
// Viewport is 390x844 logical pixels at DPR 1, light theme.
import 'dart:io';
import 'dart:ui' as ui;

import 'package:client_flutter/features/creative/creative_screen.dart';
import 'package:client_flutter/net/creative_api.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _weeklyLetter = '这一周我们聊了很多，也约好了下次一起看电影。';

CreativeReportSummary _summary({
  required String kind,
  required String periodKey,
  String status = 'generated',
  bool withBody = true,
}) => CreativeReportSummary(
  aiId: 'fixture-ai-atlas',
  kind: kind,
  periodKey: periodKey,
  status: status,
  report: withBody
      ? CreativeReport(
          kind: kind,
          periodKey: periodKey,
          windowStartDay: kind == 'annual' ? '2025-01-01' : '2026-11-09',
          windowEndDay: kind == 'annual' ? '2025-12-31' : '2026-11-15',
          generatedAt: DateTime.utc(2026, 11, 15, 13, 31),
          commonTopics: const [
            CreativeTopicCount(label: '旅行', count: 3),
            CreativeTopicCount(label: '电影', count: 1),
          ],
          completedAgreements: 2,
          checkinDays: 4,
          moodCurve: const {'2026-11-11': 4.0, '2026-11-12': 3.5},
          letter: _weeklyLetter,
          keywords: kind == 'annual' ? const ['旅行', '读书', '电影'] : const [],
          milestones: kind == 'annual'
              ? const ['2025-04-10 一起散步', '2025-10-01 一起看海']
              : const [],
          busiestDay: kind == 'annual' ? '2025-10-01' : null,
          sourceScopes: const ['privateChat', 'moments'],
        )
      : null,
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

Future<void> _pump(WidgetTester tester, GlobalKey boundary) async {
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
            _summary(kind: 'annual', periodKey: '2025'),
          ],
          loadRadio: () async => [],
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  expect(find.text('周报 · 2026-11-15'), findsOneWidget);
  expect(find.text('年报 · 2025'), findsOneWidget);
}

void main() {
  const dir = String.fromEnvironment('CAPTURE_DIR');
  String path(String name) => '$dir/creative-polish-before-$name';

  testWidgets(
    'capture weekly and annual report detail before the share action',
    (tester) async {
      expect(dir, isNotEmpty, reason: 'CAPTURE_DIR missing');
      await _loadFonts();
      final boundary = GlobalKey();
      await _pump(tester, boundary);

      await tester.tap(find.text('周报 · 2026-11-15'));
      await tester.pumpAndSettle();
      expect(find.text(_weeklyLetter).hitTestable(), findsOneWidget);
      // The share entry is a new production symbol: it must not exist here.
      expect(find.byKey(const Key('creative-share-image')), findsNothing);
      expect(find.text('生成分享图'), findsNothing);
      expect(find.text('保存 PNG'), findsNothing);
      await _capture(tester, boundary, path('weekly-detail-390x844-light.png'));

      await tester.tap(find.text('周报 · 2026-11-15'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('年报 · 2025'));
      await tester.pumpAndSettle();
      expect(find.text('2025-10-01 一起看海').hitTestable(), findsOneWidget);
      expect(find.byKey(const Key('creative-share-image')), findsNothing);
      expect(find.text('生成分享图'), findsNothing);
      await _capture(tester, boundary, path('annual-detail-390x844-light.png'));
    },
  );
}
