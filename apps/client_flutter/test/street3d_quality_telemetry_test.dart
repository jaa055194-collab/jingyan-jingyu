import 'package:client_flutter/features/settings/settings_screen.dart';
import 'package:client_flutter/features/world/street3d_perf_screen.dart';
import 'package:client_flutter/features/world/street3d_protocol.dart';
import 'package:client_flutter/features/world/street3d_quality.dart';
import 'package:client_flutter/features/world/street3d_telemetry.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'ui_test.dart' show TestShellModel;

Street3DStats _stats({
  int windowSeq = 1,
  int frames = 30,
  int durationMs = 1000,
  String mode = 'running',
  int shown = 7,
  int culled = 3,
  int unplaced = 1,
  double? heapUsedMb = 48.2,
  String quality = 'high',
}) => Street3DStats(
  fps: 29.9,
  frameMs: 3.2,
  calls: 71,
  mode: mode,
  shown: shown,
  culled: culled,
  unplaced: unplaced,
  pixelRatio: 2,
  renderScale: 1,
  heapUsedMb: heapUsedMb,
  window: Street3DStatsWindow(
    frames: frames,
    durationMs: durationMs,
    windowSeq: windowSeq,
    segment: 1,
    dropped: 0,
    intervalCount: 2,
    intervalsUs: const [33400, 33300],
    fps: 29.98,
    p50Ms: 33.4,
    p95Ms: 33.4,
    p99Ms: 33.4,
    worstMs: 33.4,
    meanMs: 33.35,
    slow1MeanMs: 33.4,
    low1Fps: null,
    low1Unavailable: 'sample_below_100',
    cpuStepMeanMs: 3.2,
    cpuStepPeakMs: 5.1,
    callsMean: 71.5,
    callsPeak: 74,
    triangles: 4210,
    geometries: 18,
    textures: 9,
    programs: 6,
  ),
  profile: Street3DStatsProfile(
    quality: quality,
    profileVersion: 1,
    adaptiveResolution: false,
    pixelRatio: 2,
    renderScale: 1,
    bufferWidth: 780,
    bufferHeight: 1688,
    antialias: true,
    shadowMapSize: 2048,
    pageEpochMs: 0,
  ),
  assets: const Street3DStatsAssets(
    mode: 'glb',
    shellReady: true,
    currentCellReady: true,
    loadedCells: 3,
    doorLeaves: 11,
    loadedVrm: true,
    visibleActors: 2,
    vrmInstances: 2,
  ),
  milestones: const {'pageReadyMs': 120, 'firstContentSubmitMs': 420.5},
  actions: const Street3DStatsActions(
    submitted: 2,
    applied: 2,
    failed: 0,
    pending: 0,
    samples: [Street3DActionSample(kind: 'door', ms: 12.3)],
  ),
);

void main() {
  group('Street3DQuality', () {
    test('three explicit tiers with wire values, labels and fallback', () {
      expect(Street3DQuality.values.map((q) => q.wire), ['low', 'mid', 'high']);
      expect(Street3DQuality.fromWire('low'), Street3DQuality.low);
      expect(Street3DQuality.fromWire('mid'), Street3DQuality.mid);
      expect(Street3DQuality.fromWire('high'), Street3DQuality.high);
      for (final bad in [null, '', 'ultra', 3, true]) {
        expect(Street3DQuality.fromWire(bad), Street3DQuality.high);
      }
      expect(street3dDefaultQuality, Street3DQuality.high);
      expect(Street3DQuality.high.label, '高清');
      expect(Street3DQuality.mid.label, '均衡');
      expect(Street3DQuality.low.label, '低耗');
    });
  });

  group('Street3DTelemetryController', () {
    test('ring keeps the newest windows and counts drops', () {
      final telemetry = Street3DTelemetryController(limit: 2);
      telemetry.record(_stats(windowSeq: 1));
      telemetry.record(_stats(windowSeq: 2));
      telemetry.record(_stats(windowSeq: 3));
      expect(telemetry.windows.map((s) => s.window!.windowSeq), [2, 3]);
      expect(telemetry.received, 3);
      expect(telemetry.dropped, 1);
      expect(telemetry.latest!.window!.windowSeq, 3);
      telemetry.clear();
      expect(telemetry.windows, isEmpty);
      expect(telemetry.received, 0);
    });

    test('web_stats export keeps exact frames/duration/mode/shown/culled', () {
      final telemetry = Street3DTelemetryController();
      telemetry.record(_stats(windowSeq: 1, frames: 30, durationMs: 1000));
      telemetry.record(
        _stats(
          windowSeq: 2,
          frames: 0,
          durationMs: 1000,
          mode: 'idle',
          shown: 0,
          culled: 0,
          unplaced: 0,
        ),
      );
      expect(telemetry.toWebStatsJson(), {
        'samples': [
          {
            'frames': 30,
            'durationMs': 1000,
            'mode': 'running',
            'shown': 7,
            'culled': 3,
          },
          {
            'frames': 0,
            'durationMs': 1000,
            'mode': 'idle',
            'shown': 0,
            'culled': 0,
          },
        ],
      });
    });

    test('exports are sanitized and recomputable', () {
      final telemetry = Street3DTelemetryController();
      telemetry.record(_stats(windowSeq: 4));
      final export = telemetry.toExportJson();
      expect(export['version'], 1);
      expect(export['source'], 'street3d');
      expect(export['received'], 1);
      final windows = export['windows'] as List;
      final only = windows.single as Map;
      expect(only.keys.toSet(), {
        'fps',
        'frameMs',
        'calls',
        'mode',
        'residents',
        'pixelRatio',
        'renderScale',
        'heapUsedMb',
        'window',
        'profile',
        'assets',
        'milestones',
        'actions',
      });
      // No account / resident / space / URL / model text can appear: every
      // value is a number, a bounded enum string or a nested map of those.
      final text = export.toString();
      expect(text.contains('alice'), isFalse);
      expect(text.contains('http'), isFalse);
      expect(text.contains('modelId'), isFalse);
      expect((only['window'] as Map)['intervalsUs'], [33400, 33300]);
      final lines = telemetry.toFrameIntervalsJsonl().split('\n');
      expect(lines, hasLength(1));
      expect(lines.single, contains('"windowSeq":4'));
      expect(lines.single, contains('"intervalsUs":[33400,33300]'));
    });

    test('notifies listeners on record and clear', () {
      final telemetry = Street3DTelemetryController();
      var calls = 0;
      telemetry.addListener(() => calls += 1);
      telemetry.record(_stats());
      telemetry.clear();
      expect(calls, 2);
    });
  });

  group('Settings 3D quality entry', () {
    Future<void> pumpSettings(
      WidgetTester tester, {
      required Street3DQuality quality,
      required Future<void> Function(Street3DQuality) onChanged,
    }) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SettingsScreen(
              model: TestShellModel(),
              onBack: () {},
              street3dQuality: quality,
              onStreet3DQualityChanged: onChanged,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    testWidgets('shows the current tier and persists a picked tier', (
      tester,
    ) async {
      final picked = <Street3DQuality>[];
      await pumpSettings(
        tester,
        quality: Street3DQuality.high,
        onChanged: (value) async => picked.add(value),
      );
      final tile = find.byKey(const Key('settings-street3d-quality'));
      await tester.scrollUntilVisible(tile, 240);
      await tester.pumpAndSettle();
      expect(find.text('3D 街区画质'), findsOneWidget);
      expect(
        find.descendant(of: tile, matching: find.text('高清')),
        findsOneWidget,
      );

      await tester.tap(tile);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('street3d-quality-high')), findsOneWidget);
      expect(find.byKey(const Key('street3d-quality-mid')), findsOneWidget);
      expect(find.byKey(const Key('street3d-quality-low')), findsOneWidget);
      expect(find.textContaining('固定渲染比例，不自动降低分辨率'), findsOneWidget);

      await tester.tap(find.byKey(const Key('street3d-quality-mid')));
      await tester.pumpAndSettle();
      expect(picked, [Street3DQuality.mid]);
      expect(
        find.descendant(of: tile, matching: find.text('均衡')),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('without a runtime the sheet is read-only and shows the tier', (
      tester,
    ) async {
      await pumpSettings(
        tester,
        quality: Street3DQuality.low,
        onChanged: (_) async {},
      );
      final tile = find.byKey(const Key('settings-street3d-quality'));
      await tester.scrollUntilVisible(tile, 240);
      await tester.pumpAndSettle();
      expect(
        find.descendant(of: tile, matching: find.text('低耗')),
        findsOneWidget,
      );
    });
  });

  group('Street3DPerfScreen', () {
    testWidgets('empty state explains how to capture', (tester) async {
      final telemetry = Street3DTelemetryController();
      await tester.pumpWidget(
        MaterialApp(
          home: Street3DPerfScreen(
            model: TestShellModel(),
            telemetry: telemetry,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('3D 性能诊断'), findsOneWidget);
      expect(find.byKey(const Key('street3d-perf-empty')), findsOneWidget);
      expect(find.byKey(const Key('street3d-capture-toggle')), findsOneWidget);
      final toggle = tester.widget<SwitchListTile>(
        find.byKey(const Key('street3d-capture-toggle')),
      );
      expect(toggle.onChanged, isNull, reason: 'no runtime, honest read-only');
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('shows the latest window, milestones and sanitized export', (
      tester,
    ) async {
      final telemetry = Street3DTelemetryController();
      telemetry.record(_stats(windowSeq: 7, quality: 'mid'));
      await tester.pumpWidget(
        MaterialApp(
          home: Street3DPerfScreen(
            model: TestShellModel(),
            telemetry: telemetry,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('第 7 个'), findsOneWidget);
      expect(find.textContaining('30 帧 / 1000 ms'), findsOneWidget);
      expect(find.textContaining('sample_below_100'), findsOneWidget);
      final scrollable = find.byType(Scrollable).first;
      await tester.scrollUntilVisible(
        find.textContaining('生效画质'),
        200,
        scrollable: scrollable,
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('mid（profile v1）'), findsOneWidget);
      await tester.scrollUntilVisible(
        find.textContaining('内容里程碑'),
        200,
        scrollable: scrollable,
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('首个真实内容帧 420.5 ms'), findsOneWidget);
      await tester.scrollUntilVisible(
        find.byKey(const Key('street3d-export-copy')),
        200,
        scrollable: scrollable,
      );
      expect(find.byKey(const Key('street3d-export-copy')), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });
  });
}
