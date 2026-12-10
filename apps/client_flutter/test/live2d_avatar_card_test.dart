// Widget tests for Live2DAvatarCard against the fake native view in
// live2d_native_fake.dart and the in-memory store in live2d_fake_store.dart.
import 'package:client_flutter/features/world/avatar_mode.dart';
import 'package:client_flutter/features/world/avatar_swap_gate.dart';
import 'package:client_flutter/features/world/live2d_avatar_card.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'live2d_fake_store.dart';
import 'live2d_native_fake.dart';

const _card = Key('live2d-avatar-card');
const _toggle = Key('live2d-avatar-toggle');
const _body = Key('live2d-avatar-body');
const _resize = Key('live2d-avatar-resize');
const _failed = Key('live2d-avatar-failed');
const _retry = Key('live2d-avatar-retry');
const _loading = Key('live2d-avatar-loading');

/// Loading shows an infinite spinner, so pumpAndSettle would time out. A few
/// frames let channel calls, stream events and rebuilds land.
Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 6; i++) {
    await tester.pump();
  }
}

/// The mounted card plus a way to rebuild it with a different revision, which
/// is how the World page reports "this device enabled another model".
final class _CardHarness {
  _CardHarness(this.platformViews, this._repump);

  final FakeLive2DPlatformViews platformViews;
  final Future<void> Function(int revision) _repump;

  Future<void> repump({required int revision}) => _repump(revision);
}

Future<FakeLive2DPlatformViews> _pumpCard(
  WidgetTester tester, {
  required FakeLive2DFileStore store,
  double? maxHeight,
  VoidCallback? onOpenWorld,
  bool vrmFallback = false,
  AvatarMode mode = AvatarMode.live2d,
  AvatarModeController? controller,
  AvatarPlaybackSource? playback,
  int revision = 0,
}) async => (await _pumpCardHarness(
  tester,
  store: store,
  maxHeight: maxHeight,
  onOpenWorld: onOpenWorld,
  vrmFallback: vrmFallback,
  mode: mode,
  controller: controller,
  playback: playback,
  revision: revision,
)).platformViews;

Future<_CardHarness> _pumpCardHarness(
  WidgetTester tester, {
  required FakeLive2DFileStore store,
  double? maxHeight,
  VoidCallback? onOpenWorld,
  bool vrmFallback = false,
  AvatarMode mode = AvatarMode.live2d,
  AvatarModeController? controller,
  AvatarPlaybackSource? playback,
  int revision = 0,
}) async {
  final platformViews = FakeLive2DPlatformViews();
  addTearDown(platformViews.dispose);
  final modeController = controller ?? AvatarModeController();
  await modeController.setMode(mode);

  Widget build(int revision) => MaterialApp(
    home: Scaffold(
      body: Center(
        child: SizedBox(
          width: 360,
          child: Live2DAvatarCard(
            openStore: () async => store,
            supported: true,
            maxHeight: maxHeight,
            onOpenWorld: onOpenWorld,
            vrmFallback: vrmFallback,
            modeController: modeController,
            revision: revision,
            playback: playback,
            openVrmStore: () async => throw UnsupportedError('no VRM store'),
            vrmViewBuilder: (path, onCreated) => const SizedBox.expand(),
          ),
        ),
      ),
    ),
  );

  await tester.pumpWidget(build(revision));
  await _settle(tester);
  return _CardHarness(platformViews, (int next) async {
    await tester.pumpWidget(build(next));
    await _settle(tester);
  });
}

/// A read-only playback source a test can flip between playing/idle.
final class _FakePlayback {
  final _Notifier _changes = _Notifier();
  bool playing = false;

  AvatarPlaybackSource get source => AvatarPlaybackSource(
    stateOf: () => AvatarPlaybackState(playing: playing),
    changes: _changes,
  );

  void setPlaying(bool value) {
    playing = value;
    _changes.ping();
  }

  void dispose() => _changes.dispose();
}

final class _Notifier extends ChangeNotifier {
  void ping() => notifyListeners();
}

void main() {
  testWidgets('is hidden when no model is enabled', (tester) async {
    final store = FakeLive2DFileStore();
    final platformViews = await _pumpCard(tester, store: store);

    expect(find.byKey(_card), findsNothing);
    expect(find.byType(AndroidView), findsNothing);
    expect(platformViews.views, isEmpty);
  });

  testWidgets('shows the enabled model in a card and serves+loads once',
      (tester) async {
    final store = FakeLive2DFileStore()
      ..addModel('m1', displayName: '示例模型', active: true);
    final platformViews = await _pumpCard(tester, store: store);

    expect(find.byKey(_card), findsOneWidget);
    expect(find.text('示例模型'), findsOneWidget);
    expect(find.byKey(_loading), findsOneWidget);
    expect(find.byType(AndroidView), findsOneWidget);
    expect(platformViews.views, hasLength(1));
    final view = platformViews.last;
    expect(view.calls.where((call) => call.method == 'serve'), hasLength(1));
    expect(view.calls.first.arguments, {'directory': store.modelDirectory('m1')});

    await view.boot();
    await _settle(tester);
    expect(view.postedCommands, ['load']);

    await view.ready(modelId: 'm1');
    await _settle(tester);
    expect(find.byKey(_loading), findsNothing);

    // Rebuilding does not mount another view or serve/load again.
    await tester.pump();
    expect(platformViews.views, hasLength(1));
    expect(view.calls.where((call) => call.method == 'serve'), hasLength(1));
    expect(view.postedCommands, ['load']);
  });

  testWidgets('collapsing hides the view area and expanding restores it',
      (tester) async {
    final store = FakeLive2DFileStore()
      ..addModel('m1', displayName: '示例模型', active: true);
    final platformViews = await _pumpCard(tester, store: store);
    final first = platformViews.last;
    await first.boot();
    await first.ready(modelId: 'm1');
    await _settle(tester);
    expect(find.byType(AndroidView), findsOneWidget);

    await tester.tap(find.byKey(_toggle));
    await _settle(tester);
    expect(find.byType(AndroidView), findsNothing);
    expect(find.byKey(_body), findsNothing);
    // The header stays for re-expanding.
    expect(find.text('示例模型'), findsOneWidget);

    await tester.tap(find.byKey(_toggle));
    await _settle(tester);
    expect(find.byType(AndroidView), findsOneWidget);
    // A fresh platform view is mounted, which reloads the model.
    expect(platformViews.views, hasLength(2));
    expect(platformViews.last.calls.first.arguments, {
      'directory': store.modelDirectory('m1'),
    });
  });

  testWidgets('dragging the handle changes height within the clamps',
      (tester) async {
    final store = FakeLive2DFileStore()
      ..addModel('m1', displayName: '示例模型', active: true);
    await _pumpCard(tester, store: store, maxHeight: 300);

    expect(tester.getSize(find.byKey(_body)).height, 220);

    await tester.drag(find.byKey(_resize), const Offset(0, -400));
    await _settle(tester);
    expect(tester.getSize(find.byKey(_body)).height, 120);

    await tester.drag(find.byKey(_resize), const Offset(0, 400));
    await _settle(tester);
    expect(tester.getSize(find.byKey(_body)).height, 300);
  });

  testWidgets('a failure offers a retry and the World settings action',
      (tester) async {
    final store = FakeLive2DFileStore()
      ..addModel('m1', displayName: '示例模型', active: true);
    var openedWorld = 0;
    final platformViews = await _pumpCard(
      tester,
      store: store,
      onOpenWorld: () => openedWorld++,
    );
    final first = platformViews.last;
    await first.boot();
    await first.viewerError('模型无法显示', code: 'render_failed');
    await _settle(tester);

    expect(find.byKey(_failed), findsOneWidget);
    expect(find.byKey(_retry), findsOneWidget);
    await tester.tap(find.byKey(const Key('live2d-avatar-open-world')));
    expect(openedWorld, 1);
  });

  testWidgets('a failure can show the bundled VRM fallback', (tester) async {
    final store = FakeLive2DFileStore()
      ..addModel('m1', displayName: '示例模型', active: true);
    final platformViews = await _pumpCard(
      tester,
      store: store,
      vrmFallback: true,
    );
    final first = platformViews.last;
    await first.boot();
    await first.viewerError('模型无法显示', code: 'render_failed');
    await _settle(tester);

    expect(find.byKey(const Key('live2d-avatar-vrm-fallback')), findsOneWidget);
    expect(find.byKey(const Key('live2d-avatar-vrm-view')), findsOneWidget);
    expect(find.byKey(const Key('live2d-avatar-vrm-retry')), findsOneWidget);
  });

  testWidgets('a failure shows an honest message and retry recovers',
      (tester) async {
    final store = FakeLive2DFileStore()
      ..addModel('m1', displayName: '示例模型', active: true);
    final platformViews = await _pumpCard(tester, store: store);
    final first = platformViews.last;
    await first.boot();
    await first.viewerError('模型无法显示', code: 'render_failed');
    await _settle(tester);

    expect(find.byKey(_failed), findsOneWidget);
    expect(find.byKey(_retry), findsOneWidget);

    await tester.tap(find.byKey(_retry));
    await _settle(tester);
    expect(platformViews.views, hasLength(2));
    expect(platformViews.disposed, contains(first.viewId));

    final second = platformViews.last;
    await second.boot();
    await second.ready(modelId: 'm1');
    await _settle(tester);
    expect(find.byKey(_failed), findsNothing);
    expect(find.byType(AndroidView), findsOneWidget);
  });

  testWidgets('FR-39: a model change waits for read-aloud to finish',
      (tester) async {
    final store = FakeLive2DFileStore()
      ..addModel('m1', displayName: '模型一', active: true);
    final playback = _FakePlayback();
    addTearDown(playback.dispose);
    final harness = await _pumpCardHarness(
      tester,
      store: store,
      playback: playback.source,
    );
    final first = harness.platformViews.last;
    await first.boot();
    await first.ready(modelId: 'm1');
    await _settle(tester);
    expect(find.text('模型一'), findsOneWidget);

    // The World page enables another model while read-aloud is audible.
    store.addModel('m2', displayName: '模型二', active: true);
    playback.setPlaying(true);
    await harness.repump(revision: 1);

    // Nothing new was served/loaded and the old model stays on screen.
    expect(harness.platformViews.views, hasLength(1));
    expect(find.text('模型一'), findsOneWidget);
    expect(find.text('模型二'), findsNothing);

    playback.setPlaying(false);
    await _settle(tester);

    // The swap now runs at the quiet point and the new model becomes current.
    expect(
      first.calls
          .where((call) => call.method == 'serve')
          .map((call) => call.arguments),
      contains(equals({'directory': store.modelDirectory('m2')})),
    );
    expect(find.text('模型二'), findsOneWidget);
  });

  testWidgets('FR-39: the Live2D ↔ VRM mode switch waits for quiet',
      (tester) async {
    final store = FakeLive2DFileStore()
      ..addModel('m1', displayName: '模型一', active: true);
    final playback = _FakePlayback();
    addTearDown(playback.dispose);
    final controller = AvatarModeController();
    final harness = await _pumpCardHarness(
      tester,
      store: store,
      controller: controller,
      playback: playback.source,
    );
    final first = harness.platformViews.last;
    await first.boot();
    await first.ready(modelId: 'm1');
    await _settle(tester);
    expect(find.byType(AndroidView), findsOneWidget);

    playback.setPlaying(true);
    await controller.setMode(AvatarMode.vrm);
    await _settle(tester);

    // Still the old Live2D body (and its model name) while audio plays.
    expect(find.byType(AndroidView), findsOneWidget);
    expect(find.text('模型一'), findsOneWidget);
    expect(find.text('VRM 形象'), findsNothing);

    playback.setPlaying(false);
    await _settle(tester);

    // Quiet again: the requested VRM track is now the visible one. It is
    // collapsed by default because this test's VRM store throws (no enabled
    // VRM), so assert the header and that the Live2D view is gone.
    expect(find.text('VRM 形象'), findsOneWidget);
    expect(find.byType(AndroidView), findsNothing);

    // Expanding mounts the VRM body requested by the mode switch.
    await tester.tap(find.byKey(_toggle));
    await _settle(tester);
    expect(find.byKey(const Key('avatar-vrm-stage')), findsOneWidget);
  });

  testWidgets('without a playback source the model change is immediate (#310)',
      (tester) async {
    final store = FakeLive2DFileStore()
      ..addModel('m1', displayName: '模型一', active: true);
    final harness = await _pumpCardHarness(tester, store: store);
    final first = harness.platformViews.last;
    await first.boot();
    await first.ready(modelId: 'm1');
    await _settle(tester);

    store.addModel('m2', displayName: '模型二', active: true);
    await harness.repump(revision: 1);

    // No playback source: keep the pre-FR-39 first-frame replacement path.
    expect(
      first.calls
          .where((call) => call.method == 'serve')
          .map((call) => call.arguments),
      contains(equals({'directory': store.modelDirectory('m2')})),
    );
  });
}
