import 'dart:io';

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/agent/agent_api_client.dart';
import 'package:client_flutter/features/agent/agent_policy.dart';
import 'package:client_flutter/features/agent/agent_switch_center_screen.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// Baseline-safe harness for the P4-c2 Agent usage & cost panel.
///
/// It imports only APIs that exist on the baseline revision, so the Before
/// image can be captured before any production edit:
///
///   flutter test --no-pub --update-goldens \
///     evidence/agent-cost-panel/baseline_switch_center_capture_test.dart \
///     --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf \
///     --dart-define=CAPTURE_ICON_FONT=build/unit_test_assets/fonts/MaterialIcons-Regular.otf
///
/// The Before golden is the unchanged switch center: no usage entry exists on
/// the baseline. Do not regenerate it after the panel entry is added.
const _cjk = String.fromEnvironment('CAPTURE_CJK_FONT');
const _icons = String.fromEnvironment('CAPTURE_ICON_FONT');

final class _CapturePolicyApi implements AgentPolicyApi {
  _CapturePolicyApi(this.snapshot);
  AgentPolicySnapshot snapshot;

  @override
  Future<AgentPolicySnapshot> getPolicy(String aiId) async => snapshot;

  @override
  Future<AgentPolicySnapshot> putPolicy(String aiId, AgentPolicy policy) async {
    snapshot = AgentPolicySnapshot(
      aiId: aiId,
      revision: snapshot.revision + 1,
      policy: policy,
    );
    return snapshot;
  }
}

Future<void> _loadFonts() async {
  final cjkBytes = await File(_cjk).readAsBytes();
  final iconBytes = await File(_icons).readAsBytes();
  for (final family in ['Ahem', 'Roboto', 'CaptureCJK']) {
    await (FontLoader(
      family,
    )..addFont(Future.value(ByteData.sublistView(cjkBytes)))).load();
  }
  await (FontLoader(
    'MaterialIcons',
  )..addFont(Future.value(ByteData.sublistView(iconBytes)))).load();
}

ThemeData _theme() {
  final base = buildAppTheme(Brightness.light);
  return base.copyWith(textTheme: base.textTheme.apply(fontFamily: 'CaptureCJK'));
}

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 8; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 40)),
    );
    await tester.pump(const Duration(milliseconds: 40));
  }
  for (var i = 0; i < 12; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  if (_cjk.isEmpty || _icons.isEmpty || !File(_cjk).existsSync()) {
    test(
      'evidence capture requires its dart-defines',
      () {},
      skip: 'evidence capture only; run with CAPTURE_* dart-defines',
    );
    return;
  }

  setUpAll(_loadFonts);

  testWidgets('before: switch center without the usage entry 390x844 light', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final api = _CapturePolicyApi(
      AgentPolicySnapshot(
        aiId: 'ai-1',
        revision: 1,
        policy: AgentPolicy.initial(),
      ),
    );
    await tester.pumpWidget(
      RepaintBoundary(
        key: const Key('agent-cost-panel-baseline'),
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: _theme(),
          home: AgentSwitchCenterScreen(
            api: api,
            profiles: const [AgentAiOption(id: 'ai-1', label: '小鲸')],
          ),
        ),
      ),
    );
    await _settle(tester);
    await expectLater(
      find.byKey(const Key('agent-cost-panel-baseline')),
      matchesGoldenFile('../agent-cost-panel/before/switch-center.png'),
    );
    expect(tester.takeException(), isNull);
  });
}
