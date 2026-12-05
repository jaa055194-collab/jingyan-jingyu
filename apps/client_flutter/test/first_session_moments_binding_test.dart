import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/app/runtime.dart';
import 'package:client_flutter/app/shell_app.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:material_ui/material_ui.dart' show CircularProgressIndicator;

import 'runtime_auth_test.dart' show Fixture;

/// First-session 动态 regression (real-device D1).
///
/// A brand-new account registers through invitation redemption in its first
/// app session. The onboarding permission dialog (and any other background
/// pass) moves the app to `inactive`/`paused`; the runtime must keep the
/// account-scoped offline moments repository in that case, otherwise the 动态
/// tab renders the honest unbound panel even though the session is live and the
/// top bar still says 在线. Only an actually engaged device lock may drop the
/// decrypted caches, and its unlock path rebuilds them.
class _FirstSessionHost {
  _FirstSessionHost(this.fixture);

  final Fixture fixture;
  final momentReads = <Map<String, String>>[];

  static Future<_FirstSessionHost> start() async {
    final fixture = await Fixture.create();
    addTearDown(fixture.cleanup);
    final host = _FirstSessionHost(fixture);
    fixture.serve = host.serve;
    return host;
  }

  Future<void> serve(HttpRequest request) async {
    if (request.method == 'POST') {
      await utf8.decoder.bind(request).join();
      if (request.uri.path == Routes.authInviteRedeem) {
        return fixture.reply(request, {'accountId': 'newbie'});
      }
      if (request.uri.path == Routes.authLogin) {
        return fixture.reply(request, {
          'deviceId': 'phone',
          'accessToken': 'access-secret',
          'refreshToken': 'refresh-secret',
        });
      }
      return fixture.reply(request, {'ok': true});
    }
    await request.drain<void>();
    switch (request.uri.path) {
      case Routes.hostInfo:
        return fixture.reply(request, {'error': 'forbidden'}, status: 403);
      case Routes.conversations:
        return fixture.reply(request, {'conversations': <Object?>[]});
      case Routes.directConversations:
        return fixture.reply(request, {'conversations': <Object?>[]});
      case Routes.moments:
        momentReads.add(Map<String, String>.of(request.uri.queryParameters));
        return fixture.reply(request, {
          'moments': <Object?>[],
          'hasMore': false,
          'nextAfterSeq': null,
        });
      default:
        return fixture.reply(request, {'error': 'not_found'}, status: 404);
    }
  }
}

/// Registers a brand-new account in the first session, exactly like the
/// onboarding screen does, then enters the chat shell without world setup.
Future<ClientRuntime> _registerFirstSession(_FirstSessionHost host) async {
  final runtime = ClientRuntime();
  await runtime.initialize();
  runtime.reconnect?.cancel();
  await runtime.connectHost(
    host.fixture.origin,
    'invite-code',
    displayName: '新用户',
    password: 'first-session-password',
    deviceName: '{{HOSTNAME_5ndc53t5}}',
  );
  expect(runtime.error, isNull);
  expect(runtime.authenticated, isTrue);
  expect(runtime.offlineMoments, isNotNull);
  await runtime.enterChat();
  expect(runtime.chatEntered, isTrue);
  return runtime;
}

/// Lets both the widget-test frame queue and the repository's real-event-loop
/// futures progress, matching the other moments shell tests.
Future<void> _pumpFor(
  WidgetTester tester, {
  int rounds = 20,
  Duration step = const Duration(milliseconds: 10),
}) async {
  for (var i = 0; i < rounds; i++) {
    await tester.runAsync(() => Future<void>.delayed(step));
    await tester.pump(const Duration(milliseconds: 50));
  }
}

/// Waits for a real-event-loop HTTP effect without assuming a fixed frame
/// budget; shard load can otherwise make the refresh request miss `_pumpFor`.
Future<void> _pumpUntil(
  WidgetTester tester,
  bool Function() condition, {
  int maxRounds = 100,
  Duration step = const Duration(milliseconds: 10),
}) async {
  for (var i = 0; i < maxRounds; i++) {
    if (condition()) break;
    await tester.runAsync(() => Future<void>.delayed(step));
    await tester.pump(const Duration(milliseconds: 50));
  }
  // Let the response/finally path settle so the request timeout timer is
  // cancelled before the widget tree is disposed.
  for (var i = 0; i < 10; i++) {
    await tester.runAsync(() => Future<void>.delayed(step));
    await tester.pump(const Duration(milliseconds: 50));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  test(
    'a first-session background pass with the device lock disabled keeps the '
    'account-scoped moments/world cache',
    timeout: const Timeout(Duration(minutes: 2)),
    () async {
      final host = await _FirstSessionHost.start();
      final runtime = await _registerFirstSession(host);
      try {
        expect(runtime.appLockEnabled, isFalse);
        for (final state in [
          AppLifecycleState.inactive,
          AppLifecycleState.hidden,
          AppLifecycleState.paused,
        ]) {
          runtime.didChangeAppLifecycleState(state);
          expect(runtime.locked, isFalse, reason: state.name);
          expect(runtime.authenticated, isTrue, reason: state.name);
          // The D1 failure: these used to become null, so the 动态 tab fell
          // back to const MomentsScreen() (未连接宿主) while still online.
          expect(
            runtime.offlineMoments,
            isNotNull,
            reason: 'no lock was engaged on ${state.name}',
          );
          expect(runtime.offlineWorld, isNotNull, reason: state.name);
        }
        runtime.didChangeAppLifecycleState(AppLifecycleState.resumed);
        expect(runtime.offlineMoments, isNotNull);
        expect(runtime.offlineWorld, isNotNull);
      } finally {
        runtime.dispose();
      }
    },
  );

  testWidgets(
    'the first-session 动态 tab stays bound across a background/resume pass',
    timeout: const Timeout(Duration(minutes: 3)),
    (tester) async {
      final host = (await tester.runAsync(_FirstSessionHost.start))!;
      ClientRuntime? runtime;
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        runtime?.dispose();
      });
      await tester.runAsync(() async {
        runtime = await _registerFirstSession(host);
      });
      final model = runtime!;
      expect(model.offlineMoments, isNotNull);

      await tester.pumpWidget(WhaleChatApp(model: model));
      await tester.pump();
      await tester.tap(find.text('动态'));
      await _pumpFor(tester);

      // The first session already binds the live page: a read was issued and
      // the honest unbound panel is absent.
      expect(find.byKey(const Key('moments-unbound')), findsNothing);
      expect(find.textContaining('当前未连接宿主'), findsNothing);
      expect(find.byKey(const Key('moments-open-compose')), findsOneWidget);
      expect(host.momentReads, hasLength(1));
      expect(host.momentReads.single['limit'], '20');

      // Simulate the onboarding permission dialog / any background pass while
      // the device lock is still disabled.
      await tester.runAsync(() async {
        for (final state in [
          AppLifecycleState.inactive,
          AppLifecycleState.paused,
          AppLifecycleState.resumed,
        ]) {
          model.didChangeAppLifecycleState(state);
        }
      });
      await tester.pump();

      expect(find.byKey(const Key('moments-unbound')), findsNothing);
      expect(find.textContaining('当前未连接宿主'), findsNothing);
      expect(find.byKey(const Key('moments-open-compose')), findsOneWidget);

      // The page is still wired to the host after the pass, not merely shown.
      // The initial read may still be settling; a disabled refresh button would
      // silently swallow the tap, so wait for the enabled state first.
      await _pumpUntil(
        tester,
        () => find
            .descendant(
              of: find.byKey(const Key('moments-refresh')),
              matching: find.byType(CircularProgressIndicator),
            )
            .evaluate()
            .isEmpty,
      );
      await tester.tap(find.byKey(const Key('moments-refresh')));
      await _pumpUntil(tester, () => host.momentReads.length >= 2);
      expect(host.momentReads, hasLength(2));
    },
  );

  test(
    'an engaged device lock still drops the caches and unlock rebuilds them',
    timeout: const Timeout(Duration(minutes: 2)),
    () async {
      final host = await _FirstSessionHost.start();
      final runtime = await _registerFirstSession(host);
      try {
        await runtime.appLock.enable('1234');
        expect(runtime.appLockEnabled, isTrue);

        runtime.didChangeAppLifecycleState(AppLifecycleState.paused);
        expect(runtime.locked, isTrue);
        expect(
          runtime.offlineMoments,
          isNull,
          reason: 'a real lock must not keep decrypted rows in memory',
        );

        // Let the native PIN check succeed, then unlock like UnlockScreen does.
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
              const MethodChannel('jingyu/platform'),
              (call) async => switch (call.method) {
                'unlockPin' => (call.arguments as Map)['pin'] == '1234',
                _ => null,
              },
            );
        await runtime.unlock('1234');
        expect(runtime.error, isNull);
        expect(runtime.locked, isFalse);
        expect(runtime.offlineMoments, isNotNull);
        expect(runtime.offlineWorld, isNotNull);
        expect(runtime.authenticated, isTrue);
      } finally {
        runtime.dispose();
      }
    },
  );
}
