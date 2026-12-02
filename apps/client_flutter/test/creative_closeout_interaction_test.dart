// Creative closeout interaction contract.
//
// Covers the honest radio copy (host offline flag vs. this client's lack of
// audio download/cache/playback), the JyPressable wrapping of the manual retry,
// the disabled refresh pressable while unbound/loading, the already-specified
// JyEntrance staggering of report-detail sections, the deterministic annual
// 最高频话题 line, and focused reduced-motion / large-text / narrow-wide
// viewport guards proving no overflow and preserved content/action state.
//
// Session invalidation and the no-automatic-retry behavior stay covered by
// creative_screen_test.dart and shell_creative_wiring_test.dart.
import 'dart:async';

import 'package:client_flutter/features/creative/creative_screen.dart';
import 'package:client_flutter/net/creative_api.dart';
import 'package:client_flutter/ui/jy_interaction.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

CreativeReportSummary _summary({
  String aiId = 'ai-profile',
  String kind = 'weekly',
  String periodKey = '2026-11-15',
  String status = 'generated',
  List<CreativeTopicCount> topics = const [
    CreativeTopicCount(label: '旅行', count: 3),
    CreativeTopicCount(label: '电影', count: 1),
  ],
  CreativeReport? report,
}) => CreativeReportSummary(
  aiId: aiId,
  kind: kind,
  periodKey: periodKey,
  status: status,
  report: report,
);

CreativeReport _report({
  String kind = 'weekly',
  List<CreativeTopicCount> topics = const [
    CreativeTopicCount(label: '旅行', count: 3),
    CreativeTopicCount(label: '电影', count: 1),
  ],
}) => CreativeReport(
  kind: kind,
  periodKey: kind == 'annual' ? '2026' : '2026-11-15',
  windowStartDay: kind == 'annual' ? '2026-01-01' : '2026-11-09',
  windowEndDay: kind == 'annual' ? '2026-12-31' : '2026-11-15',
  generatedAt: DateTime.utc(2026, 11, 15, 13, 31),
  commonTopics: topics,
  completedAgreements: 2,
  checkinDays: 4,
  moodCurve: const {'2026-11-12': 3.5, '2026-11-11': 4.0},
  letter: '这一周我们聊了很多。',
  keywords: kind == 'annual' ? const ['旅行', '电影'] : const [],
  milestones: kind == 'annual' ? const ['2026-08-15 一起看海'] : const [],
  busiestDay: kind == 'annual' ? '2026-08-15' : null,
  sourceScopes: const ['privateChat', 'moments'],
);

CreativeRadioEpisode _episode({
  String dateKey = '2026-11-16',
  bool offline = true,
}) => CreativeRadioEpisode(
  aiId: 'ai-profile',
  dateKey: dateKey,
  scheduledFor: DateTime.utc(2026, 11, 16, 15),
  generatedAt: DateTime.utc(2026, 11, 16, 14, 50),
  voiceId: 'voice-1',
  offlineCacheKey: 'cache/2026-11-16',
  playableOffline: offline,
  script: const CreativeRadioScript(
    text: '晚安，慢慢呼吸。',
    segments: [CreativeRadioSegment(kind: 'comfort', text: '晚安，慢慢呼吸。')],
  ),
);

Finder get _refreshPressable => find.ancestor(
  of: find.byKey(const Key('creative-refresh')),
  matching: find.byType(JyPressable),
);

void main() {
  testWidgets(
    'radio rows carry the host offline flag without promising client playback',
    (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: CreativeScreen(
            loadReports: () async => [],
            loadRadio: () async => [
              _episode(),
              _episode(dateKey: '2026-11-17', offline: false),
            ],
          ),
        ),
      );
      await tester.pumpAndSettle();

      // The host true/false distinction stays, labelled as the host's flag.
      expect(find.textContaining('宿主标记：可离线播放'), findsOneWidget);
      expect(find.textContaining('宿主标记：在线播放'), findsOneWidget);
      // The client states plainly that it never downloads, caches or plays.
      expect(find.text('本端不提供音频下载、缓存或播放。'), findsNWidgets(2));
      // The retained true/false icons match the flag, not a playback action.
      expect(find.byIcon(Icons.offline_pin_outlined), findsOneWidget);
      expect(find.byIcon(Icons.play_circle_outline), findsOneWidget);
    },
  );

  testWidgets('manual retry press feedback comes from JyPressable', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: CreativeScreen(
          loadReports: () async =>
              throw StateError('PRIVATE-UPSTREAM-SENTINEL'),
          loadRadio: () async => [],
        ),
      ),
    );
    await tester.pumpAndSettle();

    final retry = find.byKey(const Key('creative-retry'));
    expect(retry, findsOneWidget);
    final pressable = find.ancestor(
      of: retry,
      matching: find.byType(JyPressable),
    );
    expect(pressable, findsOneWidget);
    // The JyPressable is visual-only; the button itself owns the tap.
    expect(tester.widget<JyPressable>(pressable).onTap, isNull);
  });

  testWidgets('refresh pressable is disabled while unbound', (tester) async {
    await tester.pumpWidget(const MaterialApp(home: CreativeScreen()));
    await tester.pumpAndSettle();

    expect(_refreshPressable, findsOneWidget);
    expect(tester.widget<JyPressable>(_refreshPressable).enabled, isFalse);
    expect(
      tester
          .widget<TextButton>(find.byKey(const Key('creative-refresh')))
          .onPressed,
      isNull,
    );
  });

  testWidgets('refresh pressable stays disabled until the load settles', (
    tester,
  ) async {
    final gate = Completer<void>();
    var calls = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: CreativeScreen(
          loadReports: () async {
            calls++;
            if (calls > 1) await gate.future;
            return [_summary(report: _report())];
          },
          loadRadio: () async => [_episode()],
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(calls, 1);

    await tester.tap(find.byKey(const Key('creative-refresh')));
    await tester.pump();
    // Second load still in flight: the outer pressable must not react.
    expect(tester.widget<JyPressable>(_refreshPressable).enabled, isFalse);
    expect(
      tester
          .widget<TextButton>(find.byKey(const Key('creative-refresh')))
          .onPressed,
      isNull,
    );

    gate.complete();
    await tester.pumpAndSettle();
    expect(tester.widget<JyPressable>(_refreshPressable).enabled, isTrue);
  });

  testWidgets('report detail sections stagger in with JyEntrance', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1280, 960));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        home: CreativeScreen(
          loadReports: () async => [_summary(report: _report())],
          loadRadio: () async => [],
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('周报 · 2026-11-15'));
    await tester.pumpAndSettle();
    expect(
      find.descendant(
        of: find.byType(ExpansionTile),
        matching: find.byType(JyEntrance),
      ),
      findsWidgets,
    );
    // Weekly reports never carry the annual top-topic line.
    expect(find.text('最高频话题'), findsNothing);
  });

  testWidgets(
    'annual detail names the most frequent topic with host-order ties',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 960));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      const topics = [
        CreativeTopicCount(label: '旅行', count: 3),
        CreativeTopicCount(label: '电影', count: 1),
        CreativeTopicCount(label: '读书', count: 3),
      ];
      await tester.pumpWidget(
        MaterialApp(
          home: CreativeScreen(
            loadReports: () async => [
              _summary(
                kind: 'annual',
                periodKey: '2026',
                topics: topics,
                report: _report(kind: 'annual', topics: topics),
              ),
            ],
            loadRadio: () async => [],
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('年报 · 2026'));
      await tester.pumpAndSettle();
      // 旅行 and 读书 tie at 3; the host order keeps 旅行 first.
      expect(find.text('最高频话题'), findsOneWidget);
      expect(find.text('旅行（3 次）'), findsOneWidget);
    },
  );

  testWidgets('annual detail omits the top-topic line without topics', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1280, 960));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        home: CreativeScreen(
          loadReports: () async => [
            _summary(
              kind: 'annual',
              periodKey: '2026',
              topics: const [],
              report: _report(kind: 'annual', topics: const []),
            ),
          ],
          loadRadio: () async => [],
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('年报 · 2026'));
    await tester.pumpAndSettle();
    expect(find.text('最高频话题'), findsNothing);
    expect(find.text('旅行（3 次）'), findsNothing);
  });

  testWidgets(
    'reduced motion keeps detail content and actions fully available',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(390, 844));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => MediaQuery(
              data: MediaQuery.of(context).copyWith(disableAnimations: true),
              child: CreativeScreen(
                loadReports: () async => [_summary(report: _report())],
                loadRadio: () async => [_episode()],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('周报 · 2026-11-15'));
      await tester.pumpAndSettle();
      expect(find.text('这一周我们聊了很多。'), findsOneWidget);
      expect(find.text('完成的约定：2 项'), findsOneWidget);
      expect(tester.takeException(), isNull);
      expect(tester.widget<JyPressable>(_refreshPressable).enabled, isTrue);
      expect(
        tester
            .widget<TextButton>(find.byKey(const Key('creative-refresh')))
            .onPressed,
        isNotNull,
      );
    },
  );

  testWidgets('reduced motion removes the report expansion animation', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => MediaQuery(
            data: MediaQuery.of(context).copyWith(disableAnimations: true),
            child: CreativeScreen(
              loadReports: () async => [_summary(report: _report())],
              loadRadio: () async => [],
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final tile = tester.widget<ExpansionTile>(find.byType(ExpansionTile).first);
    expect(tile.expansionAnimationStyle?.duration, Duration.zero);
    expect(tile.expansionAnimationStyle?.reverseDuration, Duration.zero);
  });

  testWidgets(
    '2.0x text at 390 px keeps content and actions without overflow',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(390, 844));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => MediaQuery(
              data: MediaQuery.of(context)
                  .copyWith(textScaler: TextScaler.linear(2.0)),
              child: CreativeScreen(
                loadReports: () async => [
                  _summary(report: _report()),
                  _summary(
                    kind: 'annual',
                    periodKey: '2026',
                    report: _report(kind: 'annual'),
                  ),
                ],
                loadRadio: () async => [
                  _episode(),
                  _episode(dateKey: '2026-11-17', offline: false),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('周报 · 2026-11-15'));
      await tester.pumpAndSettle();
      expect(find.text('这一周我们聊了很多。'), findsOneWidget);
      expect(tester.takeException(), isNull);
      // The radio section sits below the fold at 2.0x; scroll it into view.
      await tester.scrollUntilVisible(find.text('2026-11-17'), 120);
      expect(find.text('2026-11-17'), findsOneWidget);
      expect(tester.takeException(), isNull);
      expect(tester.widget<JyPressable>(_refreshPressable).enabled, isTrue);
    },
  );

  for (final (width, height, label) in [
    (375.0, 844.0, 'narrow'),
    (1280.0, 844.0, 'wide'),
  ]) {
    testWidgets(
      '$label ${width.toInt()}px viewport keeps content and actions without overflow',
      (tester) async {
        await tester.binding.setSurfaceSize(Size(width, height));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        await tester.pumpWidget(
          MaterialApp(
            home: CreativeScreen(
              loadReports: () async => [
                _summary(report: _report()),
                _summary(
                  kind: 'annual',
                  periodKey: '2026',
                  report: _report(kind: 'annual'),
                ),
              ],
              loadRadio: () async => [_episode()],
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.text('周报 · 2026-11-15'));
        await tester.pumpAndSettle();
        expect(find.text('这一周我们聊了很多。'), findsOneWidget);
        expect(find.text('关系周报 / 年报'), findsOneWidget);
        expect(tester.takeException(), isNull);
        // With the detail open the radio section can sit below the fold on
        // narrow viewports; scroll it into view before asserting it.
        await tester.scrollUntilVisible(find.text('深夜电台'), 120);
        expect(find.text('深夜电台'), findsOneWidget);
        expect(tester.takeException(), isNull);
        expect(tester.widget<JyPressable>(_refreshPressable).enabled, isTrue);
        expect(
          tester
              .widget<TextButton>(find.byKey(const Key('creative-refresh')))
              .onPressed,
          isNotNull,
        );
      },
    );
  }
}
