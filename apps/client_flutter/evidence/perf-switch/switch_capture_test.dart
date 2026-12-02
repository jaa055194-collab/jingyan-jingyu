// 运行方式（apps/client_flutter 下，CAPTURE_DIR 指向本目录绝对路径；
// CAPTURE_PHASE 为 before 或 after 的目录名）：
//
// flutter test --no-pub evidence/perf-switch/switch_capture_test.dart `
//   --dart-define="CAPTURE_DIR=<evidence/perf-switch/before 或 after 的绝对路径>" `
//   --dart-define="CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf" `
//   --dart-define="CAPTURE_ICON_FONT=<Flutter SDK>\bin\cache\artifacts\material_fonts\MaterialIcons-Regular.otf"
import 'package:flutter_test/flutter_test.dart';

import 'switch_capture_common.dart';

const _directory = String.fromEnvironment('CAPTURE_DIR');
const _cjkFont = String.fromEnvironment('CAPTURE_CJK_FONT');
const _iconFont = String.fromEnvironment('CAPTURE_ICON_FONT');

void main() {
  testWidgets('capture font-size and background switch evidence', (
    tester,
  ) async {
    expect(_directory, isNotEmpty, reason: 'CAPTURE_DIR is required');
    expect(_cjkFont, isNotEmpty, reason: 'CAPTURE_CJK_FONT is required');
    expect(_iconFont, isNotEmpty, reason: 'CAPTURE_ICON_FONT is required');

    useCaptureViewport(tester);
    await loadCaptureFonts(cjkPath: _cjkFont, iconPath: _iconFont);
    await captureSwitchScenarios(tester, _directory);
  });
}
