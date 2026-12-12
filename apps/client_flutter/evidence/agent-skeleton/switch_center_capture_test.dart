import 'dart:io';
import 'dart:ui' as ui;

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/agent/agent_api_client.dart';
import 'package:client_flutter/features/agent/agent_policy.dart';
import 'package:client_flutter/features/agent/agent_switch_center_screen.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// Real-widget capture of the new per-AI switch center. The baseline has no
/// such route; the before/after Settings pair proves that the entry is gated.
const _mode = String.fromEnvironment('CAPTURE_MODE');
const _directory = String.fromEnvironment('CAPTURE_DIR');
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
  return base.copyWith(
    textTheme: base.textTheme.apply(fontFamily: 'CaptureCJK'),
  );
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

Future<void> _capture(
  WidgetTester tester,
  GlobalKey boundary,
  String name,
) async {
  await _settle(tester);
  final render =
      boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  final png = await tester.runAsync(() async {
    final image = await render.toImage();
    try {
      expect((image.width, image.height), (390.0, 844.0));
      return await image.toByteData(format: ui.ImageByteFormat.png);
    } finally {
      image.dispose();
    }
  });
  final file = File('$_directory/$_mode/$name');
  await tester.runAsync(() async {
    file.parent.createSync(recursive: true);
    file.writeAsBytesSync(
      png!.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes),
    );
  });
  debugPrint('capture $_mode/$name bytes=${png!.lengthInBytes}');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  if (_mode.isEmpty ||
      _directory.isEmpty ||
      _cjk.isEmpty ||
      _icons.isEmpty ||
      !File(_cjk).existsSync() ||
      !File(_icons).existsSync()) {
    test(
      'evidence capture requires its dart-defines',
      () {},
      skip: 'evidence capture only; run with CAPTURE_* dart-defines',
    );
    return;
  }

  setUpAll(_loadFonts);

  testWidgets('captures default-off and enabled switch-center surfaces', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    GlobalKey? activeBoundary;
    Future<void> show(AgentPolicy policy) async {
      final boundary = GlobalKey();
      activeBoundary = boundary;
      final api = _CapturePolicyApi(
        AgentPolicySnapshot(aiId: 'ai-1', revision: 1, policy: policy),
      );
      await tester.pumpWidget(
        RepaintBoundary(
          key: boundary,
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
      return _capture(
        tester,
        boundary,
        'switch-center-${policy.masterEnabled ? 'on' : 'off'}.png',
      );
    }

    await show(AgentPolicy.initial());
    await show(
      AgentPolicy.initial().copyWith(
        masterEnabled: true,
        privateChatEnabled: true,
      ),
    );

    // Same enabled policy and theme, scrolled to the per-tool grant controls.
    await tester.scrollUntilVisible(
      find.byKey(const Key('agent-grant-bash')),
      240,
      scrollable: find.byType(Scrollable).first,
    );
    await _capture(tester, activeBoundary!, 'switch-center-budgets.png');
    expect(tester.takeException(), isNull);
  });
}
