// Real headless AFTER captures for CR-03 / REQ-118 (report share image, PNG + watermark).
//
// This is the branch-side driver: it needs the production share-image symbols
// (CreativeShareCard, the report-detail action and the save bridge) and must be
// run against the feature tree. The matching BEFORE driver is
// `creative_share_before_capture_test.dart`, which compiles against the
// pre-feature baseline and asserts the action does not exist there.
//
// Not picked up by `flutter test test/` (lives outside test/). Run explicitly:
//
// flutter test --no-pub --reporter expanded evidence/creative-polish/creative_share_after_capture_test.dart `
//   --dart-define=CAPTURE_DIR=<absolute evidence/creative-polish dir> `
//   --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf `
//   --dart-define=CAPTURE_ICON_FONT=<Flutter SDK>\bin\cache\artifacts\material_fonts\MaterialIcons-Regular.otf
//
// The screen is the production CreativeScreen with injected loaders and the
// production save path; the only substitution is the final platform write,
// whose received bytes are asserted as real PNG and written to disk here.
// Viewport is 390x844 logical pixels at DPR 1, light theme.
import 'dart:io';
import 'dart:ui' as ui;

import 'package:client_flutter/features/creative/creative_screen.dart';
import 'package:client_flutter/features/creative/creative_share_card.dart';
import 'package:client_flutter/net/creative_api.dart';
import 'package:client_flutter/platform/native_platform.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _weeklyLetter = '这一周我们聊了很多，也约好了下次一起看电影。';
const _annualLetter = '今年我们从春天的散步聊到秋天的海。';

/// The PNG bytes the production share sheet produced for the last save.
Uint8List? _savedPng;

Future<PlatformSavedFile?> _saveShareImage(Uint8List bytes) async {
  _savedPng = bytes;
  return PlatformSavedFile(
    name: 'creative-polish-share-card-sample.png',
    bytes: bytes.length,
  );
}

CreativeReportSummary _summary({
  required String kind,
  required String periodKey,
}) => CreativeReportSummary(
  aiId: 'fixture-ai-atlas',
  kind: kind,
  periodKey: periodKey,
  status: 'generated',
  report: CreativeReport(
    kind: kind,
    periodKey: periodKey,
    windowStartDay: kind == 'annual' ? '2025-01-01' : '2026-11-09',
    windowEndDay: kind == 'annual' ? '2025-12-31' : '2026-11-15',
    generatedAt: DateTime.utc(2026, 11, 15, 13, 31),
    commonTopics: kind == 'annual'
        ? const [
            CreativeTopicCount(label: '旅行', count: 24),
            CreativeTopicCount(label: '电影', count: 12),
            CreativeTopicCount(label: '读书', count: 8),
          ]
        : const [
            CreativeTopicCount(label: '旅行', count: 3),
            CreativeTopicCount(label: '电影', count: 1),
          ],
    completedAgreements: kind == 'annual' ? 16 : 2,
    checkinDays: kind == 'annual' ? 38 : 4,
    moodCurve: const {'2026-11-11': 4.0, '2026-11-12': 3.5},
    letter: kind == 'annual' ? _annualLetter : _weeklyLetter,
    keywords: kind == 'annual' ? const ['旅行', '读书', '电影'] : const [],
    milestones: kind == 'annual'
        ? const ['2025-04-10 一起散步', '2025-10-01 一起看海']
        : const [],
    busiestDay: kind == 'annual' ? '2025-10-01' : null,
    sourceScopes: kind == 'annual'
        ? const ['groupChat', 'moments']
        : const ['privateChat', 'moments'],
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

Future<Uint8List> _capture(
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
  final bytes = png!.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes);
  File(path).writeAsBytesSync(bytes);
  return bytes;
}

bool _sameBytes(Uint8List a, Uint8List b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

Future<void> _pump(WidgetTester tester, GlobalKey boundary) async {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  // The boundary wraps the whole app (outside MaterialApp/Navigator) so modal
  // bottom-sheet routes are part of the captured surface too.
  await tester.pumpWidget(
    RepaintBoundary(
      key: boundary,
      child: MaterialApp(
        theme: ThemeData.light(),
        home: CreativeScreen(
          loadReports: () async => [
            _summary(kind: 'weekly', periodKey: '2026-11-15'),
            _summary(kind: 'annual', periodKey: '2025'),
          ],
          loadRadio: () async => [],
          saveShareImage: _saveShareImage,
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  expect(find.text('周报 · 2026-11-15'), findsOneWidget);
  expect(find.text('年报 · 2025'), findsOneWidget);
}

/// Taps "保存 PNG" and pumps in the real async zone until the production
/// capture + save path reports an outcome. Returns the received PNG bytes.
Future<Uint8List> _saveFromSheet(WidgetTester tester) async {
  _savedPng = null;
  await tester.runAsync(() async {
    await tester.tap(find.byKey(const Key('creative-share-save')));
    final elapsed = Stopwatch()..start();
    while (_savedPng == null && elapsed.elapsed < const Duration(seconds: 15)) {
      await tester.pump(const Duration(milliseconds: 16));
      await Future<void>.delayed(const Duration(milliseconds: 12));
    }
  });
  await tester.pumpAndSettle();
  final bytes = _savedPng;
  expect(bytes, isNotNull, reason: 'share sheet produced no PNG bytes');
  return bytes!;
}

Future<(int, int)> _pngSize(WidgetTester tester, Uint8List bytes) async {
  final size = await tester.runAsync(() async {
    final codec = await ui.instantiateImageCodec(bytes);
    final frame = await codec.getNextFrame();
    final result = (frame.image.width, frame.image.height);
    frame.image.dispose();
    codec.dispose();
    return result;
  });
  return size!;
}

void main() {
  const dir = String.fromEnvironment('CAPTURE_DIR');
  String path(String name) => '$dir/creative-polish-after-$name';

  testWidgets('capture the share action, the sheet and real saved PNGs', (
    tester,
  ) async {
    expect(dir, isNotEmpty, reason: 'CAPTURE_DIR missing');
    await _loadFonts();
    final boundary = GlobalKey();
    await _pump(tester, boundary);

    // Weekly detail with the new action visible inside the expanded card.
    await tester.tap(find.text('周报 · 2026-11-15'));
    await tester.pumpAndSettle();
    expect(find.text(_weeklyLetter).hitTestable(), findsOneWidget);
    expect(find.byKey(const Key('creative-share-image')), findsOneWidget);
    expect(find.text('生成分享图'), findsOneWidget);
    final weeklyDetailPng = await _capture(
      tester,
      boundary,
      path('weekly-detail-390x844-light.png'),
    );

    // The sheet previews the production card (weekly) and states the honest
    // scope: a local PNG save, no moments/OS share intent.
    await tester.tap(find.byKey(const Key('creative-share-image')));
    await tester.pumpAndSettle();
    expect(find.text('分享图预览'), findsOneWidget);
    expect(find.byType(CreativeShareCard), findsOneWidget);
    expect(find.text(CreativeShareCard.watermark), findsOneWidget);
    expect(
      tester.widget<Text>(find.byKey(const Key('creative-share-note'))).data,
      contains('本端不提供朋友圈或系统分享'),
    );
    final weeklySheetPng = await _capture(
      tester,
      boundary,
      path('share-sheet-weekly-390x844-light.png'),
    );
    // Guard against a silently missed overlay: the open sheet must change the
    // captured frame instead of repeating the detail image byte for byte.
    expect(_sameBytes(weeklyDetailPng, weeklySheetPng), isFalse);

    // Real production save: RepaintBoundary.toImage -> PNG -> injected bridge.
    final weeklyPng = await _saveFromSheet(tester);
    expect(weeklyPng.sublist(0, 8), const [
      0x89,
      0x50,
      0x4E,
      0x47,
      0x0D,
      0x0A,
      0x1A,
      0x0A,
    ]);
    final weeklySize = await _pngSize(tester, weeklyPng);
    expect(weeklySize.$1, greaterThanOrEqualTo(1000));
    expect(weeklySize.$2, greaterThan(600));
    expect(find.textContaining('已保存：'), findsOneWidget);
    File('$dir/creative-polish-share-card-weekly-sample.png')
        .writeAsBytesSync(weeklyPng);

    // Close, collapse the weekly detail and open the annual one; the annual
    // card is the full CR-03 Wrapped composition.
    await tester.tap(find.byKey(const Key('creative-share-close')));
    await tester.pumpAndSettle();
    expect(find.text('分享图预览'), findsNothing);
    await tester.tap(find.text('周报 · 2026-11-15'));
    await tester.pumpAndSettle();
    expect(find.text(_weeklyLetter), findsNothing);
    await tester.tap(find.text('年报 · 2025'));
    await tester.pumpAndSettle();
    expect(find.text(_annualLetter), findsOneWidget);
    expect(find.byKey(const Key('creative-share-image')), findsOneWidget);
    final annualDetailPng = await _capture(
      tester,
      boundary,
      path('annual-detail-390x844-light.png'),
    );

    await tester.tap(find.byKey(const Key('creative-share-image')));
    await tester.pumpAndSettle();
    expect(find.byType(CreativeShareCard), findsOneWidget);
    expect(
      find.descendant(
        of: find.byType(CreativeShareCard),
        matching: find.text('年度关键词'),
      ),
      findsOneWidget,
    );
    expect(find.text(CreativeShareCard.watermark), findsOneWidget);
    final annualSheetPng = await _capture(
      tester,
      boundary,
      path('share-sheet-annual-390x844-light.png'),
    );
    expect(_sameBytes(annualDetailPng, annualSheetPng), isFalse);

    final annualPng = await _saveFromSheet(tester);
    expect(annualPng.sublist(0, 8), const [
      0x89,
      0x50,
      0x4E,
      0x47,
      0x0D,
      0x0A,
      0x1A,
      0x0A,
    ]);
    final annualSize = await _pngSize(tester, annualPng);
    expect(annualSize.$1, greaterThanOrEqualTo(1000));
    expect(annualSize.$2, greaterThan(weeklySize.$2));
    File('$dir/creative-polish-share-card-annual-sample.png')
        .writeAsBytesSync(annualPng);
    expect(tester.takeException(), isNull);
  });
}
