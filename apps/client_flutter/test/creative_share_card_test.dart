// CR-03 / REQ-118 production share-card contract.
//
// The card is the exact widget the report detail renders into a PNG; these
// tests pin the host-field composition, the mandatory watermark, the honest
// omission of null/empty sections, deterministic layout and the layout guards
// that keep the share image usable at large text and at narrow/wide widths.
import 'package:client_flutter/features/creative/creative_share_card.dart';
import 'package:client_flutter/net/creative_api.dart';
import 'package:client_flutter/ui/ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _watermark = '由鲸言鲸语生成 · 仅统计已授权范围';

CreativeReport _report({
  String kind = 'weekly',
  List<CreativeTopicCount> topics = const [
    CreativeTopicCount(label: '旅行', count: 3),
    CreativeTopicCount(label: '电影', count: 1),
  ],
  List<String>? keywords,
  List<String>? milestones,
  String? busiestDay,
  List<String> scopes = const ['privateChat', 'moments'],
  int completedAgreements = 2,
  int checkinDays = 4,
}) => CreativeReport(
  kind: kind,
  periodKey: kind == 'annual' ? '2025' : '2026-11-15',
  windowStartDay: kind == 'annual' ? '2025-01-01' : '2026-11-09',
  windowEndDay: kind == 'annual' ? '2025-12-31' : '2026-11-15',
  generatedAt: DateTime.utc(2026, 11, 15, 13, 31),
  commonTopics: topics,
  completedAgreements: completedAgreements,
  checkinDays: checkinDays,
  moodCurve: const {},
  letter: '',
  keywords:
      keywords ?? (kind == 'annual' ? const ['旅行', '读书', '电影'] : const []),
  milestones:
      milestones ?? (kind == 'annual' ? const ['2025-04-10 一起散步'] : const []),
  busiestDay: busiestDay ?? (kind == 'annual' ? '2025-10-01' : null),
  sourceScopes: scopes,
);

CreativeShareCard _card({String kind = 'weekly', CreativeReport? report}) =>
    CreativeShareCard(
      aiId: 'fixture-ai-atlas',
      report: report ?? _report(kind: kind),
    );

Future<void> _pumpCard(
  WidgetTester tester, {
  String kind = 'weekly',
  CreativeReport? report,
  double width = 360,
  TextScaler textScaler = TextScaler.noScaling,
  bool disableAnimations = false,
}) async {
  tester.view.physicalSize = Size(width + 40, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      theme: ThemeData.light(),
      home: Builder(
        builder: (context) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
            textScaler: textScaler,
            disableAnimations: disableAnimations,
          ),
          child: Scaffold(
            body: SingleChildScrollView(
              child: Center(
                child: SizedBox(
                  width: width,
                  child: _card(kind: kind, report: report),
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('weekly share card composes host fields and the watermark', (
    tester,
  ) async {
    await _pumpCard(tester);

    expect(find.byKey(CreativeShareCard.cardKey), findsOneWidget);
    expect(find.text('鲸言鲸语'), findsOneWidget);
    expect(find.text('周报 · 2026-11-15'), findsOneWidget);
    expect(find.text('AI：fixture-ai-atlas'), findsOneWidget);
    expect(find.text('完成的约定'), findsOneWidget);
    expect(find.text('2 项'), findsOneWidget);
    expect(find.text('打卡天数'), findsOneWidget);
    expect(find.text('4 天'), findsOneWidget);
    expect(find.text('共同话题'), findsOneWidget);
    expect(find.text('旅行 · 3 次'), findsOneWidget);
    expect(find.text('电影 · 1 次'), findsOneWidget);
    expect(find.text('来源范围'), findsOneWidget);
    expect(find.text('私聊、朋友圈'), findsOneWidget);
    expect(
      find.descendant(
        of: find.byKey(CreativeShareCard.cardKey),
        matching: find.text(_watermark),
      ),
      findsOneWidget,
    );
    // The watermark is exactly the host ShareCard contract string.
    expect(find.byKey(CreativeShareCard.watermarkKey), findsOneWidget);
    expect(
      tester.widget<Text>(find.byKey(CreativeShareCard.watermarkKey)).data,
      _watermark,
    );
    // Weekly reports never grow the annual-only sections.
    expect(find.text('年度关键词'), findsNothing);
    expect(find.text('最高频话题'), findsNothing);
    expect(find.text('年度里程碑'), findsNothing);
    expect(find.text('最热闹的一天'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('annual share card adds the annual-only host fields', (
    tester,
  ) async {
    await _pumpCard(tester, kind: 'annual');

    expect(find.text('年报 · 2025'), findsOneWidget);
    expect(find.text('年度关键词'), findsOneWidget);
    expect(find.text('旅行、读书、电影'), findsOneWidget);
    expect(find.text('最高频话题'), findsOneWidget);
    // 旅行 (3) is the maximum; host order breaks the tie the same way as detail.
    expect(find.text('旅行（3 次）'), findsOneWidget);
    expect(find.text('年度里程碑'), findsOneWidget);
    expect(find.text('2025-04-10 一起散步'), findsOneWidget);
    expect(find.text('最热闹的一天'), findsOneWidget);
    expect(find.text('2025-10-01'), findsOneWidget);
    expect(find.text(_watermark), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('empty host sections are omitted instead of invented', (
    tester,
  ) async {
    final empty = _report(
      topics: const [],
      keywords: const [],
      milestones: const [],
      busiestDay: null,
      scopes: const [],
      completedAgreements: 0,
      checkinDays: 0,
    );
    await _pumpCard(tester, report: empty);

    // Honest zero aggregates stay (they are real host numbers).
    expect(find.text('0 项'), findsOneWidget);
    expect(find.text('0 天'), findsOneWidget);
    // Null/empty sections are omitted, not filled with placeholder prose.
    for (final label in ['共同话题', '年度关键词', '最高频话题', '年度里程碑', '最热闹的一天', '来源范围']) {
      expect(find.text(label), findsNothing, reason: label);
    }
    expect(find.text('暂无共同话题'), findsNothing);
    expect(find.text('未记录来源范围'), findsNothing);
    expect(find.text('暂无年度关键词'), findsNothing);
    expect(find.text('未记录'), findsNothing);
    // The watermark is never optional.
    expect(find.text(_watermark), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    '2.0x text at a narrow width keeps every field without overflow',
    (tester) async {
      // 390 px viewport minus the sheet's 16 px side padding on each side.
      await _pumpCard(
        tester,
        kind: 'annual',
        width: 358,
        textScaler: const TextScaler.linear(2),
      );

      expect(tester.takeException(), isNull);
      expect(find.text('年报 · 2025'), findsOneWidget);
      expect(find.text('旅行、读书、电影'), findsOneWidget);
      expect(find.text('2025-04-10 一起散步'), findsOneWidget);
      expect(find.text(_watermark), findsOneWidget);
      // The card may grow vertically but never wider than its slot.
      expect(tester.getSize(find.byKey(CreativeShareCard.cardKey)).width, 358);
      expect(tester.takeException(), isNull);
    },
  );

  for (final (width, label) in [(320.0, 'narrow'), (1280.0, 'wide')]) {
    testWidgets(
      '$label ${width.toInt()}px host width renders without overflow',
      (tester) async {
        await _pumpCard(tester, kind: 'annual', width: width);

        expect(tester.takeException(), isNull);
        expect(find.byKey(CreativeShareCard.cardKey), findsOneWidget);
        expect(find.text(_watermark), findsOneWidget);
        expect(
          tester.getSize(find.byKey(CreativeShareCard.cardKey)).width,
          width,
        );
      },
    );
  }

  testWidgets(
    'reduced motion keeps the static card complete and deterministic',
    (tester) async {
      await _pumpCard(tester, disableAnimations: true);
      final first = tester.getSize(find.byKey(CreativeShareCard.cardKey));
      expect(find.text(_watermark), findsOneWidget);
      // Nothing in the share card is an animated decoration: it is a static
      // image, so reduced motion changes no content.
      expect(find.byType(JyEntrance), findsNothing);
      await tester.pumpAndSettle();
      final second = tester.getSize(find.byKey(CreativeShareCard.cardKey));
      expect(second, first);
      expect(tester.takeException(), isNull);
    },
  );
}
