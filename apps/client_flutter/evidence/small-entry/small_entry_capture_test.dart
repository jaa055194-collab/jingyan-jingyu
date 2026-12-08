// Small entry (decision 7) real Flutter Before/After evidence.
//
// The same driver is copied into the detached a286c53 baseline and this
// worktree. It only uses public client APIs present at that baseline:
//
//   flutter pub get --offline
//   flutter test --no-pub --reporter expanded --update-goldens `
//     evidence/small-entry/small_entry_capture_test.dart `
//     --dart-define=CAPTURE_STAGE=before|after `
//     --dart-define=CAPTURE_DIR=<absolute evidence/small-entry directory> `
//     --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf `
//     --dart-define=CAPTURE_ICON_FONT=<Flutter SDK>\bin\cache\artifacts\material_fonts\MaterialIcons-Regular.otf
//
// The status page is reached through the production Settings route, so the
// baseline shows its existing read-only surface and this worktree uses the new
// authorization callbacks without the driver importing any post-baseline API.
// Captures are real Flutter renders under a RepaintBoundary (overlays included),
// 390x844 logical pixels at DPR 1 in light mode. No committed golden files are
// updated; PNGs are written directly to CAPTURE_DIR.
import 'dart:io';
import 'dart:ui' as ui;

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/app/runtime.dart';
import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/features/onboarding/onboarding_screen.dart';
import 'package:client_flutter/features/settings/settings_screen.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../../test/ui_test.dart' show TestShellModel;

const _captureSize = Size(390, 844);
const _stage = String.fromEnvironment('CAPTURE_STAGE');
const _captureDirectory = String.fromEnvironment('CAPTURE_DIR');
const _cjkFont = String.fromEnvironment('CAPTURE_CJK_FONT');
const _iconFont = String.fromEnvironment('CAPTURE_ICON_FONT');

/// Production theme plus deterministic CJK font binding. headless flutter_test
/// otherwise renders some fontFamily-null controls (notably chips) as squares;
/// the real device receives its system font fallback. No colors or layout change.
ThemeData _captureTheme() {
  final base = buildAppTheme(Brightness.light);
  final text = base.textTheme.apply(fontFamily: 'Roboto');
  final buttonStyle = base.filledButtonTheme.style;
  return base.copyWith(
    textTheme: text,
    primaryTextTheme: base.primaryTextTheme.apply(fontFamily: 'Roboto'),
    chipTheme: base.chipTheme.copyWith(
      labelStyle: base.chipTheme.labelStyle?.copyWith(fontFamily: 'Roboto'),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: buttonStyle == null
          ? ButtonStyle(textStyle: WidgetStatePropertyAll(text.labelLarge))
          : buttonStyle.copyWith(
              textStyle: WidgetStatePropertyAll(text.labelLarge),
            ),
    ),
  );
}

Future<void> _loadCaptureFonts() async {
  expect(_cjkFont, isNotEmpty, reason: 'CAPTURE_CJK_FONT missing');
  expect(_iconFont, isNotEmpty, reason: 'CAPTURE_ICON_FONT missing');
  for (final (family, path) in <(String, String)>[
    ('Roboto', _cjkFont),
    ('Ahem', _cjkFont),
    ('FlutterTest', _cjkFont),
    ('MaterialIcons', _iconFont),
  ]) {
    final bytes = File(path).readAsBytesSync();
    await (FontLoader(
      family,
    )..addFont(Future.value(ByteData.sublistView(bytes)))).load();
  }
}

void _useCaptureViewport(WidgetTester tester) {
  tester.view.physicalSize = _captureSize;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

Future<void> _capturePng(
  WidgetTester tester,
  GlobalKey boundary,
  String name,
) async {
  expect(tester.takeException(), isNull, reason: 'before $name');
  final render =
      boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  final png = await tester.runAsync(() async {
    final image = await render.toImage();
    try {
      expect((image.width, image.height), (390, 844));
      final data = await image.toByteData(format: ui.ImageByteFormat.png);
      expect(data, isNotNull);
      return data!;
    } finally {
      image.dispose();
    }
  });
  final directory = Directory(_captureDirectory)..createSync(recursive: true);
  final file = File('${directory.path}/$name');
  file.writeAsBytesSync(
    png!.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes),
  );
  expect(file.lengthSync(), greaterThan(5000), reason: '$name looks empty');
  // ignore: avoid_print
  print('CAPTURE_PNG ${file.path} ${file.lengthSync()} bytes');
}

Future<void> _enterField(WidgetTester tester, String key, String value) async {
  final field = find.byKey(Key(key));
  expect(field, findsOneWidget);
  await tester.ensureVisible(field);
  await tester.enterText(field, value);
  await tester.pumpAndSettle();
}

Future<void> _openCreativeFromSettings(WidgetTester tester) async {
  final entry = find.byKey(const Key('open-creative-reports'));
  await tester.scrollUntilVisible(entry, 240);
  await tester.pumpAndSettle();
  await tester.tap(entry);
  await tester.pumpAndSettle();
}

class _LoginFailureModel extends TestShellModel {
  _LoginFailureModel() {
    onboarded = false;
    themeMode = ThemeMode.light;
  }

  @override
  Future<void> connectHost(
    String address,
    String invite, {
    String displayName = '',
    String password = '',
    String deviceName = '',
    String accountId = '',
    bool allowInsecureHttp = false,
  }) async {
    error = '账号或密码错误';
    notifyListeners();
  }
}

/// In-memory HostConnection double. The real production request plumbing is
/// replaced only at the transport boundary; creative parsing, state handling
/// and UI remain the production implementations.
class _CannedConnection extends HostConnection {
  _CannedConnection({
    required this.initialScopes,
    required this.initialRadio,
    this.conflictReadback = false,
  }) : super(Uri.parse('http://canned.invalid'), 'fixture');

  final List<Object?> initialScopes;
  final bool initialRadio;
  final bool conflictReadback;
  List<Object?>? _lastScopes;
  bool? _lastRadio;

  @override
  Future<Map<String, Object?>> request(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
    bool allowEmptySuccess = false,
  }) async {
    if (method == 'GET' && path == '/api/v1/creative/reports') {
      return {'reports': <Object?>[]};
    }
    if (method == 'GET' && path == '/api/v1/creative/radio') {
      return {'episodes': <Object?>[]};
    }
    if (method == 'GET' && path == '/api/v1/creative/authorizations') {
      return {
        'authorizations': [
          {
            'aiId': 'ai-profile',
            'displayName': '小鲸',
            'scopes': initialScopes,
            'radioEnabled': initialRadio,
          },
        ],
      };
    }
    if (method == 'GET' &&
        path == '/api/v1/creative/authorizations/ai-profile') {
      if (conflictReadback) {
        return {
          'aiId': 'ai-profile',
          'scopes': <Object?>[],
          'radioEnabled': false,
        };
      }
      return {
        'aiId': 'ai-profile',
        'scopes': _lastScopes ?? initialScopes,
        'radioEnabled': _lastRadio ?? initialRadio,
      };
    }
    if (method == 'PUT' &&
        path == '/api/v1/creative/authorizations/ai-profile') {
      final scopes = (body?['scopes'] as List?)?.cast<Object?>() ?? const [];
      final radio = body?['radioEnabled'] as bool? ?? false;
      _lastScopes = scopes;
      _lastRadio = radio;
      return {'aiId': 'ai-profile', 'scopes': scopes, 'radioEnabled': radio};
    }
    throw StateError('Unexpected $method $path');
  }
}

/// Minimal runtime double exposing the live session and an explicit connection;
/// the production settings route remains responsible for opening CreativeScreen.
class _ConnectedShell extends ClientRuntime {
  _ConnectedShell(HostConnection live) {
    connection = live;
  }

  @override
  bool get ready => true;
  @override
  bool get busy => false;
  @override
  bool get onboarded => true;
  @override
  bool get chatEntered => true;
  @override
  bool locked = false;
  @override
  bool get online => true;
  @override
  String? get error => null;
  @override
  String? connectedAccountId = 'fixture-owner';
  @override
  Object? ownAiSessionContext = Object();
  @override
  String? get selectedConversationId => null;
  @override
  List<ShellConversation> get conversations => const [];
  @override
  List<ShellMessage> get messages => const [];
  @override
  int get queuedCount => 0;
  @override
  String get draft => '';
  @override
  bool get aiConsentGranted => false;
  @override
  bool get appLockEnabled => false;
  @override
  bool get hideNotificationBody => false;
  @override
  bool get autoStart => false;
  @override
  ThemeMode get themeMode => ThemeMode.light;
  @override
  double get fontScale => 1;
  @override
  String? get roomPreview => null;
  @override
  bool get canAddMembersToSelectedGroup => false;
  @override
  bool get canMentionAi => false;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(_loadCaptureFonts);

  testWidgets('small entry login failure recovery guidance', (tester) async {
    _useCaptureViewport(tester);
    final boundary = GlobalKey();
    final model = _LoginFailureModel();
    try {
      await tester.pumpWidget(
        RepaintBoundary(
          key: boundary,
          child: MaterialApp(
            debugShowCheckedModeBanner: false,
            theme: _captureTheme(),
            home: OnboardingScreen(model: model),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await _enterField(tester, 'host-address', 'https://host.example');
      await tester.ensureVisible(find.text('已有账户'));
      await tester.tap(find.text('已有账户'));
      await tester.pumpAndSettle();
      await _enterField(tester, 'host-account-id', 'account-fixture');
      await _enterField(tester, 'host-device-name', '验收设备');
      await _enterField(tester, 'host-password', 'wrong-password');
      await tester.ensureVisible(find.text('连接宿主'));
      await tester.tap(find.text('连接宿主'));
      await tester.pumpAndSettle();

      expect(find.text('账号或密码错误'), findsOneWidget);
      final guidance = find.byKey(const Key('login-password-reset-guidance'));
      if (_stage == 'after') {
        expect(guidance, findsOneWidget);
        await tester.ensureVisible(guidance);
      } else {
        expect(guidance, findsNothing);
        await tester.ensureVisible(find.text('账号或密码错误'));
      }
      await tester.pumpAndSettle();
      await _capturePng(
        tester,
        boundary,
        'small-entry-login-failure-$_stage-390x844-light.png',
      );
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
    }
  });

  testWidgets('small entry report authorization entry', (tester) async {
    _useCaptureViewport(tester);
    final connection = _CannedConnection(
      initialScopes: const ['privateChat', 'moments'],
      initialRadio: true,
    );
    addTearDown(connection.close);
    final boundary = GlobalKey();
    try {
      await tester.pumpWidget(
        RepaintBoundary(
          key: boundary,
          child: MaterialApp(
            debugShowCheckedModeBanner: false,
            theme: _captureTheme(),
            home: Scaffold(
              body: SettingsScreen(
                model: _ConnectedShell(connection),
                onBack: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await _openCreativeFromSettings(tester);
      expect(find.text('关系周报与电台'), findsWidgets);
      if (_stage == 'after') {
        expect(find.text('周报统计授权'), findsOneWidget);
        expect(find.text('小鲸'), findsOneWidget);
        expect(find.text('宿主当前：已授权私聊、朋友圈 · 电台已授权'), findsOneWidget);
        await tester.ensureVisible(find.text('周报统计授权'));
        await tester.pumpAndSettle();
      } else {
        expect(find.text('周报统计授权'), findsNothing);
        expect(find.text('暂无周报或年报。'), findsOneWidget);
      }
      await _capturePng(
        tester,
        boundary,
        'small-entry-report-authorization-$_stage-390x844-light.png',
      );
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
    }
  });

  testWidgets('small entry authorization conflict after only', (tester) async {
    if (_stage != 'after') return;
    _useCaptureViewport(tester);
    final connection = _CannedConnection(
      initialScopes: const [],
      initialRadio: false,
      conflictReadback: true,
    );
    addTearDown(connection.close);
    final boundary = GlobalKey();
    try {
      await tester.pumpWidget(
        RepaintBoundary(
          key: boundary,
          child: MaterialApp(
            debugShowCheckedModeBanner: false,
            theme: _captureTheme(),
            home: Scaffold(
              body: SettingsScreen(
                model: _ConnectedShell(connection),
                onBack: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await _openCreativeFromSettings(tester);
      final scope = find.byKey(
        const Key('creative-auth-scope-privateChat-ai-profile'),
      );
      await tester.ensureVisible(scope);
      await tester.tap(scope);
      await tester.pumpAndSettle();
      final save = find.byKey(const Key('creative-auth-save-ai-profile'));
      await tester.ensureVisible(save);
      await tester.tap(save);
      await tester.pumpAndSettle();
      final warning = find.text('宿主已保存的授权与提交不一致，已显示当前实际状态。');
      expect(warning, findsOneWidget);
      await tester.ensureVisible(warning);
      await tester.pumpAndSettle();
      await _capturePng(
        tester,
        boundary,
        'small-entry-authorization-conflict-after-390x844-light.png',
      );
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
    }
  });
}
