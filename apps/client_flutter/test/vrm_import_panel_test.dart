import 'dart:convert';
import 'dart:typed_data';

import 'package:client_flutter/features/world/vrm_import.dart';
import 'package:client_flutter/features/world/vrm_import_panel.dart';
import 'package:flutter/foundation.dart'
    show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:material_ui/material_ui.dart';

import 'vrm_fake_store.dart';

Uint8List validVrm() {
  final json = jsonEncode({
    'asset': {'version': '2.0'},
    'extensions': {
      'VRMC_vrm': {
        'specVersion': '1.0',
        'meta': {'name': 'Test avatar'},
        'humanoid': {
          'humanBones': {
            'hips': {'node': 0},
            'head': {'node': 1},
          },
        },
      },
    },
  });
  final jsonBytes = utf8.encode(json);
  final padding = (4 - jsonBytes.length % 4) % 4;
  final chunk = <int>[...jsonBytes, ...List<int>.filled(padding, 0x20)];
  final out = <int>[0x67, 0x6c, 0x54, 0x46];
  void u32(int value) => out.addAll([
    value & 0xff,
    (value >> 8) & 0xff,
    (value >> 16) & 0xff,
    (value >> 24) & 0xff,
  ]);

  u32(2);
  u32(12 + 8 + chunk.length);
  u32(chunk.length);
  out.addAll([0x4a, 0x53, 0x4f, 0x4e]);
  out.addAll(chunk);
  return Uint8List.fromList(out);
}

void main() {
  late FakeVrmFileStore store;

  setUp(() {
    store = FakeVrmFileStore();
  });

  /// The import shows an indeterminate progress indicator while it works, so
  /// `pumpAndSettle` would never settle; a few timed frames are enough.
  Future<void> pump(WidgetTester tester) async {
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pump(const Duration(milliseconds: 350));
  }

  VrmImportCandidate candidate() {
    final bytes = validVrm();
    return VrmImportCandidate(
      bytes: bytes,
      displayName: 'avatar',
      validation: validateVrmPackage(bytes),
    );
  }

  Widget app({
    List<String>? references,
    bool enabled = true,
  }) => MaterialApp(
    home: Scaffold(
      body: VrmImportPanel(
        enabled: enabled,
        openStore: () async => store,
        openFile: () async => candidate(),
        onAvatarReference: (kind, modelId) async {
          references?.add('$kind:$modelId');
        },
      ),
    ),
  );

  testWidgets('import requires the usage acknowledgement', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    await tester.pumpWidget(app());
    await pump(tester);
    expect(find.byKey(const Key('vrm-kept-empty')), findsOneWidget);

    await tester.tap(find.byKey(const Key('vrm-import')));
    await pump(tester);
    expect(find.byKey(const Key('vrm-usage-dialog')), findsOneWidget);

    // The continue action stays disabled until the box is ticked.
    final before = tester.widget<FilledButton>(
      find.byKey(const Key('vrm-usage-continue')),
    );
    expect(before.onPressed, isNull);

    await tester.tap(find.byKey(const Key('vrm-usage-ack')));
    await pump(tester);
    await tester.tap(find.byKey(const Key('vrm-usage-continue')));
    await pump(tester);

    expect(store.models.length, 1);
    expect(find.byKey(const Key('vrm-import-notice')), findsOneWidget);
  });

  testWidgets('cancelling the acknowledgement stores nothing', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    await tester.pumpWidget(app());
    await pump(tester);
    await tester.tap(find.byKey(const Key('vrm-import')));
    await pump(tester);
    await tester.tap(find.byKey(const Key('vrm-usage-cancel')));
    await pump(tester);
    expect(store.models, isEmpty);
  });

  testWidgets('enabling writes the host reference and disabling clears it', (
    tester,
  ) async {
    final references = <String>[];
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    await tester.pumpWidget(app(references: references));
    await pump(tester);
    await tester.tap(find.byKey(const Key('vrm-import')));
    await pump(tester);
    await tester.tap(find.byKey(const Key('vrm-usage-ack')));
    await pump(tester);
    await tester.tap(find.byKey(const Key('vrm-usage-continue')));
    await pump(tester);

    final id = store.models.single.id;
    await tester.tap(find.byKey(Key('vrm-enable-$id')));
    await pump(tester);
    expect(store.activeModelId, id);
    expect(references, ['vrm:$id']);

    await tester.tap(find.byKey(Key('vrm-disable-$id')));
    await pump(tester);
    expect(store.activeModelId, isNull);
  });

  testWidgets('a disabled panel cannot import', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    await tester.pumpWidget(app(enabled: false));
    await pump(tester);
    final button = tester.widget<OutlinedButton>(
      find.byKey(const Key('vrm-import')),
    );
    expect(button.onPressed, isNull);
  });
}
