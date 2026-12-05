import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_net_guard/jingyu_net_guard.dart';
import 'package:test/test.dart';

void main() {
  group('UrlGuard.isBlocked', () {
    test('blocks private, loopback, link-local and reserved IPv4 ranges', () {
      const blocked = <String>[
        '0.0.0.0',
        '0.255.255.255',
        '10.0.0.1',
        '10.255.255.255',
        '100.64.0.0',
        '100.127.255.255',
        '127.0.0.1',
        '127.255.255.255',
        '169.254.1.1',
        '169.254.169.254',
        '172.16.0.1',
        '172.31.255.255',
        '192.0.0.1',
        '192.0.0.255',
        '192.168.0.1',
        '192.168.255.255',
        '198.18.0.1',
        '198.19.255.255',
        '224.0.0.1',
        '240.0.0.1',
        '255.255.255.255',
      ];
      for (final raw in blocked) {
        expect(UrlGuard.isBlocked(InternetAddress(raw)), isTrue, reason: raw);
      }
    });

    test('allows public IPv4 values at blocked range boundaries', () {
      const allowed = <String>[
        '1.1.1.1',
        '8.8.8.8',
        '11.0.0.0',
        '100.63.255.255',
        '100.128.0.0',
        '126.255.255.255',
        '128.0.0.0',
        '169.253.255.255',
        '169.255.0.0',
        '172.15.255.255',
        '172.32.0.0',
        '192.0.1.0',
        '192.167.255.255',
        '192.169.0.0',
        '198.17.255.255',
        '198.20.0.0',
        '223.255.255.255',
      ];
      for (final raw in allowed) {
        expect(UrlGuard.isBlocked(InternetAddress(raw)), isFalse, reason: raw);
      }
    });

    test('blocks local, unique-local, multicast and mapped-private IPv6', () {
      const blocked = <String>[
        '::',
        '::1',
        'fc00::1',
        'fd00::1',
        'fe80::1',
        'febf::1',
        'ff02::1',
        '::ffff:127.0.0.1',
        '::ffff:10.0.0.1',
        '::ffff:192.168.1.1',
      ];
      for (final raw in blocked) {
        expect(UrlGuard.isBlocked(InternetAddress(raw)), isTrue, reason: raw);
      }
      expect(
        UrlGuard.isBlocked(InternetAddress('2001:4860:4860::8888')),
        isFalse,
      );
      expect(UrlGuard.isBlocked(InternetAddress('::ffff:8.8.8.8')), isFalse);
    });
  });

  group('UrlGuard.checkPinned', () {
    test(
      'returns the validated URI and every resolved public address',
      () async {
        final addresses = <InternetAddress>[
          InternetAddress('93.184.216.34'),
          InternetAddress('8.8.8.8'),
        ];
        final resolvedHosts = <String>[];
        final guard = UrlGuard(
          resolver: (host) async {
            resolvedHosts.add(host);
            return addresses;
          },
        );

        final result = await guard.checkPinned(
          'https://API.Example.COM:8443/v1/models',
        );

        expect(result.isOk, isTrue, reason: '$result');
        expect(
          result.value.uri,
          Uri.parse('https://API.Example.COM:8443/v1/models'),
        );
        expect(result.value.addresses, addresses);
        expect(resolvedHosts, <String>['api.example.com']);
      },
    );

    test(
      'check delegates to the same validation and returns only the URI',
      () async {
        final guard = UrlGuard(
          resolver: (_) async => <InternetAddress>[InternetAddress('8.8.8.8')],
        );

        final checked = await guard.check('http://public.example/download');
        final pinned = await guard.checkPinned(
          'http://public.example/download',
        );

        expect(checked.isOk, isTrue);
        expect(checked.value, pinned.value.uri);
      },
    );

    test('rejects non-HTTP schemes and incomplete URLs before DNS', () async {
      var resolutions = 0;
      final guard = UrlGuard(
        resolver: (_) async {
          resolutions++;
          return <InternetAddress>[InternetAddress('8.8.8.8')];
        },
      );
      final cases = <String, FailureCode>{
        'not a URI': FailureCode.invalidArgument,
        'example.com/path': FailureCode.invalidArgument,
        'https:///path': FailureCode.invalidArgument,
        'ftp://public.example/file': FailureCode.forbidden,
        'file:///etc/passwd': FailureCode.forbidden,
      };

      for (final entry in cases.entries) {
        final result = await guard.checkPinned(entry.key);
        expect(result.failureOrNull?.code, entry.value, reason: entry.key);
      }
      expect(resolutions, 0);
    });

    test('rejects every blocked literal before DNS', () async {
      var resolutions = 0;
      final guard = UrlGuard(
        resolver: (_) async {
          resolutions++;
          return <InternetAddress>[InternetAddress('8.8.8.8')];
        },
      );
      const urls = <String>[
        'http://127.0.0.1/',
        'http://10.1.2.3/',
        'http://172.16.0.1/',
        'http://192.168.1.1/',
        'http://169.254.169.254/',
        'http://[::1]/',
        'http://[::ffff:127.0.0.1]/',
        'http://localhost/',
        'http://service.localhost/',
      ];

      for (final url in urls) {
        final result = await guard.checkPinned(url);
        expect(result.failureOrNull?.code, FailureCode.forbidden, reason: url);
      }
      expect(resolutions, 0);
    });

    test('rejects a DNS result if any resolved address is private', () async {
      final guard = UrlGuard(
        resolver: (_) async => <InternetAddress>[
          InternetAddress('8.8.8.8'),
          InternetAddress('192.168.1.20'),
        ],
      );

      final result = await guard.checkPinned('https://rebind.example/package');

      expect(result.failureOrNull?.code, FailureCode.forbidden);
    });

    test('maps DNS errors and empty results to safe failures', () async {
      final failed = UrlGuard(
        resolver: (_) async => throw const SocketException('secret DNS detail'),
      );
      final empty = UrlGuard(resolver: (_) async => <InternetAddress>[]);

      final failedResult = await failed.checkPinned('https://public.example/');
      final emptyResult = await empty.checkPinned('https://public.example/');

      expect(failedResult.failureOrNull?.code, FailureCode.unavailable);
      expect(failedResult.failureOrNull?.message, isNot(contains('secret')));
      expect(emptyResult.failureOrNull?.code, FailureCode.unavailable);
    });
  });

  group('UrlGuard.checkLocalEndpoint', () {
    final guard = UrlGuard(resolver: (_) async => fail('must not resolve'));

    test('accepts only the exact registered loopback endpoint', () async {
      final result = await guard.checkLocalEndpoint(
        'http://127.0.0.1:11434/v1',
        port: 11434,
      );

      expect(result.isOk, isTrue);
      expect(result.value.toString(), 'http://127.0.0.1:11434/v1');
    });

    test('rejects aliases, other hosts, schemes and URL components', () async {
      const cases = <(String, int, FailureCode)>[
        ('http://localhost:11434/v1', 11434, FailureCode.forbidden),
        ('http://127.0.0.2:11434/v1', 11434, FailureCode.forbidden),
        ('http://[::1]:11434/v1', 11434, FailureCode.forbidden),
        ('https://127.0.0.1:11434/v1', 11434, FailureCode.forbidden),
        ('http://10.0.0.1:11434/v1', 11434, FailureCode.forbidden),
        ('http://127.0.0.1:11435/v1', 11434, FailureCode.forbidden),
        ('http://127.0.0.1/v1', 80, FailureCode.forbidden),
        ('http://user:secret@127.0.0.1:11434/v1', 11434, FailureCode.forbidden),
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
  });
}
