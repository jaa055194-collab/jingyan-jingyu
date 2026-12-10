import 'dart:io';

import 'package:client_flutter/app/runtime.dart';
import 'package:client_flutter/net/account_auth.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

// Real on-device smoke test for the selfhost HTTP path. Credentials are injected
// with --dart-define and are never committed:
//   JINGYU_SMOKE_HOST / JINGYU_SMOKE_ACCOUNT / JINGYU_SMOKE_PASSWORD.
// UI consent/cancel behavior is covered by test/http_consent_ui_test.dart and
// the device-rendered evidence in evidence/http.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const host = String.fromEnvironment('JINGYU_SMOKE_HOST');
  const account = String.fromEnvironment('JINGYU_SMOKE_ACCOUNT');
  const password = String.fromEnvironment('JINGYU_SMOKE_PASSWORD');

  test('selfhost HTTP connects, refreshes and restores on Android', () async {
    expect(host, isNotEmpty);
    expect(account, isNotEmpty);
    expect(password, isNotEmpty);

    final authenticator = AccountAuthenticator();
    // Security gate: cleartext HTTP to a NON-loopback host is refused unless the
    // caller explicitly opts in (account_auth.dart `_hostOrigin`: "Plaintext
    // HTTP is only accepted on loopback by default. Any other host requires an
    // explicit per-login opt-in"). TEST-NET-1 is rejected by the origin check
    // before any network connection is attempted, so no host is contacted.
    await expectLater(
      authenticator.connect(
        hostAddress: 'http://192.0.2.1:8788',
        password: password,
        deviceName: 'agent-http-denied',
        accountId: account,
      ),
      throwsA(isA<FormatException>()),
    );

    // Design exemption (not a gate weakening): loopback cleartext is accepted
    // without the opt-in flag. Only assert it when the smoke host is loopback.
    final smokeHost = Uri.tryParse(host);
    final isLoopback =
        smokeHost != null &&
        (smokeHost.host == 'localhost' ||
            (InternetAddress.tryParse(smokeHost.host)?.isLoopback ?? false));
    if (isLoopback) {
      final loopback = await authenticator.connect(
        hostAddress: host,
        password: password,
        deviceName: 'agent-http-loopback',
        accountId: account,
      );
      expect(loopback.allowInsecureHttp, isFalse);
      expect(loopback.deviceId, isNotEmpty);
    }

    final credentials = await authenticator.connect(
      hostAddress: host,
      password: password,
      deviceName: 'agent-http-smoke',
      accountId: account,
      allowInsecureHttp: true,
    );
    expect(credentials.allowInsecureHttp, isTrue);
    final refreshed = await authenticator.refresh(credentials);
    expect(refreshed.allowInsecureHttp, isTrue);
    expect(refreshed.deviceId, credentials.deviceId);

    final runtime = ClientRuntime();
    await runtime.initialize();
    expect(runtime.allowInsecureHttp, isFalse);
    await runtime.setAllowInsecureHttp(true);
    await runtime.connectHost(
      host,
      '',
      accountId: account,
      password: password,
      deviceName: 'agent-http-runtime',
      allowInsecureHttp: true,
    );
    expect(runtime.authenticated, isTrue);
    expect(runtime.error, isNull);
    expect(runtime.hostBase?.scheme, 'http');

    runtime.dispose();
    final restored = ClientRuntime();
    await restored.initialize();
    expect(restored.authenticated, isTrue);
    expect(restored.allowInsecureHttp, isTrue);
    restored.dispose();
  });
}
