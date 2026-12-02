// CR-03 / REQ-118 report share-image flow contract.
//
// Covers: the share action exists only when a save bridge is wired; the sheet
// previews the production share card (with its watermark); "保存 PNG" renders
// that card through RepaintBoundary.toImage and hands real PNG bytes to the
// injected bridge; success / cancel / failure states are honest; the report
// detail still expands and collapses exactly as before. No moments or OS share
// intent is implied anywhere: the note says only a local file save happens.
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:client_flutter/features/creative/creative_screen.dart';
import 'package:client_flutter/features/creative/creative_share_card.dart';
import 'package:client_flutter/net/creative_api.dart';
import 'package:client_flutter/platform/native_platform.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _watermark = '由鲸言鲸语生成 · 仅统计已授权范围';
const _letter = '这一周我们聊了很多。';
const _savedName = '鲸言鲸语-分享图.png';

typedef _SaveImage = Future<PlatformSavedFile?> Function(Uint8List bytes);

CreativeReport _report({String kind = 'weekly'}) => CreativeReport(
  kind: kind,
  periodKey: kind == 'annual' ? '2025' : '2026-11-15',
  windowStartDay: kind == 'annual' ? '2025-01-01' : '2026-11-09',
  windowEndDay: kind == 'annual' ? '2025-12-31' : '2026-11-15',
  generatedAt: DateTime.utc(2026, 11, 15, 13, 31),
  commonTopics: const [
    CreativeTopicCount(label: '旅行', count: 3),
    CreativeTopicCount(label: '电影', count: 1),
  ],
  completedAgreements: 2,
  checkinDays: 4,
  moodCurve: const {'2026-11-11': 4.0},
  letter: _letter,
  keywords: kind == 'annual' ? const ['旅行', '读书', '电影'] : const [],
  milestones: kind == 'annual' ? const ['2025-04-10 一起散步'] : const [],
  busiestDay: kind == 'annual' ? '2025-10-01' : null,
  sourceScopes: const ['privateChat', 'moments'],
);

CreativeReportSummary _summary({String kind = 'weekly'}) =>
    CreativeReportSummary(
      aiId: 'fixture-ai-atlas',
      kind: kind,
      periodKey: kind == 'annual' ? '2025' : '2026-11-15',
      status: 'generated',
      report: _report(kind: kind),
    );

Future<void> _pump(
  WidgetTester tester, {
  _SaveImage? save,
  Size size = const Size(390, 844),
  TextScaler textScaler = TextScaler.noScaling,
  Listenable? sessionChanges,
  Object? Function()? sessionContext,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      theme: ThemeData.light(),
      home: Builder(
        builder: (context) => MediaQuery(
          data: MediaQuery.of(context).copyWith(textScaler: textScaler),
          child: CreativeScreen(
            loadReports: () async => [_summary()],
            loadRadio: () async => [],
            saveShareImage: save,
            sessionChanges: sessionChanges,
            sessionContext: sessionContext,
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _expand(WidgetTester tester) async {
  await tester.tap(find.text('周报 · 2026-11-15'));
  await tester.pumpAndSettle();
  expect(find.text(_letter), findsOneWidget);
}

Future<void> _openSheet(WidgetTester tester) async {
  final action = find.byKey(const Key('creative-share-image'));
  // At 2.0x text the action can sit just below the fold; the list scrolls.
  await tester.ensureVisible(action);
  await tester.pumpAndSettle();
  await tester.tap(action);
  await tester.pumpAndSettle();
  expect(find.text('分享图预览'), findsOneWidget);
}

/// Taps "保存 PNG" and pumps (in the real async zone) until the sheet reports
/// an outcome. The capture itself is a real `toImage` engine call, so the test
/// must leave the fake clock while it runs.
Future<void> _tapSaveAndWait(WidgetTester tester) async {
  await tester.runAsync(() async {
    await tester.tap(find.byKey(const Key('creative-share-save')));
    final elapsed = Stopwatch()..start();
    while (find.byKey(const Key('creative-share-status')).evaluate().isEmpty &&
        elapsed.elapsed < const Duration(seconds: 10)) {
      await tester.pump(const Duration(milliseconds: 16));
      await Future<void>.delayed(const Duration(milliseconds: 12));
    }
  });
  await tester.pumpAndSettle();
}

Future<Size> _decodePng(WidgetTester tester, Uint8List bytes) async {
  final decoded = await tester.runAsync(() async {
    final codec = await ui.instantiateImageCodec(bytes);
    final frame = await codec.getNextFrame();
    final size = Size(
      frame.image.width.toDouble(),
      frame.image.height.toDouble(),
    );
    frame.image.dispose();
    codec.dispose();
    return size;
  });
  return decoded!;
}

void main() {
  testWidgets(
    'without a save bridge the report detail offers no share action',
    (tester) async {
      await _pump(tester);
      await _expand(tester);

      expect(find.byKey(const Key('creative-share-image')), findsNothing);
      expect(find.text('生成分享图'), findsNothing);
      expect(find.byKey(const Key('creative-share-image-note')), findsNothing);
      // The existing detail contract is untouched.
      expect(find.text('完成的约定：2 项'), findsOneWidget);
      expect(find.text('打卡天数：4 天'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('wired save bridge shows the action and the card preview sheet', (
    tester,
  ) async {
    await _pump(
      tester,
      save: (bytes) async =>
          PlatformSavedFile(name: _savedName, bytes: bytes.length),
    );
    await _expand(tester);

    final action = find.byKey(const Key('creative-share-image'));
    expect(action, findsOneWidget);
    expect(find.text('生成分享图'), findsOneWidget);
    // Honest scope right where the action is: local PNG save, no moments/share.
    expect(find.textContaining('本端不提供朋友圈或系统分享'), findsOneWidget);

    await _openSheet(tester);
    // The sheet previews the production share card, watermark included.
    expect(find.byType(CreativeShareCard), findsOneWidget);
    expect(
      find.descendant(
        of: find.byType(CreativeShareCard),
        matching: find.text(_watermark),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byType(CreativeShareCard),
        matching: find.text('周报 · 2026-11-15'),
      ),
      findsOneWidget,
    );
    expect(find.byKey(const Key('creative-share-save')), findsOneWidget);
    expect(find.text('保存 PNG'), findsOneWidget);
    expect(find.textContaining('仅保存为带水印的 PNG 文件'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('save hands real PNG bytes to the bridge and reports the file', (
    tester,
  ) async {
    Uint8List? savedBytes;
    await _pump(
      tester,
      size: const Size(1280, 960),
      save: (bytes) async {
        savedBytes = bytes;
        return PlatformSavedFile(name: _savedName, bytes: bytes.length);
      },
    );
    await _expand(tester);
    await _openSheet(tester);
    await _tapSaveAndWait(tester);

    expect(savedBytes, isNotNull);
    final bytes = savedBytes!;
    // A real PNG signature, not a placeholder payload.
    expect(bytes.sublist(0, 8), const [
      0x89,
      0x50,
      0x4E,
      0x47,
      0x0D,
      0x0A,
      0x1A,
      0x0A,
    ]);
    expect(bytes.length, greaterThan(1000));
    // ~3x a 360 px card: about 1080 px wide, readable at share size.
    final size = await _decodePng(tester, bytes);
    expect(size.width, 1080);
    expect(size.height, greaterThan(600));
    // Honest success state naming the file the user picked.
    expect(find.text('已保存：$_savedName'), findsOneWidget);
    expect(find.byKey(const Key('creative-share-status')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a cancelled platform dialog is reported as cancelled', (
    tester,
  ) async {
    await _pump(tester, save: (bytes) async => null);
    await _expand(tester);
    await _openSheet(tester);
    await _tapSaveAndWait(tester);

    expect(find.text('已取消保存'), findsOneWidget);
    expect(find.textContaining('已保存'), findsNothing);
    expect(find.byKey(const Key('creative-share-status')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a failed save is reported honestly without the platform error', (
    tester,
  ) async {
    await _pump(
      tester,
      save: (bytes) async => throw StateError('PRIVATE-SAVE-FAILURE-SENTINEL'),
    );
    await _expand(tester);
    await _openSheet(tester);
    await _tapSaveAndWait(tester);

    expect(find.text('保存失败，请重试'), findsOneWidget);
    expect(find.textContaining('已保存'), findsNothing);
    expect(find.textContaining('PRIVATE-SAVE-FAILURE-SENTINEL'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('detail still expands and collapses with the share sheet wired', (
    tester,
  ) async {
    await _pump(tester, save: (bytes) async => null);
    await _expand(tester);
    expect(find.byKey(const Key('creative-share-image')), findsOneWidget);

    await _openSheet(tester);
    await tester.tap(find.byKey(const Key('creative-share-close')));
    await tester.pumpAndSettle();
    expect(find.text('分享图预览'), findsNothing);
    expect(find.text(_letter), findsOneWidget);

    await tester.tap(find.text('周报 · 2026-11-15'));
    await tester.pumpAndSettle();
    expect(find.text(_letter), findsNothing);
    expect(find.byKey(const Key('creative-share-image')), findsNothing);
  });

  testWidgets('2.0x text keeps the sheet and save action usable', (
    tester,
  ) async {
    await _pump(
      tester,
      textScaler: const TextScaler.linear(2),
      save: (bytes) async => null,
    );
    await _expand(tester);
    await _openSheet(tester);

    expect(find.byType(CreativeShareCard), findsOneWidget);
    expect(find.text(_watermark), findsOneWidget);
    expect(find.byKey(const Key('creative-share-save')), findsOneWidget);
    expect(tester.takeException(), isNull);
    await _tapSaveAndWait(tester);
    expect(find.text('已取消保存'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('an invalidated session closes the open share sheet', (
    tester,
  ) async {
    final session = _FakeSession();
    addTearDown(session.dispose);
    await _pump(
      tester,
      save: (bytes) async => null,
      sessionChanges: session,
      sessionContext: () => session.context,
    );
    await _expand(tester);
    await _openSheet(tester);

    session.invalidate();
    await tester.pumpAndSettle();
    expect(find.text('分享图预览'), findsNothing);
    expect(find.byKey(const Key('creative-session-invalid')), findsOneWidget);
    expect(find.byType(CreativeShareCard), findsNothing);
    expect(tester.takeException(), isNull);
  });
}

class _FakeSession extends ChangeNotifier {
  Object? context = Object();

  void invalidate() {
    context = null;
    notifyListeners();
  }
}
