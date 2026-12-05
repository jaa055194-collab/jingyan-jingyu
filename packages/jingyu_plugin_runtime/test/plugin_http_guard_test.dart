import 'dart:io';

import 'package:jingyu_net_guard/jingyu_net_guard.dart';
import 'package:jingyu_plugin_runtime/plugin_ecosystem_io.dart';
import 'package:test/test.dart';

final class _ConnectionAttempt {
  const _ConnectionAttempt(this.address, this.port, this.secureHost);

  final InternetAddress address;
  final int port;
  final String? secureHost;
}

/// Substitutes only the validated socket destination with a local test server.
final class _RecordingConnector implements PinnedConnector {
  _RecordingConnector([this.loopbackPort]);

  final int? loopbackPort;
  final attempts = <_ConnectionAttempt>[];

  @override
  Future<ConnectionTask<Socket>> startConnect(
    InternetAddress address,
    int port, {
    String? secureHost,
    SecurityContext? context,
  }) {
    attempts.add(_ConnectionAttempt(address, port, secureHost));
    final localPort = loopbackPort;
    if (localPort == null) {
      throw StateError('A rejected URL must not start a socket');
    }
    return const SocketPinnedConnector().startConnect(
      InternetAddress.loopbackIPv4,
      localPort,
      secureHost: secureHost,
      context: context,
    );
  }
}

void _expectSafeGuardFailure(Object error) {
  expect(error, isA<PluginIoException>());
  final issue = (error as PluginIoException).issue;
  expect(issue.code, PluginInstallationIssueCode.invalidSource);
  expect(issue.message, isNot(contains('user')));
  expect(issue.message, isNot(contains('secret')));
  expect(issue.message, isNot(contains('token=secret')));
}

void main() {
  group('guarded plugin HTTP transport', () {
    test(
      'rejects private, loopback and reserved literals before sockets',
      () async {
        final connector = _RecordingConnector();
        final transport = IoPluginHttpTransport(connector: connector);
        const targets = <String>[
          'http://user:secret@127.0.0.1/plugin?token=secret',
          'http://user:secret@10.0.0.8/plugin?token=secret',
          'http://user:secret@172.16.0.8/plugin?token=secret',
          'http://user:secret@192.168.1.8/plugin?token=secret',
          'http://user:secret@169.254.169.254/plugin?token=secret',
          'http://user:secret@[::1]/plugin?token=secret',
          'http://user:secret@[::ffff:127.0.0.1]/plugin?token=secret',
          'http://user:secret@localhost/plugin?token=secret',
        ];

        for (final target in targets) {
          try {
            await transport.get(Uri.parse(target), maxBytes: 1024);
            fail('Expected guard rejection for $target');
          } on Object catch (error) {
            _expectSafeGuardFailure(error);
          }
        }
        expect(connector.attempts, isEmpty);
      },
    );

    test('rejects a DNS name resolving privately before any socket', () async {
      final connector = _RecordingConnector();
      final guard = UrlGuard(
        resolver: (host) async {
          expect(host, 'downloads.example');
          return <InternetAddress>[InternetAddress('10.20.30.40')];
        },
      );
      final transport = IoPluginHttpTransport(
        checker: guard.checkPinned,
        connector: connector,
      );

      try {
        await transport.get(
          Uri.parse(
            'https://user:secret@downloads.example/plugin?token=secret',
          ),
          maxBytes: 1024,
        );
        fail('Expected private DNS rejection');
      } on Object catch (error) {
        _expectSafeGuardFailure(error);
      }
      expect(connector.attempts, isEmpty);
    });

    test('connects only through the address returned by the checker', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      var requests = 0;
      final subscription = server.listen((request) async {
        requests++;
        request.response.add(<int>[1, 2, 3]);
        await request.response.close();
      });
      final connector = _RecordingConnector(server.port);
      final publicAddress = InternetAddress('93.184.216.34');
      final guard = UrlGuard(
        resolver: (_) async => <InternetAddress>[publicAddress],
      );
      final transport = IoPluginHttpTransport(
        checker: guard.checkPinned,
        connector: connector,
      );

      try {
        final response = await transport.get(
          Uri.parse('http://public.example:${server.port}/plugin'),
          maxBytes: 3,
        );

        expect(response.bytes, <int>[1, 2, 3]);
        expect(requests, 1);
        expect(connector.attempts, hasLength(1));
        expect(connector.attempts.single.address, publicAddress);
        expect(connector.attempts.single.port, server.port);
        expect(connector.attempts.single.secureHost, isNull);
      } finally {
        await subscription.cancel();
        await server.close(force: true);
      }
    });

    test(
      'DNS rebinding on a same-origin redirect blocks the second socket',
      () async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        var requests = 0;
        final subscription = server.listen((request) async {
          requests++;
          request.response.statusCode = HttpStatus.found;
          request.response.headers.set(HttpHeaders.locationHeader, '/next');
          await request.response.close();
        });
        final connector = _RecordingConnector(server.port);
        final publicAddress = InternetAddress('93.184.216.34');
        var resolutions = 0;
        final guard = UrlGuard(
          resolver: (host) async {
            expect(host, 'rebind.example');
            resolutions++;
            return <InternetAddress>[
              resolutions == 1 ? publicAddress : InternetAddress('127.0.0.1'),
            ];
          },
        );
        final transport = IoPluginHttpTransport(
          checker: guard.checkPinned,
          connector: connector,
        );

        try {
          try {
            await transport.get(
              Uri.parse('http://rebind.example:${server.port}/start'),
              maxBytes: 1024,
            );
            fail('Expected the redirected DNS answer to be rejected');
          } on Object catch (error) {
            _expectSafeGuardFailure(error);
          }

          expect(resolutions, 2);
          expect(requests, 1, reason: 'the second hop must not be opened');
          expect(connector.attempts, hasLength(1));
          expect(connector.attempts.single.address, publicAddress);
        } finally {
          await subscription.cancel();
          await server.close(force: true);
        }
      },
    );
  });
}
