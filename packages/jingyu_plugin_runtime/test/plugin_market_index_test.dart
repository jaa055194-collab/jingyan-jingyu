import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:jingyu_plugin_runtime/src/plugin_compatibility.dart';
import 'package:jingyu_plugin_runtime/src/plugin_ecosystem_common.dart';
import 'package:jingyu_plugin_runtime/src/plugin_loader.dart';
import 'package:jingyu_plugin_runtime/src/plugin_manager.dart';
import 'package:jingyu_plugin_runtime/src/plugin_market_index.dart';
import 'package:test/test.dart';

final Uri _indexUri = Uri.parse('https://market.example/catalog/index.json');
const String _shaA =
    'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
const String _shaB =
    'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';

Map<String, Object?> _entry({
  String bundleId = 'com.example.demo',
  String name = 'Demo Plugin',
  String version = '1.2.0',
  String source = '../packages/demo.jingyu-plugin',
  String sha256 = _shaA,
  List<String> platforms = const <String>['android', 'windows'],
  Object? engines,
  List<String>? permissions,
  String? description,
  String? publisher,
  Object? signature,
}) {
  return <String, Object?>{
    'bundleId': bundleId,
    'name': name,
    'version': version,
    'source': source,
    'sha256': sha256,
    'platforms': platforms,
    'description': ?description,
    'publisher': ?publisher,
    'engines': ?engines,
    'permissions': ?permissions,
    'signature': ?signature,
  };
}

Map<String, Object?> _page(List<Map<String, Object?>> entries, {Object? next}) {
  return <String, Object?>{
    'schemaVersion': 1,
    'entries': entries,
    'next': next,
  };
}

Uint8List _bytes(Object? value) =>
    Uint8List.fromList(utf8.encode(jsonEncode(value)));

final class _FakeTransport implements PluginHttpTransport {
  final Map<String, PluginHttpResponse> responses =
      <String, PluginHttpResponse>{};
  final List<Uri> requests = <Uri>[];
  final List<int> requestedMaxBytes = <int>[];
  void Function(Uri uri)? onGet;
  Future<PluginHttpResponse> Function(Uri uri)? onGetAsync;

  void addJson(Uri uri, Object? value, {int statusCode = 200}) {
    responses[uri.toString()] = PluginHttpResponse(
      statusCode: statusCode,
      bytes: _bytes(value),
    );
  }

  @override
  Future<PluginHttpResponse> get(
    Uri uri, {
    required int maxBytes,
    PluginOperationCancellation? cancellation,
  }) async {
    requests.add(uri);
    requestedMaxBytes.add(maxBytes);
    onGet?.call(uri);
    final asyncHandler = onGetAsync;
    if (asyncHandler != null) return asyncHandler(uri);
    final response = responses[uri.toString()];
    if (response == null) throw StateError('No fake response for $uri');
    return response;
  }
}

PluginMarketIndex _index(
  _FakeTransport transport, {
  bool remoteEnabled = true,
  Uri? uri,
  PluginMarketIndexLimits limits = const PluginMarketIndexLimits(),
  String runtimeVersion = jingyuPluginRuntimeVersion,
  Map<String, List<String>> compatibilityExemptions =
      const <String, List<String>>{},
}) {
  return PluginMarketIndex(
    uri: uri ?? _indexUri,
    transport: transport,
    remoteEnabled: remoteEnabled,
    platform: 'android',
    runtimeVersion: runtimeVersion,
    compatibilityExemptions: compatibilityExemptions,
    limits: limits,
  );
}

InstalledPluginBundle _installed(
  String bundleId,
  String version, {
  String sha256Hex = _shaA,
}) {
  return InstalledPluginBundle(
    bundleId: bundleId,
    name: 'Installed $bundleId',
    version: version,
    entries: <LoadedPluginEntry>[
      LoadedPluginEntry(
        id: '$bundleId.main',
        runtime: PluginRuntime.webview,
        entry: 'index.html',
      ),
    ],
    sha256Hex: sha256Hex,
    source: PluginInstallSource.market,
    installedAt: DateTime.utc(2026, 12, 1),
    enabled: true,
    grantedPermissions: const <String>{},
  );
}

void main() {
  group('explicit remote access and local queries', () {
    test('remote access is disabled by default and performs no HTTP', () async {
      final transport = _FakeTransport();
      final index = PluginMarketIndex(
        uri: _indexUri,
        transport: transport,
        platform: 'android',
      );

      final page = await index.search();

      expect(page.ok, isFalse);
      expect(page.issue?.code, PluginMarketIndexIssueCode.remoteDisabled);
      expect(page.entries, isEmpty);
      expect(transport.requests, isEmpty);
    });

    test('fetches and strictly parses an installable entry', () async {
      final transport = _FakeTransport()
        ..addJson(
          _indexUri,
          _page(<Map<String, Object?>>[
            _entry(
              description: 'A demo',
              publisher: 'Example Publisher',
              engines: <String, Object?>{'jingyu': '>=0.1.0 <0.2.0'},
              permissions: <String>['host', 'storage'],
              signature: <String, Object?>{
                'schemaVersion': 1,
                'algorithm': 'ed25519',
                'keyId': _shaA,
                'signature': 'untrusted-envelope-bytes',
              },
            ),
          ]),
        );
      final index = _index(transport);

      final page = await index.search();

      expect(page.ok, isTrue, reason: page.issue?.message);
      expect(page.total, 1);
      expect(page.offset, 0);
      expect(page.nextOffset, isNull);
      expect(page.fetchedPages, 1);
      expect(page.usedCache, isFalse);
      final entry = page.entries.single.entry;
      expect(entry.bundleId, 'com.example.demo');
      expect(entry.name, 'Demo Plugin');
      expect(entry.description, 'A demo');
      expect(entry.publisher, 'Example Publisher');
      expect(entry.version, '1.2.0');
      expect(
        entry.sourceUri,
        Uri.parse('https://market.example/packages/demo.jingyu-plugin'),
      );
      expect(entry.sha256Hex, _shaA);
      expect(entry.platforms, <String>{'android', 'windows'});
      expect(entry.hostVersionConstraintRaw, '>=0.1.0 <0.2.0');
      expect(entry.permissions, <String>{'host', 'storage'});
      expect(entry.signatureEnvelope?['keyId'], _shaA);
      expect(
        () => entry.signatureEnvelope!['keyId'] = 'changed',
        throwsUnsupportedError,
      );
      expect(() => entry.platforms.add('ios'), throwsUnsupportedError);
      expect(() => entry.permissions.add('chat'), throwsUnsupportedError);
      expect(
        () => page.entries.add(page.entries.single),
        throwsUnsupportedError,
      );
      expect(transport.requestedMaxBytes, <int>[1024 * 1024]);
    });

    test('search is case-insensitive across display metadata', () async {
      final transport = _FakeTransport()
        ..addJson(
          _indexUri,
          _page(<Map<String, Object?>>[
            _entry(bundleId: 'com.example.alpha', name: 'Alpha Notes'),
            _entry(
              bundleId: 'com.example.beta',
              name: 'Beta',
              description: 'An ALPHA utility',
              sha256: _shaB,
            ),
            _entry(
              bundleId: 'com.example.gamma',
              name: 'Gamma',
              publisher: 'ALPINE',
            ),
          ]),
        );
      final index = _index(transport);

      final page = await index.search(query: 'aLpHa');

      expect(page.ok, isTrue);
      expect(page.entries.map((row) => row.entry.bundleId), <String>[
        'com.example.alpha',
        'com.example.beta',
      ]);
      expect(page.usedCache, isFalse);

      final publisher = await index.search(query: 'alpine');
      expect(publisher.entries.single.entry.bundleId, 'com.example.gamma');
      expect(publisher.usedCache, isTrue);
      expect(transport.requests, <Uri>[_indexUri]);
    });

    test('pagination is local, stable and does not refetch', () async {
      final transport = _FakeTransport()
        ..addJson(
          _indexUri,
          _page(<Map<String, Object?>>[
            _entry(bundleId: 'com.example.one', name: 'One'),
            _entry(bundleId: 'com.example.two', name: 'Two', sha256: _shaB),
            _entry(bundleId: 'com.example.three', name: 'Three'),
          ]),
        );
      final index = _index(transport);

      final first = await index.search(offset: 1, limit: 1);
      expect(first.entries.single.entry.bundleId, 'com.example.two');
      expect(first.total, 3);
      expect(first.offset, 1);
      expect(first.nextOffset, 2);

      final second = await index.search(offset: 2, limit: 1);
      expect(second.entries.single.entry.bundleId, 'com.example.three');
      expect(second.nextOffset, isNull);
      expect(second.usedCache, isTrue);
      expect(transport.requests, <Uri>[_indexUri]);
    });

    test('rejects invalid local pagination before any HTTP', () async {
      final transport = _FakeTransport();
      final index = _index(transport);

      for (final page in <Future<PluginMarketIndexPage>>[
        index.search(offset: -1),
        index.search(limit: 0),
        index.search(limit: 101),
      ]) {
        final result = await page;
        expect(result.ok, isFalse);
        expect(result.issue?.code, PluginMarketIndexIssueCode.invalidQuery);
        expect(result.entries, isEmpty);
      }
      expect(transport.requests, isEmpty);
    });
  });

  group('bounded same-origin pagination', () {
    test(
      'follows relative next links and aggregates entries in order',
      () async {
        final nextUri = Uri.parse(
          'https://market.example/catalog/page2.json?cursor=two',
        );
        final transport = _FakeTransport()
          ..addJson(
            _indexUri,
            _page(<Map<String, Object?>>[
              _entry(bundleId: 'com.example.one', name: 'One'),
            ], next: 'page2.json?cursor=two'),
          )
          ..addJson(
            nextUri,
            _page(<Map<String, Object?>>[
              _entry(
                bundleId: 'com.example.two',
                name: 'Two',
                source: 'two.jingyu-plugin',
                sha256: _shaB,
              ),
            ]),
          );

        final page = await _index(transport).search();

        expect(page.ok, isTrue, reason: page.issue?.message);
        expect(page.fetchedPages, 2);
        expect(page.entries.map((row) => row.entry.bundleId), <String>[
          'com.example.one',
          'com.example.two',
        ]);
        expect(
          page.entries[1].entry.sourceUri,
          Uri.parse('https://market.example/catalog/two.jingyu-plugin'),
        );
        expect(transport.requests, <Uri>[_indexUri, nextUri]);
      },
    );

    test('refuses a cross-origin next link before fetching it', () async {
      final crossOrigin = Uri.parse('https://other.example/page2.json');
      final transport = _FakeTransport()
        ..addJson(
          _indexUri,
          _page(<Map<String, Object?>>[], next: crossOrigin.toString()),
        );

      final page = await _index(transport).search();

      expect(page.ok, isFalse);
      expect(page.issue?.code, PluginMarketIndexIssueCode.crossOriginNext);
      expect(page.entries, isEmpty);
      expect(transport.requests, <Uri>[_indexUri]);
    });

    test(
      'detects pagination loops instead of following them forever',
      () async {
        final second = Uri.parse('https://market.example/catalog/second.json');
        final transport = _FakeTransport()
          ..addJson(
            _indexUri,
            _page(<Map<String, Object?>>[], next: 'second.json'),
          )
          ..addJson(
            second,
            _page(<Map<String, Object?>>[], next: _indexUri.toString()),
          );

        final page = await _index(transport).search();

        expect(page.ok, isFalse);
        expect(page.issue?.code, PluginMarketIndexIssueCode.invalidIndex);
        expect(page.issue?.message, contains('循环'));
        expect(transport.requests, <Uri>[_indexUri, second]);
      },
    );

    test('enforces the page count limit', () async {
      final transport = _FakeTransport()
        ..addJson(
          _indexUri,
          _page(<Map<String, Object?>>[], next: 'page2.json'),
        );
      final index = _index(
        transport,
        limits: const PluginMarketIndexLimits(maxPages: 1),
      );

      final page = await index.search();

      expect(page.ok, isFalse);
      expect(page.issue?.code, PluginMarketIndexIssueCode.pageLimitExceeded);
      expect(transport.requests, <Uri>[_indexUri]);
    });

    test('enforces the entry limit across page boundaries', () async {
      final second = Uri.parse('https://market.example/catalog/second.json');
      final transport = _FakeTransport()
        ..addJson(
          _indexUri,
          _page(<Map<String, Object?>>[_entry()], next: 'second.json'),
        )
        ..addJson(
          second,
          _page(<Map<String, Object?>>[
            _entry(bundleId: 'com.example.other', sha256: _shaB),
          ]),
        );
      final index = _index(
        transport,
        limits: const PluginMarketIndexLimits(maxEntries: 1),
      );

      final page = await index.search();

      expect(page.ok, isFalse);
      expect(page.issue?.code, PluginMarketIndexIssueCode.entryLimitExceeded);
      expect(page.entries, isEmpty);
    });

    test(
      'rejects duplicate bundle ids across pages case-insensitively',
      () async {
        final second = Uri.parse('https://market.example/catalog/second.json');
        final transport = _FakeTransport()
          ..addJson(
            _indexUri,
            _page(<Map<String, Object?>>[
              _entry(bundleId: 'com.example.same'),
            ], next: 'second.json'),
          )
          ..addJson(
            second,
            _page(<Map<String, Object?>>[
              _entry(bundleId: 'COM.EXAMPLE.SAME', sha256: _shaB),
            ]),
          );

        final page = await _index(transport).search();

        expect(page.ok, isFalse);
        expect(page.issue?.code, PluginMarketIndexIssueCode.invalidIndex);
        expect(page.entries, isEmpty);
      },
    );
  });

  group('fail-closed parsing and IO', () {
    test(
      'rejects malformed and schema-invalid documents without partial rows',
      () async {
        final invalidDocuments = <Object?>[
          <Object?>[],
          _page(<Map<String, Object?>>[])..['extra'] = true,
          _page(<Map<String, Object?>>[])..['schemaVersion'] = 2,
          _page(<Map<String, Object?>>[_entry()..['extra'] = true]),
          _page(<Map<String, Object?>>[_entry(version: '1.0')]),
          _page(<Map<String, Object?>>[_entry(sha256: 'A' * 64)]),
          _page(<Map<String, Object?>>[
            _entry(engines: <String, Object?>{'jingyu': 'not semver'}),
          ]),
          _page(<Map<String, Object?>>[
            _entry(platforms: <String>['ios']),
          ]),
          _page(<Map<String, Object?>>[
            _entry(source: 'https://user:password@market.example/demo.zip'),
          ]),
        ];

        for (final document in invalidDocuments) {
          final transport = _FakeTransport()..addJson(_indexUri, document);
          final page = await _index(transport).search();
          expect(
            page.ok,
            isFalse,
            reason: 'Accepted invalid document: $document',
          );
          expect(page.issue?.code, PluginMarketIndexIssueCode.invalidIndex);
          expect(page.entries, isEmpty);
        }

        for (final bytes in <Uint8List>[
          Uint8List.fromList(<int>[0xff]),
          Uint8List.fromList(utf8.encode('{')),
        ]) {
          final transport = _FakeTransport()
            ..responses[_indexUri.toString()] = PluginHttpResponse(
              statusCode: 200,
              bytes: bytes,
            );
          final page = await _index(transport).search();
          expect(page.ok, isFalse);
          expect(page.issue?.code, PluginMarketIndexIssueCode.invalidIndex);
          expect(page.entries, isEmpty);
        }
      },
    );

    test(
      'rejects source queries and redacts transport exception details',
      () async {
        final sourceTransport = _FakeTransport()
          ..addJson(
            _indexUri,
            _page(<Map<String, Object?>>[
              _entry(
                source:
                    'https://market.example/demo.jingyu-plugin?token=secret',
              ),
            ]),
          );
        final source = await _index(sourceTransport).search();
        expect(source.ok, isFalse);
        expect(source.issue?.code, PluginMarketIndexIssueCode.invalidIndex);
        expect(source.issue.toString(), isNot(contains('secret')));

        final secretIndex = Uri.parse(
          'https://market.example/index.json?token=secret',
        );
        final failedTransport = _FakeTransport();
        final failed = await _index(failedTransport, uri: secretIndex).search();
        expect(failed.ok, isFalse);
        expect(failed.issue?.code, PluginMarketIndexIssueCode.transportFailure);
        expect(failed.issue?.message, contains('StateError'));
        expect(failed.issue.toString(), isNot(contains('secret')));
      },
    );

    test('enforces decoded JSON depth and string limits', () async {
      final deepTransport = _FakeTransport()
        ..addJson(_indexUri, _page(<Map<String, Object?>>[_entry()]));
      final deep = await _index(
        deepTransport,
        limits: const PluginMarketIndexLimits(maxJsonDepth: 3),
      ).search();
      expect(deep.ok, isFalse);
      expect(deep.issue?.code, PluginMarketIndexIssueCode.invalidIndex);
      expect(deep.issue?.message, contains('深度'));

      final stringTransport = _FakeTransport()
        ..addJson(_indexUri, _page(<Map<String, Object?>>[_entry()]));
      final longString = await _index(
        stringTransport,
        limits: const PluginMarketIndexLimits(maxStringLength: 8),
      ).search();
      expect(longString.ok, isFalse);
      expect(longString.issue?.code, PluginMarketIndexIssueCode.invalidIndex);
      expect(longString.issue?.message, contains('字符串'));
    });

    test(
      'checks actual response bytes even if transport ignores maxBytes',
      () async {
        final transport = _FakeTransport()
          ..responses[_indexUri.toString()] = PluginHttpResponse(
            statusCode: 200,
            bytes: Uint8List(33),
          );
        final index = _index(
          transport,
          limits: const PluginMarketIndexLimits(maxPageBytes: 32),
        );

        final page = await index.search();

        expect(page.ok, isFalse);
        expect(page.issue?.code, PluginMarketIndexIssueCode.responseTooLarge);
        expect(page.entries, isEmpty);
        expect(transport.requestedMaxBytes, <int>[32]);
      },
    );

    test('bounds total bytes across pages', () async {
      final second = Uri.parse('https://market.example/catalog/second.json');
      final transport = _FakeTransport()
        ..addJson(
          _indexUri,
          _page(<Map<String, Object?>>[], next: 'second.json'),
        )
        ..addJson(second, _page(<Map<String, Object?>>[]));
      final totalBytes =
          transport.responses[_indexUri.toString()]!.bytes.length +
          transport.responses[second.toString()]!.bytes.length;
      final index = _index(
        transport,
        limits: PluginMarketIndexLimits(maxTotalBytes: totalBytes - 1),
      );

      final page = await index.search();

      expect(page.ok, isFalse);
      expect(page.issue?.code, PluginMarketIndexIssueCode.responseTooLarge);
      expect(page.entries, isEmpty);
    });

    test(
      'maps HTTP and transport failures to structured diagnostics',
      () async {
        final httpTransport = _FakeTransport()
          ..addJson(_indexUri, <String, Object?>{}, statusCode: 503);
        final http = await _index(httpTransport).search();
        expect(http.ok, isFalse);
        expect(http.issue?.code, PluginMarketIndexIssueCode.httpFailure);
        expect(http.entries, isEmpty);

        final failedTransport = _FakeTransport();
        final failed = await _index(failedTransport).search();
        expect(failed.ok, isFalse);
        expect(failed.issue?.code, PluginMarketIndexIssueCode.transportFailure);
        expect(failed.entries, isEmpty);
      },
    );

    test(
      'a bad later page discards both partial and previously cached data',
      () async {
        final second = Uri.parse('https://market.example/catalog/second.json');
        final transport = _FakeTransport()
          ..addJson(_indexUri, _page(<Map<String, Object?>>[_entry()]));
        final index = _index(transport);
        expect((await index.search()).ok, isTrue);

        transport.addJson(
          _indexUri,
          _page(<Map<String, Object?>>[_entry()], next: 'second.json'),
        );
        transport.addJson(
          second,
          _page(<Map<String, Object?>>[_entry()..['sha256'] = 'bad']),
        );
        final refreshed = await index.search(refresh: true);
        expect(refreshed.ok, isFalse);
        expect(refreshed.entries, isEmpty);

        transport.responses.remove(_indexUri.toString());
        final afterFailure = await index.search();
        expect(afterFailure.ok, isFalse);
        expect(
          afterFailure.issue?.code,
          PluginMarketIndexIssueCode.transportFailure,
        );
        expect(afterFailure.entries, isEmpty);
      },
    );

    test('a slower old refresh cannot overwrite the newer cache', () async {
      final oldResponse = Completer<PluginHttpResponse>();
      final newResponse = Completer<PluginHttpResponse>();
      final transport = _FakeTransport();
      transport.onGetAsync = (uri) {
        return transport.requests.length == 1
            ? oldResponse.future
            : newResponse.future;
      };
      final index = _index(transport);

      PluginHttpResponse response(String bundleId) {
        return PluginHttpResponse(
          statusCode: 200,
          bytes: _bytes(
            _page(<Map<String, Object?>>[_entry(bundleId: bundleId)]),
          ),
        );
      }

      final oldSearch = index.search(refresh: true);
      final newSearch = index.search(refresh: true);
      expect(transport.requests, hasLength(2));

      newResponse.complete(response('com.example.new'));
      final newer = await newSearch;
      expect(newer.ok, isTrue);
      expect(newer.entries.single.entry.bundleId, 'com.example.new');

      oldResponse.complete(response('com.example.old'));
      final older = await oldSearch;
      expect(older.ok, isTrue);
      expect(older.entries.single.entry.bundleId, 'com.example.old');

      final cached = await index.search();
      expect(cached.ok, isTrue);
      expect(cached.usedCache, isTrue);
      expect(cached.entries.single.entry.bundleId, 'com.example.new');
      expect(transport.requests, hasLength(2));
    });

    test(
      'cancellation is cooperative and never publishes partial data',
      () async {
        final cancelledBefore = PluginOperationCancellation()..cancel();
        final firstTransport = _FakeTransport();
        final first = await _index(
          firstTransport,
        ).search(cancellation: cancelledBefore);
        expect(first.ok, isFalse);
        expect(first.issue?.code, PluginMarketIndexIssueCode.cancelled);
        expect(firstTransport.requests, isEmpty);

        final cancellation = PluginOperationCancellation();
        final transport = _FakeTransport()
          ..addJson(_indexUri, _page(<Map<String, Object?>>[_entry()]))
          ..onGet = ((_) => cancellation.cancel());
        final page = await _index(transport).search(cancellation: cancellation);
        expect(page.ok, isFalse);
        expect(page.issue?.code, PluginMarketIndexIssueCode.cancelled);
        expect(page.entries, isEmpty);
      },
    );
  });

  group('installed state and compatibility projection', () {
    test(
      'reports all real states without filtering incompatible rows',
      () async {
        final entries = <Map<String, Object?>>[
          _entry(bundleId: 'com.example.available', version: '1.0.0'),
          _entry(bundleId: 'com.example.installed', version: '1.2.0'),
          _entry(bundleId: 'com.example.update', version: '2.0.0'),
          _entry(bundleId: 'com.example.newer', version: '1.0.0'),
          _entry(
            bundleId: 'com.example.incompatible',
            engines: <String, Object?>{'jingyu': '>=0.2.0'},
          ),
          _entry(
            bundleId: 'com.example.unsupported',
            platforms: <String>['windows'],
          ),
        ];
        final transport = _FakeTransport()..addJson(_indexUri, _page(entries));
        final installed = <InstalledPluginBundle>[
          _installed('COM.EXAMPLE.INSTALLED', '1.2.0'),
          _installed('com.example.update', '1.2.0'),
          _installed('com.example.newer', '2.0.0'),
        ];

        final page = await _index(
          transport,
        ).search(installed: installed, limit: 10);

        expect(page.ok, isTrue, reason: page.issue?.message);
        expect(page.total, 6);
        final rows = <String, PluginMarketIndexListing>{
          for (final row in page.entries) row.entry.bundleId: row,
        };
        expect(
          rows['com.example.available']?.status,
          PluginMarketIndexStatus.available,
        );
        expect(
          rows['com.example.installed']?.status,
          PluginMarketIndexStatus.installed,
        );
        expect(
          rows['com.example.update']?.status,
          PluginMarketIndexStatus.updateAvailable,
        );
        expect(
          rows['com.example.newer']?.status,
          PluginMarketIndexStatus.installedNewer,
        );
        expect(
          rows['com.example.incompatible']?.status,
          PluginMarketIndexStatus.incompatible,
        );
        expect(
          rows['com.example.unsupported']?.status,
          PluginMarketIndexStatus.unsupportedPlatform,
        );
        expect(rows['com.example.available']?.canInstall, isTrue);
        expect(rows['com.example.update']?.canInstall, isTrue);
        expect(rows['com.example.installed']?.canInstall, isFalse);
        expect(rows['com.example.newer']?.canInstall, isFalse);
        expect(rows['com.example.incompatible']?.canInstall, isFalse);
        expect(rows['com.example.unsupported']?.canInstall, isFalse);
        expect(rows['com.example.installed']?.installed, same(installed[0]));
        expect(
          rows['com.example.incompatible']?.compatibility.allowed,
          isFalse,
        );
        expect(
          rows['com.example.incompatible']?.diagnostics.join('\n'),
          contains('>=0.2.0'),
        );
        expect(
          rows['com.example.unsupported']?.diagnostics.join('\n'),
          contains('平台'),
        );
        expect(
          () => rows['com.example.available']!.diagnostics.add('bad'),
          throwsUnsupportedError,
        );
      },
    );

    test(
      'uses SemVer precedence including prerelease and build metadata',
      () async {
        final transport = _FakeTransport()
          ..addJson(
            _indexUri,
            _page(<Map<String, Object?>>[
              _entry(bundleId: 'com.example.build', version: '1.0.0+build2'),
              _entry(
                bundleId: 'com.example.prerelease',
                version: '1.0.0-alpha',
                sha256: _shaB,
              ),
            ]),
          );

        final page = await _index(transport).search(
          installed: <InstalledPluginBundle>[
            _installed('com.example.build', '1.0.0+build1'),
            _installed('com.example.prerelease', '1.0.0'),
          ],
        );

        expect(page.entries[0].status, PluginMarketIndexStatus.updateAvailable);
        expect(page.entries[1].status, PluginMarketIndexStatus.installedNewer);
      },
    );

    test(
      'an exact compatibility exemption admits only the declared pair',
      () async {
        final transport = _FakeTransport()
          ..addJson(
            _indexUri,
            _page(<Map<String, Object?>>[
              _entry(engines: <String, Object?>{'jingyu': '>=0.2.0'}),
            ]),
          );
        final index = _index(
          transport,
          compatibilityExemptions: <String, List<String>>{
            'com.example.demo@1.2.0': <String>['0.1.0'],
          },
        );

        final page = await index.search();

        expect(page.entries.single.status, PluginMarketIndexStatus.available);
        expect(page.entries.single.compatibility.exempted, isTrue);
        expect(page.entries.single.canInstall, isTrue);
      },
    );

    test(
      'same version with a different hash remains installed and diagnostic',
      () async {
        final transport = _FakeTransport()
          ..addJson(_indexUri, _page(<Map<String, Object?>>[_entry()]));

        final page = await _index(transport).search(
          installed: <InstalledPluginBundle>[
            _installed('com.example.demo', '1.2.0', sha256Hex: _shaB),
          ],
        );

        final row = page.entries.single;
        expect(row.status, PluginMarketIndexStatus.installed);
        expect(row.canInstall, isFalse);
        expect(row.diagnostics.join('\n'), contains('sha256'));
      },
    );

    test(
      'invalid installed snapshots fail closed instead of suggesting installs',
      () async {
        final transport = _FakeTransport()
          ..addJson(_indexUri, _page(<Map<String, Object?>>[_entry()]));
        final index = _index(transport);
        expect((await index.search()).ok, isTrue);

        final invalidVersion = await index.search(
          installed: <InstalledPluginBundle>[
            _installed('com.example.demo', 'not-semver'),
          ],
        );
        expect(invalidVersion.ok, isFalse);
        expect(
          invalidVersion.issue?.code,
          PluginMarketIndexIssueCode.invalidInstalledState,
        );
        expect(invalidVersion.entries, isEmpty);

        final duplicate = await index.search(
          installed: <InstalledPluginBundle>[
            _installed('com.example.demo', '1.0.0'),
            _installed('COM.EXAMPLE.DEMO', '2.0.0'),
          ],
        );
        expect(duplicate.ok, isFalse);
        expect(
          duplicate.issue?.code,
          PluginMarketIndexIssueCode.invalidInstalledState,
        );
        expect(duplicate.entries, isEmpty);
        expect(transport.requests, <Uri>[_indexUri]);
      },
    );

    test('an invalid host runtime cannot produce an installable row', () async {
      final transport = _FakeTransport()
        ..addJson(_indexUri, _page(<Map<String, Object?>>[_entry()]));

      final page = await _index(
        transport,
        runtimeVersion: 'not-semver',
      ).search();

      expect(page.ok, isTrue);
      expect(page.entries.single.status, PluginMarketIndexStatus.incompatible);
      expect(page.entries.single.canInstall, isFalse);
      expect(
        page.entries.single.diagnostics.join('\n'),
        contains('not-semver'),
      );
    });
  });
}
