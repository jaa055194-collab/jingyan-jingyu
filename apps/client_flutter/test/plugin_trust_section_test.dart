import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/plugins/plugin_trust_section.dart';
import 'package:client_flutter/ui/ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_plugin_runtime/plugin_trust.dart';
import 'package:material_ui/material_ui.dart';

final class _FakeTrustView implements PluginTrustView {
  _FakeTrustView({
    this.trust = PluginTrustState.empty,
    this.trustLoadError,
    this.result = const PluginTrustSaveResult(ok: true, message: '信任配置已保存到本设备'),
  });

  @override
  PluginTrustState trust;

  @override
  String? trustLoadError;

  PluginTrustSaveResult result;
  Object? errorToThrow;
  int calls = 0;
  List<List<int>>? savedKeys;
  Set<String>? savedRevoked;
  bool? savedRequireSignatures;

  @override
  Future<PluginTrustSaveResult> saveTrust({
    required List<List<int>> trustedPublicKeys,
    Set<String> revokedKeyIds = const <String>{},
    required bool requireSignatures,
  }) async {
    calls++;
    savedKeys = trustedPublicKeys;
    savedRevoked = revokedKeyIds;
    savedRequireSignatures = requireSignatures;
    final error = errorToThrow;
    if (error != null) throw error;
    return result;
  }
}

Widget _app(Widget child) => MaterialApp(
  theme: buildAppTheme(Brightness.light),
  home: Scaffold(
    body: SingleChildScrollView(
      padding: const EdgeInsets.all(JySpace.lg),
      child: child,
    ),
  ),
);

String _keyHex(int fill) => List<int>.filled(
  32,
  fill,
).map((b) => b.toRadixString(16).padLeft(2, '0')).join();

List<int> _keyBytes(String hex) => List<int>.generate(
  32,
  (index) => int.parse(hex.substring(index * 2, index * 2 + 2), radix: 16),
);

Future<void> _pumpSection(WidgetTester tester, _FakeTrustView view) async {
  await tester.pumpWidget(_app(PluginTrustSection(view: view)));
  await tester.pumpAndSettle();
}

Future<void> _openDialog(WidgetTester tester) async {
  await tester.tap(find.byKey(const Key('plugin-trust-configure')));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('空状态显示未配置、设备本地保存与不接收私钥说明', (tester) async {
    final view = _FakeTrustView();
    await _pumpSection(tester, view);

    expect(find.byKey(const Key('plugin-trust-section')), findsOneWidget);
    expect(find.textContaining('尚未配置'), findsOneWidget);
    expect(find.textContaining('本设备'), findsOneWidget);
    expect(find.textContaining('重启'), findsOneWidget);
    expect(find.textContaining('不接收私钥'), findsOneWidget);
    expect(find.byKey(const Key('plugin-trust-configure')), findsOneWidget);
    expect(find.byKey(const Key('plugin-trust-error')), findsNothing);
  });

  testWidgets('显示可信公钥数、撤销数与远程/本地签名策略', (tester) async {
    final view = _FakeTrustView(
      trust: PluginTrustState(
        trustedPublicKeys: <List<int>>[
          _keyBytes('a' * 64),
          _keyBytes('b' * 64),
        ],
        revokedKeyIds: <String>{'c' * 64},
        requireSignatures: true,
      ),
    );
    await _pumpSection(tester, view);

    expect(find.textContaining('可信公钥 2 个'), findsOneWidget);
    expect(find.textContaining('撤销 keyId 1 个'), findsOneWidget);
    expect(find.textContaining('远程市场：始终要求发布者签名'), findsOneWidget);
    expect(find.textContaining('本地导入：也要求签名'), findsOneWidget);
    expect(find.textContaining('尚未配置'), findsNothing);
  });

  testWidgets('本地未强制签名时显示可选策略说明', (tester) async {
    final view = _FakeTrustView(
      trust: PluginTrustState(
        trustedPublicKeys: <List<int>>[_keyBytes('a' * 64)],
      ),
    );
    await _pumpSection(tester, view);

    expect(find.textContaining('本地导入：允许明确未签名包'), findsOneWidget);
  });

  testWidgets('读取失败显示错误横幅并说明 .bak 恢复', (tester) async {
    final view = _FakeTrustView(trustLoadError: '信任配置字段数量不符');
    await _pumpSection(tester, view);

    expect(find.byKey(const Key('plugin-trust-error')), findsOneWidget);
    expect(find.textContaining('不可读'), findsOneWidget);
    expect(find.textContaining('trust.json.bak'), findsOneWidget);
  });

  testWidgets('点击配置打开对话框并预填当前配置', (tester) async {
    final view = _FakeTrustView(
      trust: PluginTrustState(
        trustedPublicKeys: <List<int>>[_keyBytes('a' * 64)],
        revokedKeyIds: <String>{'d' * 64},
        requireSignatures: true,
      ),
    );
    await _pumpSection(tester, view);
    await _openDialog(tester);

    expect(find.byKey(const Key('plugin-trusted-keys')), findsOneWidget);
    expect(find.byKey(const Key('plugin-revoked-keys')), findsOneWidget);
    expect(find.byKey(const Key('plugin-require-signatures')), findsOneWidget);
    expect(find.byKey(const Key('plugin-save-trust')), findsOneWidget);

    final trustedField = tester.widget<TextField>(
      find.byKey(const Key('plugin-trusted-keys')),
    );
    expect(trustedField.controller!.text, 'a' * 64);
    final revokedField = tester.widget<TextField>(
      find.byKey(const Key('plugin-revoked-keys')),
    );
    expect(revokedField.controller!.text, 'd' * 64);
    expect(
      tester
          .widget<CheckboxListTile>(
            find.byKey(const Key('plugin-require-signatures')),
          )
          .value,
      isTrue,
    );
    expect(find.textContaining('本设备'), findsWidgets);
  });

  testWidgets('非法公钥在对话框内报错且不调用保存', (tester) async {
    final view = _FakeTrustView();
    await _pumpSection(tester, view);
    await _openDialog(tester);

    await tester.enterText(find.byKey(const Key('plugin-trusted-keys')), 'abc');
    await tester.tap(find.byKey(const Key('plugin-save-trust')));
    await tester.pumpAndSettle();

    expect(view.calls, 0);
    expect(find.byKey(const Key('plugin-trust-dialog-error')), findsOneWidget);
    expect(find.textContaining('第 1 个公钥不是 64 位'), findsOneWidget);
    expect(find.byKey(const Key('plugin-save-trust')), findsOneWidget);
  });

  testWidgets('合法输入按 hex 解析、规范化大小写并回调视图', (tester) async {
    final view = _FakeTrustView();
    await _pumpSection(tester, view);
    await _openDialog(tester);

    await tester.enterText(
      find.byKey(const Key('plugin-trusted-keys')),
      '${_keyHex(0xaa).toUpperCase()}\n${_keyHex(0xbb)}',
    );
    await tester.enterText(
      find.byKey(const Key('plugin-revoked-keys')),
      '${'c' * 64}, ${'d' * 64}'.toUpperCase(),
    );
    await tester.tap(find.byKey(const Key('plugin-require-signatures')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('plugin-save-trust')));
    await tester.pumpAndSettle();

    expect(view.calls, 1);
    expect(view.savedKeys, hasLength(2));
    expect(
      view.savedKeys!.map(
        (bytes) => bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join(),
      ),
      <String>[_keyHex(0xaa), _keyHex(0xbb)],
    );
    expect(view.savedRevoked, <String>{'c' * 64, 'd' * 64});
    expect(view.savedRequireSignatures, isTrue);
    expect(find.byKey(const Key('plugin-save-trust')), findsNothing);
    expect(find.text('信任配置已保存到本设备'), findsOneWidget);
  });

  testWidgets('视图保存失败时保留对话框并显示错误', (tester) async {
    final view = _FakeTrustView(
      result: const PluginTrustSaveResult(ok: false, message: '信任配置未写入'),
    );
    await _pumpSection(tester, view);
    await _openDialog(tester);

    await tester.enterText(
      find.byKey(const Key('plugin-trusted-keys')),
      _keyHex(0x11),
    );
    await tester.tap(find.byKey(const Key('plugin-save-trust')));
    await tester.pumpAndSettle();

    expect(view.calls, 1);
    expect(find.byKey(const Key('plugin-save-trust')), findsOneWidget);
    expect(find.byKey(const Key('plugin-trust-dialog-error')), findsOneWidget);
    expect(find.text('信任配置未写入'), findsOneWidget);
  });

  testWidgets('视图抛异常时显示无正文错误且不泄露异常内容', (tester) async {
    final view = _FakeTrustView()..errorToThrow = StateError('secret detail');
    await _pumpSection(tester, view);
    await _openDialog(tester);

    await tester.enterText(
      find.byKey(const Key('plugin-trusted-keys')),
      _keyHex(0x11),
    );
    await tester.tap(find.byKey(const Key('plugin-save-trust')));
    await tester.pumpAndSettle();

    expect(view.calls, 1);
    expect(find.byKey(const Key('plugin-trust-dialog-error')), findsOneWidget);
    expect(find.textContaining('secret detail'), findsNothing);
  });

  testWidgets('配置不可读时禁用保存并说明修复方式', (tester) async {
    final view = _FakeTrustView(trustLoadError: '快照损坏');
    await _pumpSection(tester, view);
    await _openDialog(tester);

    final save = tester.widget<FilledButton>(
      find.byKey(const Key('plugin-save-trust')),
    );
    expect(save.onPressed, isNull);
    expect(
      find.byKey(const Key('plugin-trust-dialog-load-error')),
      findsOneWidget,
    );
    // 区块横幅在对话框后面仍然可见：两处都应说明 .bak 与“修复前不写入”。
    expect(find.textContaining('trust.json.bak'), findsWidgets);
    expect(find.textContaining('修复'), findsWidgets);
    expect(view.calls, 0);
  });
}
