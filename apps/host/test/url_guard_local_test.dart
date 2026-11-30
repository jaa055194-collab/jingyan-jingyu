import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/security/guarded_http.dart';
import 'package:jingyu_host/src/security/url_guard.dart';
import 'package:test/test.dart';

void main() {
  group('UrlGuard.checkLocalEndpoint', () {
    final guard = UrlGuard(resolver: (_) async => fail('must not resolve'));

    test('accepts only the exact registered loopback endpoint', () async {
      final result = await guard.checkLocalEndpoint(
        'http://127.0.0.1:11434/v1',
        port: 11434,
      );
      expect(result.isOk, true);
      expect(result.value.toString(), 'http://127.0.0.1:11434/v1');
    });

    test('rejects aliases, other hosts, schemes and URL components', () async {
      final cases = <(String, int, FailureCode)>[
        ('http://localhost:11434/v1', 11434, FailureCode.forbidden),
        ('http://127.0.0.2:11434/v1', 11434, FailureCode.forbidden),
        ('http://[::1]:11434/v1', 11434, FailureCode.forbidden),
        ('https://127.0.0.1:11434/v1', 11434, FailureCode.forbidden),
        ('http://10.0.0.1:11434/v1', 11434, FailureCode.forbidden),
        ('http://127.0.0.1:11435/v1', 11434, FailureCode.forbidden),
        ('http://127.0.0.1/v1', 80, FailureCode.forbidden),
        ('http://user:pass@127.0.0.1:11434/v1', 11434, FailureCode.forbidden),
        ('http://127.0.0.1:11434/v1?x=1', 11434, FailureCode.forbidden),
        ('http://127.0.0.1:11434/v1#frag', 11434, FailureCode.forbidden),
        ('http://127.0.0.1:11434/v2', 11434, FailureCode.invalidArgument),
        ('http://127.0.0.1:11434/', 11434, FailureCode.invalidArgument),
        ('http://127.0.0.1:11434/v1\n', 11434, FailureCode.invalidArgument),
      ];
      for (final (url, port, code) in cases) {
        final result = await guard.checkLocalEndpoint(url, port: port);
        expect(result.failureOrNull?.code, code, reason: url);
      }
    });

    test('normal check still rejects loopback for every provider', () async {
      for (final url in [
        'http://127.0.0.1:11434/v1',
        'http://localhost:11434/v1',
        'http://10.1.2.3/v1',
      ]) {
        expect((await guard.check(url)).failureOrNull?.code,
            FailureCode.forbidden);
      }
    });
  });

  group('GuardedHttpTransport local exception', () {
    late HttpServer server;
    late StreamSubscription<HttpRequest> subscription;
    late int port;
    var requests = 0;
    late Future<void> Function(HttpRequest) handler;

    setUp(() async {
      requests = 0;
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      port = server.port;
      handler = (request) async {
        request.response.write('local-ok');
        await request.response.close();
      };
      subscription = server.listen((request) {
        requests++;
        unawaited(handler(request));
      });
    });
    tearDown(() async {
      await subscription.cancel();
      await server.close(force: true);
    });

    GuardedHttpTransport transport({
      Set<int> allowed = const {},
      Future<List<InternetAddress>> Function(String)? resolver,
    }) => GuardedHttpTransport(
      resolver:
          resolver ??
          (_) async => fail('literal local request must not resolve DNS'),
      timeout: const Duration(seconds: 2),
      maxResponseBytes: 1024,
      allowedLocalPorts: allowed,
    );

    void safeFailure(Result<GuardedResponse> result) {
      expect(result.isErr, true);
      expect(result.failureOrNull?.code, FailureCode.forbidden);
      expect('$result', isNot(contains('local-ok')));
    }

    test('allows a request only on the injected registered port', () async {
      final result = await transport(
        allowed: {port},
      ).request('GET', Uri.parse('http://127.0.0.1:$port/v1/models'));
      expect(result.isOk, true);
      expect(utf8.decode(result.value.body), 'local-ok');
      expect(requests, 1);
      expect(result.value.statusCode, 200);
    });

    test('rejects unregistered port, aliases and other loopback hosts', () async {
      // No allowed port at all.
      safeFailure(
        await transport().request(
          'GET',
          Uri.parse('http://127.0.0.1:$port/v1/models'),
        ),
      );
      // Allowed set contains the real server port, but the URL points at other
      // loopback addresses / aliases which must never be treated as local.
      for (final host in ['127.0.0.2', 'localhost']) {
        safeFailure(
          await transport(
            allowed: {port},
          ).request('GET', Uri.parse('http://$host:$port/v1/models')),
        );
      }
      // A DNS name resolving to loopback is still blocked by the normal policy.
      safeFailure(
        await transport(
          allowed: {port},
          resolver: (_) async => [InternetAddress('127.0.0.1')],
        ).request('GET', Uri.parse('http://127.0.0.1.nip.io:$port/v1/models')),
      );
      expect(requests, 0);
    });

    test('rejects query, fragment, credentials and https on a local port',
        () async {
      for (final url in [
        'http://127.0.0.1:$port/v1/models?x=1',
        'http://127.0.0.1:$port/v1/models#frag',
        'http://user:pass@127.0.0.1:$port/v1/models',
        'https://127.0.0.1:$port/v1/models',
      ]) {
        safeFailure(
          await transport(allowed: {port}).request('GET', Uri.parse(url)),
        );
      }
      expect(requests, 0);
    });

    test('default transport (cloud policy) still rejects loopback', () async {
      safeFailure(
        await GuardedHttpTransport(
          resolver: (_) async => fail('loopback must not resolve'),
          timeout: const Duration(seconds: 2),
        ).request('GET', Uri.parse('http://127.0.0.1:$port/v1/models')),
      );
      expect(requests, 0);
    });

    test('local exception never follows redirects', () async {
      handler = (request) async {
        request.response.statusCode = 302;
        request.response.headers.set('location', 'http://127.0.0.1:$port/v1/x');
        await request.response.close();
      };
      safeFailure(
        await transport(
          allowed: {port},
        ).request('GET', Uri.parse('http://127.0.0.1:$port/v1/models')),
      );
      expect(requests, 1);
    });
  });
}
