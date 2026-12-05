import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/net/account_auth.dart';
import 'package:flutter_test/flutter_test.dart';

const _accountId = 'AAAAAAAAAAAAAAAAAAAAAA';
const _deviceId = 'AAAAAAAAAAAAAAAAAAAAAA';

void main() {
  late HttpServer server;
  late String host;
  late int requests;

  setUp(() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    host = 'http://127.0.0.1:${server.port}';
    requests = 0;
    server.listen((request) async {
      requests++;
      await request.drain<void>();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      request.response.headers.contentType = ContentType.json;
      request.response.write(
        jsonEncode({
          'deviceId': _deviceId,
          'accessToken': 'rotated-access',
          'refreshToken': 'rotated-refresh',
        }),
      );
      await request.response.close();
    });
  });

  tearDown(() async => server.close(force: true));

  ClientCredentials credentials() => ClientCredentials.fromJson({
    'host': host,
    'accountId': _accountId,
    'deviceId': _deviceId,
    'accessToken': 'access-token-secret',
    'refreshToken': 'refresh-token-secret',
  });

  test('concurrent refreshes share a single in-flight request', () async {
    final auth = AccountAuthenticator();
    final current = credentials();

    final results = await Future.wait([
      auth.refresh(current),
      auth.refresh(current),
      auth.refresh(current),
    ]);

    expect(requests, 1);
    for (final result in results) {
      expect(result.refreshToken, 'rotated-refresh');
      expect(result.deviceId, _deviceId);
    }
  });

  test('refresh after completion starts a new request', () async {
    final auth = AccountAuthenticator();
    final first = await auth.refresh(credentials());
    expect(requests, 1);

    final second = await auth.refresh(first);
    expect(requests, 2);
    expect(second.refreshToken, 'rotated-refresh');
  });
}