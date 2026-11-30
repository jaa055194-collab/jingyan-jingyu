import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/app/runtime.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'runtime_auth_test.dart' show Fixture, channel;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  test('foreground-service failure never turns a successful host sync offline', () async {
    final fixture = await Fixture.create();
    final runtime = ClientRuntime();
    addTearDown(() async {
      runtime.dispose();
      await fixture.cleanup();
    });
    fixture.secure = jsonEncode(fixture.session());
    final nativeCalls = <String>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          switch (call.method) {
            case 'initialize':
              return {'platform': 'android'};
            case 'getDataDirectory':
              return fixture.root.path;
            case 'readSession':
              return fixture.secure;
            case 'hasPin':
              return false;
            case 'setForegroundService':
              nativeCalls.add(call.method);
              throw PlatformException(code: 'foreground_start_failed');
            default:
              return null;
          }
        });

    await runtime.initialize();
    runtime.reconnect?.cancel();
    await runtime.refreshConversations();

    expect(runtime.authenticated, isTrue);
    expect(runtime.online, isTrue);
    expect(nativeCalls, contains('setForegroundService'));
  });
}
