import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_net_guard/jingyu_net_guard.dart';
import 'package:jingyu_plugin_runtime/plugin_ecosystem_io.dart';
import 'package:jingyu_plugin_runtime/src/plugin_loader.dart';
import 'package:test/test.dart';

const _commit = '0123456789abcdef0123456789abcdef01234567';

Future<Result<CheckedUrl>> _allowLoopback(String raw) async => Ok(
  CheckedUrl(
    uri: Uri.parse(raw),
    addresses: <InternetAddress>[InternetAddress.loopbackIPv4],
  ),
);

IoPluginHttpTransport _loopbackTransport({int maxRedirects = 3}) =>
    IoPluginHttpTransport(maxRedirects: maxRedirects, checker: _allowLoopback);

Map<String, Object?> _manifest() => <String, Object?>{
  'id': 'com.example.io',
  'name': 'IO demo',
  'version': '1.0.0',
  'apiVersion': 1,
  'type': 'bundle',
  'plugins': <Object?>[
    <String, Object?>{
      'id': 'com.example.io.main',
      'runtime': 'webview',
      'entry': 'index.html',
      'network': 'deny',
    },
  ],
  'platforms': <String>['android'],
};

Map<String, List<int>> _packageFiles() => <String, List<int>>{
  'plugin.json': utf8.encode(jsonEncode(_manifest())),
  'index.html': utf8.encode('<html>io</html>'),
};

Uint8List _zipBytes() {
  final files = _packageFiles();
  return buildPluginPackage(
    manifest: _manifest(),
    files: <String, List<int>>{'index.html': files['index.html']!},
  ).bytes;
}

void _writeString(Uint8List target, int offset, int length, String value) {
  final bytes = utf8.encode(value);
  if (bytes.length > length) throw ArgumentError('tar test field too long');
  target.setRange(offset, offset + bytes.length, bytes);
}

void _writeOctal(Uint8List target, int offset, int length, int value) {
  final text = value.toRadixString(8).padLeft(length - 1, '0');
  _writeString(target, offset, length, '$text\x00');
}

List<int> _tarEntry(
  String path,
  List<int> bytes, {
  String type = '0',
  String? linkName,
}) {
  final header = Uint8List(512);
  _writeString(header, 0, 100, path);
  _writeOctal(header, 100, 8, 420);
  _writeOctal(header, 108, 8, 0);
  _writeOctal(header, 116, 8, 0);
  _writeOctal(header, 124, 12, bytes.length);
  _writeOctal(header, 136, 12, 0);
  header.fillRange(148, 156, 32);
  _writeString(header, 156, 1, type);
  if (linkName != null) _writeString(header, 157, 100, linkName);
  _writeString(header, 257, 6, 'ustar');
  _writeString(header, 263, 2, '00');
  final checksum = header.fold<int>(0, (sum, byte) => sum + byte);
  final checksumText = checksum.toRadixString(8).padLeft(6, '0');
  _writeString(header, 148, 8, '$checksumText\x00 ');
  final paddedLength = (bytes.length + 511) ~/ 512 * 512;
  return <int>[
    ...header,
    ...bytes,
    ...List<int>.filled(paddedLength - bytes.length, 0),
  ];
}

Uint8List _tar(Map<String, List<int>> files) {
  return Uint8List.fromList(<int>[
    for (final entry in files.entries) ..._tarEntry(entry.key, entry.value),
    ...List<int>.filled(1024, 0),
  ]);
}

Future<void> _writeFiles(Directory root, Map<String, List<int>> files) async {
  for (final entry in files.entries) {
    final file = File('${root.path}${Platform.pathSeparator}${entry.key}');
    await file.parent.create(recursive: true);
    await file.writeAsBytes(entry.value, flush: true);
  }
}

final class _FakeHttpTransport implements PluginHttpTransport {
  _FakeHttpTransport(this.responses);

  final List<PluginHttpResponse> responses;
  final List<Uri> uris = <Uri>[];
  final List<int> maxBytes = <int>[];

  @override
  Future<PluginHttpResponse> get(
    Uri uri, {
    required int maxBytes,
    PluginOperationCancellation? cancellation,
  }) async {
    uris.add(uri);
    this.maxBytes.add(maxBytes);
    return responses.removeAt(0);
  }
}

final class _ProcessCall {
  _ProcessCall(
    this.arguments,
    this.environment, {
    required this.includeParentEnvironment,
    required this.maxOutputBytes,
  });

  final List<String> arguments;
  final Map<String, String> environment;
  final bool includeParentEnvironment;
  final int maxOutputBytes;
}

final class _FakeProcessRunner implements PluginProcessRunner {
  Future<PluginProcessResult> Function(
    List<String> arguments,
    PluginOperationCancellation? cancellation,
  )?
  onRun;
  final List<_ProcessCall> calls = <_ProcessCall>[];

  @override
  Future<PluginProcessResult> run(
    String executable,
    List<String> arguments, {
    Map<String, String> environment = const <String, String>{},
    int maxOutputBytes = 64 * 1024,
    PluginOperationCancellation? cancellation,
    bool includeParentEnvironment = false,
  }) async {
    calls.add(
      _ProcessCall(
        arguments,
        environment,
        includeParentEnvironment: includeParentEnvironment,
        maxOutputBytes: maxOutputBytes,
      ),
    );
    final handler = onRun;
    if (handler == null) {
      return const PluginProcessResult(exitCode: 1, stdout: '', stderr: '');
    }
    return handler(arguments, cancellation);
  }
}

Future<PluginProcessResult> _gitArchiveResponse(
  List<String> arguments,
  Uint8List tarBytes, {
  String resolvedCommit = _commit,
}) async {
  if (arguments.contains('rev-parse')) {
    return PluginProcessResult(
      exitCode: 0,
      stdout: '$resolvedCommit\n',
      stderr: '',
    );
  }
  if (arguments.contains('archive')) {
    return PluginProcessResult(
      exitCode: 0,
      stdout: '',
      stderr: '',
      stdoutBytes: tarBytes,
    );
  }
  return const PluginProcessResult(exitCode: 0, stdout: '', stderr: '');
}

void main() {
  late Directory temp;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('plugin_ecosystem_io_test_');
  });

  tearDown(() async {
    if (await temp.exists()) await temp.delete(recursive: true);
  });

  group('local and remote packages', () {
    test(
      'local package reads bounded bytes and verifies an optional hash',
      () async {
        final bytes = _zipBytes();
        final file = File('${temp.path}/demo.jingyu-plugin');
        await file.writeAsBytes(bytes);
        final reader = IoPluginSourceReader();

        final result = await reader.read(
          PluginInstallationSource.localPackage(
            file.uri,
            expectedSha256Hex: sha256.convert(bytes).toString(),
          ),
        );

        expect(result.ok, isTrue, reason: '${result.issue}');
        expect(result.bytes, bytes);
      },
    );

    test('local package hash mismatch is an integrity failure', () async {
      final file = File('${temp.path}/demo.jingyu-plugin')
        ..writeAsBytesSync(_zipBytes());
      final reader = IoPluginSourceReader();

      final result = await reader.read(
        PluginInstallationSource.localPackage(
          file.uri,
          expectedSha256Hex: '0' * 64,
        ),
      );

      expect(result.ok, isFalse);
      expect(result.issue?.code, PluginInstallationIssueCode.integrityMismatch);
    });

    test(
      'local package is rejected before reading past the byte limit',
      () async {
        final bytes = _zipBytes();
        final file = File('${temp.path}/demo.jingyu-plugin')
          ..writeAsBytesSync(bytes);
        final reader = IoPluginSourceReader(
          limits: PluginIoLimits(maxPackageBytes: bytes.length - 1),
        );

        final result = await reader.read(
          PluginInstallationSource.localPackage(file.uri),
        );

        expect(result.ok, isFalse);
        expect(result.issue?.code, PluginInstallationIssueCode.tooLarge);
      },
    );

    test(
      'remote package uses shared transport limit and required hash',
      () async {
        final bytes = _zipBytes();
        final digest = sha256.convert(bytes).toString();
        final http = _FakeHttpTransport(<PluginHttpResponse>[
          PluginHttpResponse(statusCode: 200, bytes: bytes),
        ]);
        const limits = PluginIoLimits(maxPackageBytes: 4096);
        final reader = IoPluginSourceReader(
          httpTransport: http,
          limits: limits,
        );
        final uri = Uri.parse('https://example.invalid/demo.jingyu-plugin');

        final result = await reader.read(
          PluginInstallationSource.remotePackage(
            uri,
            expectedSha256Hex: digest,
          ),
        );

        expect(result.ok, isTrue, reason: '${result.issue}');
        expect(result.bytes, bytes);
        expect(http.uris, <Uri>[uri]);
        expect(http.maxBytes, <int>[4096]);
      },
    );

    test('remote package hash mismatch cannot produce bytes', () async {
      final http = _FakeHttpTransport(<PluginHttpResponse>[
        PluginHttpResponse(statusCode: 200, bytes: _zipBytes()),
      ]);
      final reader = IoPluginSourceReader(httpTransport: http);

      final result = await reader.read(
        PluginInstallationSource.remotePackage(
          Uri.parse('https://example.invalid/demo.jingyu-plugin'),
          expectedSha256Hex: '0' * 64,
        ),
      );

      expect(result.ok, isFalse);
      expect(result.bytes, isNull);
      expect(result.issue?.code, PluginInstallationIssueCode.integrityMismatch);
    });

    test('remote non-success status is a structured HTTP failure', () async {
      final http = _FakeHttpTransport(<PluginHttpResponse>[
        PluginHttpResponse(
          statusCode: 404,
          bytes: utf8.encode('private response body'),
        ),
      ]);
      final reader = IoPluginSourceReader(httpTransport: http);

      final result = await reader.read(
        PluginInstallationSource.remotePackage(
          Uri.parse('https://example.invalid/demo.jingyu-plugin'),
          expectedSha256Hex: '0' * 64,
        ),
      );

      expect(result.ok, isFalse);
      expect(result.issue?.code, PluginInstallationIssueCode.httpFailure);
      expect(result.issue?.message, isNot(contains('private response body')));
      expect(http.uris, hasLength(1));
    });

    test(
      'remote URL credentials and query are rejected before transport',
      () async {
        final http = _FakeHttpTransport(<PluginHttpResponse>[]);
        final reader = IoPluginSourceReader(httpTransport: http);

        final result = await reader.read(
          PluginInstallationSource.remotePackage(
            Uri.parse(
              'https://user:secret@example.invalid/demo.jingyu-plugin?token=secret',
            ),
            expectedSha256Hex: '0' * 64,
          ),
        );

        expect(result.ok, isFalse);
        expect(result.issue?.code, PluginInstallationIssueCode.invalidSource);
        expect(result.issue?.message, isNot(contains('token=secret')));
        expect(http.uris, isEmpty);
      },
    );
  });

  group('directory packages', () {
    test(
      'directory builds a deterministic package accepted by real loader',
      () async {
        final root = await Directory('${temp.path}/plugin').create();
        await _writeFiles(root, _packageFiles());
        final reader = IoPluginSourceReader();

        final result = await reader.read(
          PluginInstallationSource.localDirectory(root.uri),
        );

        expect(result.ok, isTrue, reason: '${result.issue}');
        final loaded = loadPluginBundle(result.bytes!, platform: 'android');
        expect(loaded.ok, isTrue, reason: '${loaded.issues}');
        expect(loaded.bundle?.bundle.id, 'com.example.io');
      },
    );

    test('directory enforces file count before package construction', () async {
      final root = await Directory('${temp.path}/plugin').create();
      await _writeFiles(root, _packageFiles());
      final reader = IoPluginSourceReader(
        limits: const PluginIoLimits(maxEntries: 1),
      );

      final result = await reader.read(
        PluginInstallationSource.localDirectory(root.uri),
      );

      expect(result.ok, isFalse);
      expect(result.issue?.code, PluginInstallationIssueCode.tooManyEntries);
    });

    test('non-file directory URI is rejected without IO', () async {
      final http = _FakeHttpTransport(<PluginHttpResponse>[]);
      final reader = IoPluginSourceReader(httpTransport: http);

      final result = await reader.read(
        PluginInstallationSource.localDirectory(
          Uri.parse('https://example.invalid/plugin'),
        ),
      );

      expect(result.ok, isFalse);
      expect(result.issue?.code, PluginInstallationIssueCode.invalidSource);
      expect(http.uris, isEmpty);
    });
  });

  group('tar and tar.gz packages', () {
    test(
      'plain tar with a fixed hash becomes an inspectable package',
      () async {
        final archive = _tar(_packageFiles());
        final file = File('${temp.path}/plugin.tar')..writeAsBytesSync(archive);
        final reader = IoPluginSourceReader();

        final result = await reader.read(
          PluginInstallationSource.tarball(
            file.uri,
            expectedSha256Hex: sha256.convert(archive).toString(),
          ),
        );

        expect(result.ok, isTrue, reason: '${result.issue}');
        final loaded = loadPluginBundle(result.bytes!, platform: 'android');
        expect(loaded.ok, isTrue, reason: '${loaded.issues}');
      },
    );

    test('gzip tar and one repository root directory are supported', () async {
      final files = <String, List<int>>{
        for (final entry in _packageFiles().entries)
          'repository-main/${entry.key}': entry.value,
      };
      final archive = Uint8List.fromList(gzip.encode(_tar(files)));
      final file = File('${temp.path}/plugin.tar.gz')
        ..writeAsBytesSync(archive);
      final reader = IoPluginSourceReader();

      final result = await reader.read(
        PluginInstallationSource.tarball(
          file.uri,
          expectedSha256Hex: sha256.convert(archive).toString(),
        ),
      );

      expect(result.ok, isTrue, reason: '${result.issue}');
      final loaded = loadPluginBundle(result.bytes!, platform: 'android');
      expect(loaded.ok, isTrue, reason: '${loaded.issues}');
    });

    test('tar hash is checked before attempting decompression', () async {
      final file = File('${temp.path}/plugin.tar.gz')
        ..writeAsBytesSync(<int>[31, 139, 1, 2, 3]);
      final reader = IoPluginSourceReader();

      final result = await reader.read(
        PluginInstallationSource.tarball(file.uri, expectedSha256Hex: '0' * 64),
      );

      expect(result.ok, isFalse);
      expect(result.issue?.code, PluginInstallationIssueCode.integrityMismatch);
    });

    test('tar traversal path is rejected', () async {
      final archive = _tar(<String, List<int>>{
        '../plugin.json': _packageFiles()['plugin.json']!,
      });
      final file = File('${temp.path}/plugin.tar')..writeAsBytesSync(archive);
      final reader = IoPluginSourceReader();

      final result = await reader.read(
        PluginInstallationSource.tarball(
          file.uri,
          expectedSha256Hex: sha256.convert(archive).toString(),
        ),
      );

      expect(result.ok, isFalse);
      expect(result.issue?.code, PluginInstallationIssueCode.unsafePath);
    });

    test('tar symbolic links are rejected instead of followed', () async {
      final archive = Uint8List.fromList(<int>[
        ..._tarEntry(
          'plugin.json',
          <int>[],
          type: '2',
          linkName: '../../outside',
        ),
        ...List<int>.filled(1024, 0),
      ]);
      final file = File('${temp.path}/plugin.tar')..writeAsBytesSync(archive);
      final reader = IoPluginSourceReader();

      final result = await reader.read(
        PluginInstallationSource.tarball(
          file.uri,
          expectedSha256Hex: sha256.convert(archive).toString(),
        ),
      );

      expect(result.ok, isFalse);
      expect(result.issue?.code, PluginInstallationIssueCode.unsafePath);
    });

    test('remote tar uses the same transport and hash boundary', () async {
      final archive = _tar(_packageFiles());
      final http = _FakeHttpTransport(<PluginHttpResponse>[
        PluginHttpResponse(statusCode: 200, bytes: archive),
      ]);
      final reader = IoPluginSourceReader(httpTransport: http);
      final uri = Uri.parse('https://example.invalid/plugin.tar');

      final result = await reader.read(
        PluginInstallationSource.tarball(
          uri,
          expectedSha256Hex: sha256.convert(archive).toString(),
        ),
      );

      expect(result.ok, isTrue, reason: '${result.issue}');
      expect(http.uris, <Uri>[uri]);
    });
  });

  group('Git source', () {
    test(
      'local file Git resolves and verifies commit then reads only that tree',
      () async {
        final archive = _tar(_packageFiles());
        final runner = _FakeProcessRunner()
          ..onRun = ((arguments, cancellation) =>
              _gitArchiveResponse(arguments, archive));
        final reader = IoPluginSourceReader(
          processRunner: runner,
          platformName: 'windows',
        );

        final result = await reader.read(
          PluginInstallationSource.git(
            Directory('${temp.path}/repository').uri,
            ref: 'refs/heads/main',
            expectedCommit: _commit,
          ),
        );

        expect(result.ok, isTrue, reason: '${result.issue}');
        expect(result.resolvedCommit, _commit);
        expect(runner.calls, hasLength(4));
        final clone = runner.calls[0];
        expect(clone.arguments, contains('--depth=1'));
        expect(clone.arguments, contains('--single-branch'));
        expect(clone.arguments, contains('--filter=blob:none'));
        final fetch = runner.calls[1];
        expect(fetch.arguments, contains('fetch'));
        expect(fetch.arguments, contains('--depth=1'));
        expect(fetch.arguments, contains('--filter=blob:none'));
        expect(fetch.arguments, contains('refs/heads/main'));
        final revision = runner.calls[2];
        expect(revision.arguments, contains('rev-parse'));
        expect(revision.arguments, contains('FETCH_HEAD^{commit}'));
        final archiveCall = runner.calls[3];
        expect(archiveCall.arguments, contains('archive'));
        expect(
          archiveCall.arguments.any(
            (argument) => argument.startsWith('--output='),
          ),
          isFalse,
        );
        expect(archiveCall.maxOutputBytes, 64 * 1024 * 1024);
        for (final call in runner.calls) {
          expect(call.includeParentEnvironment, isFalse);
          expect(call.arguments, contains('credential.helper='));
          expect(call.environment.containsKey('GIT_ASKPASS'), isFalse);
          expect(call.environment.containsKey('SSH_ASKPASS'), isFalse);
          expect(call.environment['GIT_TERMINAL_PROMPT'], '0');
          expect(call.environment['GCM_INTERACTIVE'], 'Never');
          expect(call.environment['GIT_CONFIG_NOSYSTEM'], '1');
          expect(call.environment['GIT_CONFIG_GLOBAL'], isNotEmpty);
          expect(call.environment['SSH_ASKPASS_REQUIRE'], 'never');
          expect(
            call.environment['GIT_SSH_COMMAND'],
            contains('BatchMode=yes'),
          );
        }
      },
    );

    test(
      'shallow ref fetch failure is explicit and stops before inspection',
      () async {
        final runner = _FakeProcessRunner()
          ..onRun = ((arguments, cancellation) async {
            if (arguments.contains('fetch')) {
              return const PluginProcessResult(
                exitCode: 128,
                stdout: '',
                stderr: 'server does not support wanted refs',
              );
            }
            return _gitArchiveResponse(arguments, _tar(_packageFiles()));
          });
        final reader = IoPluginSourceReader(
          processRunner: runner,
          platformName: 'windows',
        );

        final result = await reader.read(
          PluginInstallationSource.git(
            Directory('${temp.path}/repository').uri,
            ref: 'refs/heads/release',
            expectedCommit: _commit,
          ),
        );

        expect(result.ok, isFalse);
        expect(result.issue?.code, PluginInstallationIssueCode.gitFailed);
        expect(runner.calls, hasLength(2));
        expect(
          runner.calls.any((call) => call.arguments.contains('rev-parse')),
          isFalse,
        );
        expect(
          runner.calls.any((call) => call.arguments.contains('archive')),
          isFalse,
        );
      },
    );

    test(
      'remote HTTP(S) and SSH Git sources are unsupported before spawning',
      () async {
        final runner = _FakeProcessRunner();
        final reader = IoPluginSourceReader(
          processRunner: runner,
          platformName: 'windows',
        );

        for (final source in <String>[
          'https://example.invalid/repository.git',
          'http://example.invalid/repository.git',
          'ssh://git@example.invalid/repository.git',
          'git://example.invalid/repository.git',
        ]) {
          final result = await reader.read(
            PluginInstallationSource.git(Uri.parse(source)),
          );

          expect(result.ok, isFalse, reason: source);
          expect(
            result.issue?.code,
            PluginInstallationIssueCode.gitUnsupported,
            reason: source,
          );
          expect(result.issue?.message, contains('Remote Git'), reason: source);
          expect(result.issue?.message, isNot(contains('example.invalid')));
        }
        expect(runner.calls, isEmpty);
      },
    );

    test('an explicitly provided ref is resolved and then compared', () async {
      const branchCommit = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
      final runner = _FakeProcessRunner()
        ..onRun = ((arguments, cancellation) => _gitArchiveResponse(
          arguments,
          _tar(_packageFiles()),
          resolvedCommit: branchCommit,
        ));
      final reader = IoPluginSourceReader(
        processRunner: runner,
        platformName: 'windows',
      );

      final result = await reader.read(
        PluginInstallationSource.git(
          Directory('${temp.path}/repository').uri,
          ref: 'refs/heads/release',
          expectedCommit: _commit,
        ),
      );

      expect(result.ok, isFalse);
      expect(result.issue?.code, PluginInstallationIssueCode.commitMismatch);
      expect(runner.calls, hasLength(3));
      expect(runner.calls[1].arguments, contains('fetch'));
      expect(runner.calls[2].arguments, contains('FETCH_HEAD^{commit}'));
    });

    test('resolved commit mismatch stops before archive', () async {
      final runner = _FakeProcessRunner()
        ..onRun = ((arguments, cancellation) => _gitArchiveResponse(
          arguments,
          _tar(_packageFiles()),
          resolvedCommit: 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
        ));
      final reader = IoPluginSourceReader(
        processRunner: runner,
        platformName: 'windows',
      );

      final result = await reader.read(
        PluginInstallationSource.git(
          Directory('${temp.path}/repository').uri,
          expectedCommit: _commit,
        ),
      );

      expect(result.ok, isFalse);
      expect(result.issue?.code, PluginInstallationIssueCode.commitMismatch);
      expect(runner.calls, hasLength(3));
      expect(runner.calls[1].arguments, contains('fetch'));
      expect(runner.calls[1].arguments, contains(_commit));
      expect(runner.calls[2].arguments, contains('FETCH_HEAD^{commit}'));
      expect(
        runner.calls.any((call) => call.arguments.contains('archive')),
        isFalse,
      );
    });

    test(
      'Android returns explicit unsupported diagnostic without spawning',
      () async {
        final runner = _FakeProcessRunner();
        final reader = IoPluginSourceReader(
          processRunner: runner,
          platformName: 'android',
        );

        final result = await reader.read(
          PluginInstallationSource.git(
            Uri.parse('https://example.invalid/repository.git'),
            expectedCommit: _commit,
          ),
        );

        expect(result.ok, isFalse);
        expect(result.issue?.code, PluginInstallationIssueCode.gitUnsupported);
        expect(result.issue?.message, contains('Android'));
        expect(runner.calls, isEmpty);
      },
    );

    test(
      'Git process failure omits sensitive stderr from diagnostics',
      () async {
        final runner = _FakeProcessRunner()
          ..onRun = ((arguments, cancellation) async =>
              const PluginProcessResult(
                exitCode: 128,
                stdout: '',
                stderr: 'https://user:secret@example.invalid/repo?token=secret',
              ));
        final reader = IoPluginSourceReader(
          processRunner: runner,
          platformName: 'windows',
        );

        final result = await reader.read(
          PluginInstallationSource.git(
            Directory('${temp.path}/repository').uri,
          ),
        );

        expect(result.ok, isFalse);
        expect(result.issue?.code, PluginInstallationIssueCode.gitFailed);
        expect(result.issue?.message, isNot(contains('user:secret')));
        expect(result.issue?.message, isNot(contains('token=secret')));
      },
    );

    test('cooperative cancellation stops Git before archive', () async {
      final cancellation = PluginOperationCancellation();
      final runner = _FakeProcessRunner()
        ..onRun = ((arguments, token) async {
          token?.cancel();
          return const PluginProcessResult(exitCode: 0, stdout: '', stderr: '');
        });
      final reader = IoPluginSourceReader(
        processRunner: runner,
        platformName: 'windows',
      );

      final result = await reader.read(
        PluginInstallationSource.git(Directory('${temp.path}/repository').uri),
        cancellation: cancellation,
      );

      expect(result.ok, isFalse);
      expect(result.issue?.code, PluginInstallationIssueCode.cancelled);
      expect(runner.calls, hasLength(1));
    });

    test(
      'real local Git repository resolves a pinned commit without credentials',
      () async {
        final repository = await Directory('${temp.path}/repository').create();
        await _writeFiles(repository, _packageFiles());
        Future<void> git(List<String> arguments) async {
          final result = await Process.run(
            'git',
            arguments,
            workingDirectory: repository.path,
            environment: const <String, String>{
              'GIT_TERMINAL_PROMPT': '0',
              'GCM_INTERACTIVE': 'Never',
            },
          );
          expect(result.exitCode, 0, reason: '${result.stderr}');
        }

        await git(<String>['init', '--quiet']);
        await git(<String>['add', 'plugin.json', 'index.html']);
        await git(<String>[
          '-c',
          'user.name=Plugin Test',
          '-c',
          'user.email=plugin@example.invalid',
          'commit',
          '--quiet',
          '-m',
          'fixture',
        ]);
        final revision = await Process.run('git', <String>[
          'rev-parse',
          'HEAD',
        ], workingDirectory: repository.path);
        final commit = (revision.stdout as String).trim();
        final reader = IoPluginSourceReader(platformName: 'windows');

        final result = await reader.read(
          PluginInstallationSource.git(repository.uri, expectedCommit: commit),
        );

        expect(result.ok, isTrue, reason: '${result.issue}');
        expect(result.resolvedCommit, commit);
        final loaded = loadPluginBundle(result.bytes!, platform: 'android');
        expect(loaded.ok, isTrue, reason: '${loaded.issues}');
      },
      skip: !_gitAvailable(),
    );
  });

  group('bounded process lifecycle', () {
    final processEnvironment = <String, String>{
      'PATH': Platform.environment['PATH'] ?? '',
      if (Platform.isWindows) ...<String, String>{
        'SystemRoot': Platform.environment['SystemRoot'] ?? '',
        'SystemDrive': Platform.environment['SystemDrive'] ?? '',
        'TEMP': Platform.environment['TEMP'] ?? '',
        'TMP': Platform.environment['TMP'] ?? '',
        'COMSPEC': Platform.environment['COMSPEC'] ?? '',
        'PATHEXT': Platform.environment['PATHEXT'] ?? '',
      },
    };

    test(
      'timeout wins even when a fake process ignores kill and never exits',
      () async {
        final process = _HangingProcess();
        final runner = IoPluginProcessRunner(
          processTimeout: const Duration(milliseconds: 20),
          killGracePeriod: const Duration(milliseconds: 50),
          processFactory:
              (
                executable,
                arguments, {
                environment,
                required includeParentEnvironment,
                required runInShell,
              }) => Future.value(process),
        );

        await expectLater(
          runner.run('fake', <String>[]).timeout(const Duration(seconds: 1)),
          throwsA(
            isA<PluginIoException>()
                .having(
                  (error) => error.issue.code,
                  'code',
                  PluginInstallationIssueCode.gitFailed,
                )
                .having(
                  (error) => error.issue.message,
                  'message',
                  contains('timed out'),
                ),
          ),
        );
        expect(process.killCalls, 1);
        unawaited(process.close());
      },
    );

    test(
      'process exit with streams that never close is an explicit failure',
      () async {
        final process = _HangingProcess(completesExitImmediately: true);
        final runner = IoPluginProcessRunner(
          processTimeout: const Duration(seconds: 10),
          killGracePeriod: const Duration(milliseconds: 20),
          processFactory:
              (
                executable,
                arguments, {
                environment,
                required includeParentEnvironment,
                required runInShell,
              }) => Future.value(process),
        );

        await expectLater(
          runner.run('fake', <String>[]).timeout(const Duration(seconds: 1)),
          throwsA(
            isA<PluginIoException>()
                .having(
                  (error) => error.issue.code,
                  'code',
                  PluginInstallationIssueCode.gitFailed,
                )
                .having(
                  (error) => error.issue.message,
                  'message',
                  contains('finalization timed out'),
                ),
          ),
        );
        expect(process.stdoutSubscriptionCancelled, isTrue);
        expect(process.stderrSubscriptionCancelled, isTrue);
        unawaited(process.close());
      },
    );

    test('hung process is terminated by the finite process timeout', () async {
      final runner = IoPluginProcessRunner(
        processTimeout: const Duration(milliseconds: 50),
        killGracePeriod: const Duration(milliseconds: 20),
      );
      await expectLater(
        runner
            .run('cmd', <String>[
              '/c',
              'ping',
              '-n',
              '30',
              '127.0.0.1',
              '>',
              'NUL',
            ], environment: processEnvironment)
            .timeout(const Duration(seconds: 2)),
        throwsA(
          isA<PluginIoException>()
              .having(
                (error) => error.issue.code,
                'code',
                PluginInstallationIssueCode.gitFailed,
              )
              .having(
                (error) => error.issue.message,
                'message',
                contains('timed out'),
              ),
        ),
      );
    }, skip: Platform.isWindows ? null : 'Windows only');

    test('POSIX process ignoring SIGTERM is escalated to SIGKILL', () async {
      final cancellation = PluginOperationCancellation();
      final runner = IoPluginProcessRunner(
        processTimeout: const Duration(seconds: 10),
        killGracePeriod: const Duration(milliseconds: 100),
      );
      await expectLater(
        runner
            .run('/bin/sh', <String>[
              '-c',
              'trap "" TERM; while :; do sleep 0.1; done',
            ], cancellation: cancellation)
            .timeout(const Duration(seconds: 2)),
        throwsA(
          isA<PluginIoException>().having(
            (error) => error.issue.code,
            'code',
            PluginInstallationIssueCode.cancelled,
          ),
        ),
      );
    }, skip: Platform.isWindows ? 'POSIX only' : null);
  });

  group('bounded HTTP transport', () {
    test('follows bounded same-origin redirects and returns bytes', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final subscription = server.listen((request) async {
        if (request.uri.path == '/start') {
          request.response.statusCode = 302;
          request.response.headers.set(HttpHeaders.locationHeader, '/final');
        } else {
          request.response.statusCode = 200;
          request.response.add(<int>[1, 2, 3]);
        }
        await request.response.close();
      });
      try {
        final transport = _loopbackTransport(maxRedirects: 1);
        final response = await transport.get(
          Uri.parse('http://127.0.0.1:${server.port}/start'),
          maxBytes: 3,
        );
        expect(response.statusCode, 200);
        expect(response.bytes, <int>[1, 2, 3]);
      } finally {
        await subscription.cancel();
        await server.close(force: true);
      }
    });

    test('redirect limit is a diagnostic not an unbounded loop', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final subscription = server.listen((request) async {
        request.response.statusCode = 302;
        request.response.headers.set(HttpHeaders.locationHeader, '/again');
        await request.response.close();
      });
      try {
        final transport = _loopbackTransport(maxRedirects: 0);
        await expectLater(
          transport.get(
            Uri.parse('http://127.0.0.1:${server.port}/start'),
            maxBytes: 10,
          ),
          throwsA(
            isA<PluginIoException>().having(
              (error) => error.issue.code,
              'code',
              PluginInstallationIssueCode.redirectLimitExceeded,
            ),
          ),
        );
      } finally {
        await subscription.cancel();
        await server.close(force: true);
      }
    });

    test(
      'cross-origin redirect is rejected without echoing its location',
      () async {
        final target = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        var targetCalled = false;
        final targetSubscription = target.listen((request) async {
          targetCalled = true;
          await request.response.close();
        });
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        final subscription = server.listen((request) async {
          request.response.statusCode = 302;
          request.response.headers.set(
            HttpHeaders.locationHeader,
            'http://localhost:${target.port}/target?token=secret',
          );
          await request.response.close();
        });
        try {
          final transport = _loopbackTransport();
          await expectLater(
            transport.get(
              Uri.parse('http://127.0.0.1:${server.port}/start'),
              maxBytes: 10,
            ),
            throwsA(
              isA<PluginIoException>()
                  .having(
                    (error) => error.issue.code,
                    'code',
                    PluginInstallationIssueCode.crossOriginRedirect,
                  )
                  .having(
                    (error) => error.issue.message,
                    'safe message',
                    isNot(contains('token=secret')),
                  ),
            ),
          );
          expect(targetCalled, isFalse);
        } finally {
          await subscription.cancel();
          await server.close(force: true);
          await targetSubscription.cancel();
          await target.close(force: true);
        }
      },
    );

    test('suspended HTTP request aborts on cooperative cancellation', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final requestSeen = Completer<void>();
      final subscription = server.listen((request) async {
        if (!requestSeen.isCompleted) requestSeen.complete();
      });
      final cancellation = PluginOperationCancellation();
      final transport = _loopbackTransport();
      try {
        final pending = transport.get(
          Uri.parse('http://127.0.0.1:${server.port}/suspended'),
          maxBytes: 10,
          cancellation: cancellation,
        );
        await requestSeen.future.timeout(const Duration(seconds: 2));
        cancellation.cancel();
        await expectLater(
          pending.timeout(const Duration(seconds: 2)),
          throwsA(
            isA<PluginIoException>().having(
              (error) => error.issue.code,
              'code',
              PluginInstallationIssueCode.cancelled,
            ),
          ),
        );
      } finally {
        await subscription.cancel();
        await server.close(force: true);
      }
    });

    test(
      'same-origin redirect credentials are rejected before following',
      () async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        var finalCalled = false;
        final subscription = server.listen((request) async {
          if (request.uri.path == '/final') {
            finalCalled = true;
            request.response.statusCode = 200;
          } else {
            request.response.statusCode = 302;
            request.response.headers.set(
              HttpHeaders.locationHeader,
              'http://user:secret@127.0.0.1:${server.port}/final?token=secret',
            );
          }
          await request.response.close();
        });
        try {
          final transport = _loopbackTransport();
          await expectLater(
            transport.get(
              Uri.parse('http://127.0.0.1:${server.port}/start'),
              maxBytes: 10,
            ),
            throwsA(
              isA<PluginIoException>()
                  .having(
                    (error) => error.issue.code,
                    'code',
                    PluginInstallationIssueCode.invalidSource,
                  )
                  .having(
                    (error) => error.issue.message,
                    'safe message',
                    isNot(contains('token=secret')),
                  ),
            ),
          );
          expect(finalCalled, isFalse);
        } finally {
          await subscription.cancel();
          await server.close(force: true);
        }
      },
    );

    test('response body is capped while it is streamed', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final subscription = server.listen((request) async {
        request.response.statusCode = 200;
        request.response.add(<int>[1, 2, 3, 4]);
        await request.response.close();
      });
      try {
        final transport = _loopbackTransport();
        await expectLater(
          transport.get(
            Uri.parse('http://127.0.0.1:${server.port}/large'),
            maxBytes: 3,
          ),
          throwsA(
            isA<PluginIoException>().having(
              (error) => error.issue.code,
              'code',
              PluginInstallationIssueCode.tooLarge,
            ),
          ),
        );
      } finally {
        await subscription.cancel();
        await server.close(force: true);
      }
    });
  });
}

final class _HangingProcess implements Process {
  _HangingProcess({bool completesExitImmediately = false}) {
    if (completesExitImmediately) _exit.complete(0);
  }

  final _exit = Completer<int>();
  late final stdoutController = StreamController<List<int>>(
    onCancel: () => stdoutSubscriptionCancelled = true,
  );
  late final stderrController = StreamController<List<int>>(
    onCancel: () => stderrSubscriptionCancelled = true,
  );
  var stdoutSubscriptionCancelled = false;
  var stderrSubscriptionCancelled = false;
  var killCalls = 0;

  @override
  Future<int> get exitCode => _exit.future;

  @override
  Stream<List<int>> get stdout => stdoutController.stream;

  @override
  Stream<List<int>> get stderr => stderrController.stream;

  @override
  final IOSink stdin = IOSink(StreamController<List<int>>().sink);

  @override
  final int pid = 424242;

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    killCalls++;
    return true;
  }

  Future<void> close() async {
    await stdoutController.close();
    await stderrController.close();
    await stdin.close();
  }
}

bool _gitAvailable() {
  try {
    return Process.runSync('git', <String>['--version']).exitCode == 0;
  } on Object {
    return false;
  }
}
