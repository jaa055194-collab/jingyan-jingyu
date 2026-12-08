import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'capture_common.dart';
import 'capture_scenarios.dart';

/// Run with --update-goldens. The same driver is copied into baseline-latest;
/// only capture_scenarios.dart differs between the two worktrees. PNGs land in
/// this directory, named by CAPTURE_STAGE.
const _stage = String.fromEnvironment('CAPTURE_STAGE', defaultValue: 'after');
const _cjk = String.fromEnvironment('CAPTURE_CJK_FONT');
const _icons = String.fromEnvironment('CAPTURE_ICON_FONT');

void main() {
  setUpAll(() => loadUnifyChatCaptureFonts(cjkPath: _cjk, iconPath: _icons));

  testWidgets('unify chat UI evidence capture', (tester) async {
    expect(_stage, anyOf('before', 'after'));
    useUnifyChatCaptureViewport(tester);
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    try {
      await runUnifyChatCaptureScenarios(
        tester,
        stage: _stage,
        capture: (name) async {
          await expectLater(
            find.byKey(unifyChatCaptureKey),
            matchesGoldenFile('$name-390x844-light.png'),
          );
        },
      );
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
    }
  });
}
