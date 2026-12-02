// After-only evidence for the new v3 surfaces (ticket
// ui-v3-refactor-296fcca8be1f): the new AI page and the new personal page.
// These screens do not exist on the pre-refactor baseline, so this harness
// only runs on the v3 branch. See README.md for the Before counterparts.
//
// Renders the real production widgets with a fake model at device pixel
// ratio 1 to 390x844 and 1280x960, light and dark. Nothing runs unless
// CAPTURE_OUT is set.

import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/features/ai_hub/ai_hub_screen.dart';
import 'package:client_flutter/features/profile/profile_screen.dart';

import '../../test/ui_test.dart' show TestShellModel;

const _imageKey = Key('ui-v3-new-pages-capture');

const List<ShellOwnedAi> _ownedAis = [
  ShellOwnedAi(accountId: 'ai-xiaojing', displayName: '小鲸', disabled: false),
  ShellOwnedAi(accountId: 'ai-yu', displayName: '阿屿', disabled: false),
];

final Object _epoch = Object();

class _NewPageModel extends TestShellModel {
  _NewPageModel() {
    connectedAccountId = 'account-a';
    online = true;
    aiConsentGranted = true;
  }

  @override
  List<ShellOwnedAi> get ownAiAccounts => _ownedAis;

  @override
  bool get ownAiLoaded => true;

  @override
  Object? get ownAiDirectContext => _epoch;

  @override
  ShellOwnAiDirectState ownAiDirectState(String aiAccountId) =>
      const ShellOwnAiDirectState(
        phase: ShellOwnAiDirectPhase.ready,
        profileId: 'profile-xiaojing',
        revision: 2,
        enabled: true,
        conversationId: 'xiaojing',
      );

  @override
  String get profileDisplayName => 'account-a';

  @override
  String get profileSignature => '今晚也在。';

  @override
  String get profileAvatarStyle => 'letter';

  @override
  Future<void> loadOwnAi() async {}
}

void main() {
  final env = Platform.environment;
  final out = (env['CAPTURE_OUT'] ?? '').trim();
  if (out.isEmpty) {
    test('capture is off (set CAPTURE_OUT)', () {}, skip: true);
    return;
  }
  final scenarios = <String, Widget Function()>{
    'ai-tab': () => AiHubScreen(model: _NewPageModel()),
    'profile': () => ProfileScreen(model: _NewPageModel()),
  };
  for (final entry in scenarios.entries) {
    for (final (label, size) in <(String, Size)>[
      ('390x844', const Size(390, 844)),
      ('1280x960', const Size(1280, 960)),
    ]) {
      for (final theme in <String>['light', 'dark']) {
        testWidgets('capture ${entry.key} $label $theme', (tester) async {
          tester.view.physicalSize = size;
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.reset);
          await _loadBaseFonts(tester);
          final mode = theme == 'dark' ? ThemeMode.dark : ThemeMode.light;
          await tester.pumpWidget(
            RepaintBoundary(
              key: _imageKey,
              child: MaterialApp(
                debugShowCheckedModeBanner: false,
                theme: buildAppTheme(Brightness.light),
                darkTheme: buildAppTheme(Brightness.dark),
                themeMode: mode,
                home: entry.value(),
              ),
            ),
          );
          for (var i = 0; i < 20; i++) {
            await tester.pump(const Duration(milliseconds: 100));
          }
          final boundary = tester.renderObject<RenderRepaintBoundary>(
            find.byKey(_imageKey),
          );
          final png = await tester.runAsync(() async {
            final image = await boundary.toImage();
            try {
              return await image.toByteData(format: ui.ImageByteFormat.png);
            } finally {
              image.dispose();
            }
          });
          final name = '${entry.key}-$label-$theme.png';
          final file = File(
            '$out${Platform.pathSeparator}$name',
          )..parent.createSync(recursive: true);
          file.writeAsBytesSync(png!.buffer.asUint8List());
          debugPrint('CAPTURE_PNG $name');
          await tester.pumpWidget(const SizedBox.shrink());
        });
      }
    }
  }
}

final Set<String> _families = {};
ByteData? _cjk;
bool _baseLoaded = false;

Future<void> _loadBaseFonts(WidgetTester tester) async {
  if (_baseLoaded) return;
  _baseLoaded = true;
  final manifest = json.decode(
    await rootBundle.loadString('FontManifest.json'),
  ) as List<dynamic>;
  for (final entry in manifest.cast<Map<String, dynamic>>()) {
    final family = entry['family'] as String;
    if (family == 'Roboto') continue;
    final fonts = (entry['fonts'] as List<dynamic>)
        .cast<Map<String, dynamic>>();
    final loader = FontLoader(family);
    for (final font in fonts) {
      loader.addFont(rootBundle.load(font['asset'] as String));
    }
    await loader.load();
    _families.add(family);
  }
  final dir = '${Platform.environment['WINDIR'] ?? 'C:/Windows'}/Fonts';
  final file = File('$dir/msyh.ttc');
  if (file.existsSync()) {
    _cjk = ByteData.sublistView(file.readAsBytesSync());
  }
  for (final family in <String>['Ahem', 'Roboto', 'FlutterTest']) {
    if (!_families.add(family) || _cjk == null) continue;
    await (FontLoader(family)..addFont(Future.value(_cjk))).load();
  }
}
