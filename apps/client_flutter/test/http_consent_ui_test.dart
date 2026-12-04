import 'package:client_flutter/app/shell_app.dart';
import 'package:client_flutter/features/settings/connection_security_notice.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'ui_test.dart' show TestShellModel;

void main() {
  testWidgets('enabling HTTP requires risk confirmation; cancel keeps HTTPS', (
    tester,
  ) async {
    final model = TestShellModel()..onboarded = false;
    await tester.pumpWidget(WhaleChatApp(model: model));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const Key('host-address')),
      'https://host.example',
    );
    final toggle = find.byKey(const Key('http-scheme-switch'));
    await tester.ensureVisible(toggle);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(find.text('允许不安全 HTTP？'), findsOneWidget);
    expect(find.textContaining('密码'), findsWidgets);
    expect(find.textContaining('令牌'), findsOneWidget);
    expect(find.textContaining('消息'), findsOneWidget);
    expect(find.textContaining('附件'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(model.allowInsecureHttp, isFalse);
    expect(
      tester
          .widget<TextField>(find.byKey(const Key('host-address')))
          .controller!
          .text,
      'https://host.example',
    );

    await tester.ensureVisible(toggle);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('confirm-insecure-http')));
    await tester.pumpAndSettle();
    expect(model.allowInsecureHttp, isTrue);
    expect(
      tester
          .widget<TextField>(find.byKey(const Key('host-address')))
          .controller!
          .text,
      'http://host.example',
    );
  });

  testWidgets('turning HTTP off needs no confirmation and restores HTTPS', (
    tester,
  ) async {
    final model = TestShellModel()
      ..onboarded = false
      ..allowInsecureHttp = true;
    await tester.pumpWidget(WhaleChatApp(model: model));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const Key('host-address')),
      'http://host.example',
    );
    final toggle = find.byKey(const Key('http-scheme-switch'));
    await tester.ensureVisible(toggle);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(find.text('允许不安全 HTTP？'), findsNothing);
    expect(model.allowInsecureHttp, isFalse);
    expect(
      tester
          .widget<TextField>(find.byKey(const Key('host-address')))
          .controller!
          .text,
      'https://host.example',
    );
  });

  testWidgets('settings warns only for non-loopback HTTP connections', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ConnectionSecurityNotice(
            host: Uri.parse('http://203.0.113.10:8787'),
          ),
        ),
      ),
    );
    expect(find.textContaining('HTTP 明文'), findsOneWidget);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ConnectionSecurityNotice(
            host: Uri.parse('https://host.example'),
          ),
        ),
      ),
    );
    expect(find.textContaining('HTTP 明文'), findsNothing);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ConnectionSecurityNotice(
            host: Uri.parse('http://127.0.0.1:8787'),
          ),
        ),
      ),
    );
    expect(find.textContaining('HTTP 明文'), findsNothing);
  });
}
