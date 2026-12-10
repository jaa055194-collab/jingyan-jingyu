import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/features/world/vrm_avatar_stage.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:material_ui/material_ui.dart';

const MethodCodec _codec = StandardMethodCodec();

Uint8List _bytes() => Uint8List.fromList(List<int>.filled(64, 7));

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 6; i++) {
    await tester.pump();
  }
}

/// Sends a platform message the native view would send on `jingyu/vrm_view/1`.
Future<void> _sendPageEvent(WidgetTester tester, Map<String, Object?> event) {
  return tester.binding.defaultBinaryMessenger.handlePlatformMessage(
    'jingyu/vrm_view/1',
    _codec.encodeMethodCall(MethodCall('message', jsonEncode(event))),
    (_) {},
  );
}

void main() {
  late Directory temp;
  late VrmFileStore store;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('vrm-stage-test-');
    store = await VrmFileStore.open('${temp.path}${Platform.pathSeparator}store');
  });

  tearDown(() async {
    try {
      await temp.delete(recursive: true);
    } on FileSystemException {
      // Best effort on Windows.
    }
  });

  Widget stage({
    required Future<VrmFileStore> Function() openStore,
    Duration firstFrameTimeout = const Duration(milliseconds: 80),
    VoidCallback? onOpenWorld,
  }) => MaterialApp(
    home: Scaffold(
      body: SizedBox(
        width: 320,
        height: 220,
        child: VrmAvatarStage(
          openStore: openStore,
          firstFrameTimeout: firstFrameTimeout,
          onOpenWorld: onOpenWorld,
          viewBuilder: (path, onCreated) => _FakeView(
            path: path,
            onCreated: () => onCreated?.call(1),
          ),
        ),
      ),
    ),
  );

  testWidgets('shows the bundled default when no model is enabled', (tester) async {
    await tester.pumpWidget(stage(openStore: () async => store));
    await _settle(tester);
    expect(find.byType(_FakeView), findsOneWidget);
    expect(tester.widget<_FakeView>(find.byType(_FakeView)).path, isNull);
  });

  testWidgets('serves the enabled model path', (tester) async {
    // Real file IO must run outside the widget-test fake-async zone.
    await tester.runAsync(() async {
      await store.importModel(
        modelId: 'a' * 40,
        displayName: 'avatar',
        bytes: _bytes(),
      );
      await store.setActive('a' * 40);
    });

    await tester.pumpWidget(stage(openStore: () async => store));
    await _settle(tester);
    expect(
      tester.widget<_FakeView>(find.byType(_FakeView)).path,
      store.modelFile('a' * 40),
    );
  });

  testWidgets('the first frame ends the loading cover', (tester) async {
    await tester.pumpWidget(stage(openStore: () async => store));
    await _settle(tester);
    expect(find.text('正在加载 VRM 形象…'), findsOneWidget);

    await _sendPageEvent(tester, {'event': 'ready'});
    await _settle(tester);
    expect(find.text('正在加载 VRM 形象…'), findsNothing);
  });

  testWidgets('a viewer error falls back to the default and offers retry', (
    tester,
  ) async {
    var openedWorld = 0;
    await tester.pumpWidget(
      stage(openStore: () async => store, onOpenWorld: () => openedWorld++),
    );
    await _settle(tester);

    await _sendPageEvent(tester, {
      'event': 'error',
      'code': 'load_failed',
      'message': 'not a VRM',
    });
    await _settle(tester);
    expect(find.byKey(const Key('vrm-stage-error')), findsOneWidget);
    expect(tester.widget<_FakeView>(find.byType(_FakeView)).path, isNull);

    await tester.tap(find.byKey(const Key('vrm-stage-open-world')));
    expect(openedWorld, 1);
  });

  testWidgets('a timeout falls back to the default', (tester) async {
    await tester.pumpWidget(
      stage(
        openStore: () async => store,
        firstFrameTimeout: const Duration(milliseconds: 10),
      ),
    );
    await _settle(tester);
    await tester.pump(const Duration(milliseconds: 50));
    await _settle(tester);
    expect(find.byKey(const Key('vrm-stage-error')), findsOneWidget);
  });

  testWidgets('an unreadable store still shows the default', (tester) async {
    await tester.pumpWidget(
      stage(openStore: () async => throw const FormatException('broken')),
    );
    await _settle(tester);
    expect(find.byKey(const Key('vrm-stage-error')), findsOneWidget);
    expect(tester.widget<_FakeView>(find.byType(_FakeView)).path, isNull);
  });
}

class _FakeView extends StatefulWidget {
  const _FakeView({required this.path, required this.onCreated});

  final String? path;
  final VoidCallback onCreated;

  @override
  State<_FakeView> createState() => _FakeViewState();
}

class _FakeViewState extends State<_FakeView> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) widget.onCreated();
    });
  }

  @override
  Widget build(BuildContext context) => const SizedBox.expand();
}
