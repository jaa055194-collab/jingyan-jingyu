import 'dart:io';
import 'dart:ui' as ui;

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/ai_config/persona_v2_card.dart';
import 'package:client_flutter/features/model_center/model_access_screen.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/model_access_api.dart';
import 'package:client_flutter/net/persona_v2_api.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

/// Before/after evidence for the 米粒 reply/persona/model-config fix. This file
/// is evidence tooling, not a normal test: without its `--dart-define` values it
/// registers one skipped test, so an ordinary `flutter test` run stays green.
///
/// Both scenarios render the **real** widgets (`PersonaV2Card`,
/// `ModelAccessScreen`) driven by the **real** API classes (`PersonaV2Api`,
/// `ModelAccessApi`) against a scripted host connection that mirrors the host's
/// documented behavior: persona layer values may contain line breaks, and
/// registration of a disabled AI account is refused with 404.
///
/// Run with:
///   flutter test --no-pub test/mili_reply_fix_evidence_capture_test.dart \
///     --dart-define=CAPTURE_MODE=before|after \
///     --dart-define=CAPTURE_SCENARIO=persona|model-access \
///     --dart-define=CAPTURE_DIR=`<repo>/apps/client_flutter/evidence/mili-reply-fix` \
///     --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf \
///     --dart-define=CAPTURE_ICON_FONT=`<flutter>/bin/cache/artifacts/material_fonts/materialicons-regular.otf`
const _mode = String.fromEnvironment('CAPTURE_MODE');
const _directory = String.fromEnvironment('CAPTURE_DIR');
const _scenario = String.fromEnvironment('CAPTURE_SCENARIO');
const _cjk = String.fromEnvironment('CAPTURE_CJK_FONT');
const _icons = String.fromEnvironment('CAPTURE_ICON_FONT');

const _profile = 'profile-mili';

Map<String, Object?> _v2Json() => {
  'version': 2,
  'voice': {
    'samples': [
      for (var i = 0; i < 5; i++)
        {'user': '用户第 $i 句', 'ai': '她第 $i 句'},
    ],
    'habits': ['短句', '句尾偶尔带“嗯”'],
    'avoid': ['作为一个 AI'],
  },
  'life': {
    'routine': '07:30–08:30 起床',
    'hobbies': [
      {'name': '养多肉', 'unit': '株'},
    ],
    'places': ['楼下的咖啡馆'],
    'small_things': ['楼下的猫又来了'],
  },
  'proactive': {
    'closeness': 3,
    'remember_when': ['下雨天'],
  },
  'reply': {'policy': 'judge', 'force_after_skips': true},
};

/// A stored card exactly as the host returns it: legacy layer values may carry
/// ordinary line breaks (the Android persona editor is multi-line).
Map<String, Object?> _personaCard() => {
  'aiId': _profile,
  'version': 3,
  'locked': false,
  'layers': {
    'p0': {'名字': '米粒'},
    'p1': {'说话': '短句，偶尔带“嗯”'},
    'p2': {'今天': '有点累\n想早点睡'},
    'v2': _v2Json(),
  },
};

class _ScriptedHost extends HostConnection {
  _ScriptedHost() : super(Uri.parse('http://scripted.invalid'), 'scripted');

  final calls = <String>[];

  Never _notFound(String message) =>
      throw HostRequestException(Failure(FailureCode.notFound, message));

  Object? _route(String method, String path, Map<String, Object?>? body) {
    calls.add('$method $path');
    if (method == 'GET' && path == '/api/v1/ai-profiles/$_profile/persona') {
      return _personaCard();
    }
    if (method == 'GET' && path == '/api/v1/accounts/me/ai') {
      return [
        {'accountId': 'ai-mili', 'displayName': '米粒', 'disabled': false},
        {'accountId': 'ai-old', 'displayName': '旧米粒', 'disabled': true},
      ];
    }
    if (method == 'POST' && path == '/api/v1/ai-profiles/register') {
      if ((body! as Map)['accountId'] == 'ai-mili') {
        return {
          'profileId': _profile,
          'accountId': 'ai-mili',
          'ownerAccountId': 'owner-illeg',
        };
      }
      // Host AiIdentityResolver.register: disabled AI accounts are 404.
      _notFound('AI identity not found');
    }
    if (method == 'GET' && path == '/api/v1/model-providers') {
      return [
        {
          'id': 'provider-deepseek',
          'name': 'DeepSeek',
          'base_url': 'https://api.deepseek.com',
          'key_mask': '****abcd',
          'enabled': true,
          'capabilities': ['chat', 'chatFast', 'imageGen'],
          'kind': 'cloud',
        },
      ];
    }
    if (method == 'GET' && path == '/api/v1/accounts/me/model-defaults') {
      return {'defaults': <Object?>[]};
    }
    if (method == 'GET' &&
        path == '/api/v1/model-providers/provider-deepseek/catalog') {
      return {
        'models': ['deepseek-flash'],
        'features': ['stream'],
      };
    }
    if (method == 'GET' && path == '/api/v1/ai-profiles/$_profile/bindings') {
      return <Object?>[];
    }
    if (method == 'GET' &&
        path == '/api/v1/ai-profiles/$_profile/chat-fallbacks') {
      return {'fallbacks': <Object?>[]};
    }
    _notFound('No such route in the scripted host');
  }

  @override
  Future<Map<String, Object?>> request(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
    bool allowEmptySuccess = false,
  }) async {
    final result = _route(method, path, body);
    if (result is Map<String, Object?>) return result;
    throw StateError('scripted host returned a non-object for $method $path');
  }

  @override
  Future<List<Object?>> requestList(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
  }) async {
    final result = _route(method, path, body);
    if (result is List) return result;
    throw StateError('scripted host returned a non-list for $method $path');
  }
}

Future<void> _loadFonts() async {
  final cjkBytes = File(_cjk).readAsBytesSync();
  final iconBytes = File(_icons).readAsBytesSync();
  for (final family in ['Ahem', 'Roboto']) {
    await (FontLoader(family)
          ..addFont(Future.value(ByteData.sublistView(cjkBytes))))
        .load();
  }
  await (FontLoader('MaterialIcons')
        ..addFont(Future.value(ByteData.sublistView(iconBytes))))
      .load();
}

ThemeData _theme() {
  final base = buildAppTheme(Brightness.light);
  return base.copyWith(
    textTheme: base.textTheme.apply(fontFamily: 'Ahem'),
    primaryTextTheme: base.primaryTextTheme.apply(fontFamily: 'Ahem'),
  );
}

Future<void> _capture(
  WidgetTester tester,
  GlobalKey boundary,
  String name,
) async {
  final render =
      boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  final png = await tester.runAsync(() async {
    final image = await render.toImage();
    try {
      return await image.toByteData(format: ui.ImageByteFormat.png);
    } finally {
      image.dispose();
    }
  });
  final file = File('$_directory/$_mode/$name');
  file.parent.createSync(recursive: true);
  file.writeAsBytesSync(
    png!.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  if (_mode.isEmpty ||
      _directory.isEmpty ||
      _scenario.isEmpty ||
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

  if (_scenario == 'persona') {
    testWidgets('capture the persona v2 card reading a host card', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final host = _ScriptedHost();
      addTearDown(host.close);
      final api = PersonaV2Api(host);
      final boundary = GlobalKey();
      await tester.pumpWidget(
        MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: _theme(),
          home: Scaffold(
            body: RepaintBoundary(
              key: boundary,
              child: SizedBox(
                width: 390,
                height: 844,
                child: SingleChildScrollView(
                  child: PersonaV2Card(
                    aiLabel: '米粒',
                    load: () => api.loadCard(_profile),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await _capture(tester, boundary, 'persona-card.png');
      expect(tester.takeException(), isNull);
    });
  }

  if (_scenario == 'model-access') {
    testWidgets('capture the model access page for an owner with a removed AI', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final host = _ScriptedHost();
      addTearDown(host.close);
      final boundary = GlobalKey();
      await tester.pumpWidget(
        MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: _theme(),
          home: RepaintBoundary(
            key: boundary,
            child: ModelAccessScreen(api: ModelAccessApi(host)),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await _capture(tester, boundary, 'model-access.png');
      expect(tester.takeException(), isNull);
    });
  }
}
