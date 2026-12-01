import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:cryptography/cryptography.dart';
import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:jingyu_plugin_runtime/plugin_signature.dart';
import 'package:jingyu_plugin_runtime/src/plugin_ecosystem_common.dart';
import 'package:jingyu_plugin_runtime/src/plugin_installation.dart';
import 'package:jingyu_plugin_runtime/src/plugin_manager.dart';
import 'package:test/test.dart';

BuiltPluginPackage _package({
  String bundleId = 'com.example.demo',
  String version = '1.0.0',
  List<String> permissions = const <String>[],
}) {
  return buildPluginPackage(
    manifest: <String, Object?>{
      'id': bundleId,
      'name': 'Demo',
      'version': version,
      'apiVersion': 1,
      'type': 'bundle',
      'plugins': <Object?>[
        <String, Object?>{
          'id': '$bundleId.main',
          'runtime': 'webview',
          'entry': 'index.html',
          'permissions': permissions,
          'network': 'deny',
        },
      ],
      'platforms': <String>['windows', 'android'],
    },
    files: <String, List<int>>{'index.html': utf8.encode('<html>demo</html>')},
  );
}

final class _FakeReader implements PluginSourceReader {
  _FakeReader(this._results);

  final List<PluginSourceReadResult> _results;
  final List<PluginInstallationSource> sources = <PluginInstallationSource>[];
  void Function(PluginOperationCancellation? cancellation)? onRead;

  @override
  Future<PluginSourceReadResult> read(
    PluginInstallationSource source, {
    PluginOperationCancellation? cancellation,
  }) async {
    sources.add(source);
    onRead?.call(cancellation);
    if (_results.isEmpty) {
      return PluginSourceReadResult.failure(
        const PluginInstallationIssue(
          PluginInstallationIssueCode.sourceReadFailed,
          'No fake response configured',
        ),
      );
    }
    return _results.removeAt(0);
  }
}

PluginInstaller _installer(
  PluginManager manager,
  PluginSourceReader reader, {
  List<PluginInstallationLogEntry>? logSink,
  PluginInstallSource installSource = PluginInstallSource.imported,
}) {
  return PluginInstaller(
    manager: manager,
    reader: reader,
    platform: 'windows',
    installSource: installSource,
    clock: () => DateTime.utc(2026, 12, 1),
    onLog: logSink?.add,
  );
}

PluginManager _manager(InMemoryPluginManagerStore store) {
  return PluginManager(
    store: store,
    platform: 'windows',
    clock: () => DateTime.utc(2026, 12, 1),
  );
}

PluginInstallationSource _local({String? expectedSha256Hex}) {
  return PluginInstallationSource.localPackage(
    Uri.file('demo.jingyu-plugin'),
    expectedSha256Hex: expectedSha256Hex,
  );
}

Future<({SimpleKeyPair keyPair, TrustedPublisherKey trustedKey})>
_signingIdentity() async {
  final keyPair = await Ed25519().newKeyPair();
  final publicKey = await keyPair.extractPublicKey();
  return (
    keyPair: keyPair,
    trustedKey: TrustedPublisherKey(publicKeyBytes: publicKey.bytes),
  );
}

Future<Map<String, Object?>> _signedEnvelope(
  SimpleKeyPair keyPair, {
  required BuiltPluginPackage built,
  String version = '1.0.0',
}) async {
  final publicKey = await keyPair.extractPublicKey();
  final id = utf8.encode('com.example.demo');
  final encodedVersion = utf8.encode(version);
  final signature = await Ed25519().sign(<int>[
    ...ascii.encode('jingyu.plugin.package.signature.v1'),
    0,
    ..._uint32be(id.length),
    ...id,
    ..._uint32be(encodedVersion.length),
    ...encodedVersion,
    ...sha256.convert(built.bytes).bytes,
  ], keyPair: keyPair);
  return <String, Object?>{
    'schemaVersion': 1,
    'algorithm': 'ed25519',
    'keyId': sha256.convert(publicKey.bytes).toString(),
    'signature': signature.bytes
        .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
        .join(),
  };
}

List<int> _uint32be(int value) => <int>[
  (value >> 24) & 0xff,
  (value >> 16) & 0xff,
  (value >> 8) & 0xff,
  value & 0xff,
];

void main() {
  group('inspect', () {
    test(
      'loads real package metadata without mutating manager state',
      () async {
        final built = _package(permissions: <String>['chat.send']);
        final store = InMemoryPluginManagerStore();
        final manager = _manager(store);
        final reader = _FakeReader(<PluginSourceReadResult>[
          PluginSourceReadResult.success(built.bytes),
        ]);
        final logs = <PluginInstallationLogEntry>[];
        final installer = _installer(manager, reader, logSink: logs);

        final inspection = await installer.inspect(_local());

        expect(inspection.ok, isTrue, reason: '${inspection.issue}');
        expect(inspection.bundle?.id, 'com.example.demo');
        expect(inspection.bundle?.version.toString(), '1.0.0');
        expect(inspection.permissions, <String>{'chat.send'});
        expect(inspection.sha256Hex, built.sha256Hex);
        expect(inspection.loadIssues, isEmpty);
        expect(manager.installed, isEmpty);
        expect(store.saveCalls, 0);
        expect(reader.sources, hasLength(1));
        expect(
          logs.map((entry) => entry.stage),
          containsAll(<String>['read', 'inspect']),
        );
        expect(
          logs.every(
            (entry) =>
                entry.timestamp == DateTime.utc(2026, 12, 1) &&
                entry.operation == 'inspect',
          ),
          isTrue,
        );
        expect(logs.last.fields['sha256'], built.sha256Hex);
      },
    );

    test('accepts a valid detached publisher signature', () async {
      final built = _package();
      final identity = await _signingIdentity();
      final reader = _FakeReader(<PluginSourceReadResult>[
        PluginSourceReadResult.success(built.bytes),
      ]);
      final installer = PluginInstaller(
        manager: _manager(InMemoryPluginManagerStore()),
        reader: reader,
        platform: 'windows',
        signatureVerifier: PluginSignatureVerifier(
          trustStore: PluginSignatureTrustStore(
            trustedKeys: <TrustedPublisherKey>[identity.trustedKey],
          ),
          policy: PluginSignaturePolicy.optional,
        ),
      );

      final inspection = await installer.inspect(
        _local(),
        signatureEnvelope: await _signedEnvelope(
          identity.keyPair,
          built: built,
        ),
      );

      expect(inspection.ok, isTrue, reason: '${inspection.issue}');
      expect(inspection.signature?.status, PluginSignatureStatus.verified);
      expect(inspection.signature?.isPublisherVerified, isTrue);
    });

    test('keeps unsigned inspection compatible without a verifier', () async {
      final built = _package();
      final reader = _FakeReader(<PluginSourceReadResult>[
        PluginSourceReadResult.success(built.bytes),
      ]);
      final installer = _installer(
        _manager(InMemoryPluginManagerStore()),
        reader,
      );

      final inspection = await installer.inspect(_local());

      expect(inspection.ok, isTrue, reason: '${inspection.issue}');
      expect(
        inspection.signature?.status,
        PluginSignatureStatus.unsignedAllowed,
      );
      expect(inspection.signature?.isPublisherVerified, isFalse);
    });

    test(
      'fails closed when a signed package has no configured verifier',
      () async {
        final built = _package();
        final identity = await _signingIdentity();
        final reader = _FakeReader(<PluginSourceReadResult>[
          PluginSourceReadResult.success(built.bytes),
        ]);
        final store = InMemoryPluginManagerStore();
        final manager = _manager(store);
        final installer = _installer(manager, reader);

        final inspection = await installer.inspect(
          _local(),
          signatureEnvelope: await _signedEnvelope(
            identity.keyPair,
            built: built,
          ),
        );
        final outcome = await installer.install(
          inspection,
          userApproved: true,
          grantedPermissions: const <String>{},
        );

        expect(inspection.ok, isFalse);
        expect(inspection.signature?.status, PluginSignatureStatus.unknownKey);
        expect(
          inspection.issue?.code,
          PluginInstallationIssueCode.signatureInvalid,
        );
        expect(outcome.ok, isFalse);
        expect(manager.installed, isEmpty);
        expect(store.saveCalls, 0);
      },
    );

    test(
      'rejects an invalid signature without downgrading to unsigned',
      () async {
        final built = _package();
        final identity = await _signingIdentity();
        final reader = _FakeReader(<PluginSourceReadResult>[
          PluginSourceReadResult.success(built.bytes),
        ]);
        final store = InMemoryPluginManagerStore();
        final manager = _manager(store);
        final installer = PluginInstaller(
          manager: manager,
          reader: reader,
          platform: 'windows',
          signatureVerifier: PluginSignatureVerifier(
            trustStore: PluginSignatureTrustStore(
              trustedKeys: <TrustedPublisherKey>[identity.trustedKey],
            ),
            policy: PluginSignaturePolicy.optional,
          ),
        );
        final envelope = await _signedEnvelope(identity.keyPair, built: built);
        envelope['signature'] = '0' * 128;

        final inspection = await installer.inspect(
          _local(),
          signatureEnvelope: envelope,
        );

        expect(inspection.ok, isFalse);
        expect(
          inspection.signature?.status,
          PluginSignatureStatus.invalidSignature,
        );
        expect(
          inspection.issue?.code,
          PluginInstallationIssueCode.signatureInvalid,
        );
        expect(manager.installed, isEmpty);
        expect(store.saveCalls, 0);
      },
    );

    test(
      'returns a reader diagnostic without inspecting or installing',
      () async {
        final store = InMemoryPluginManagerStore();
        final manager = _manager(store);
        final reader = _FakeReader(<PluginSourceReadResult>[
          PluginSourceReadResult.failure(
            const PluginInstallationIssue(
              PluginInstallationIssueCode.integrityMismatch,
              'Archive hash differs',
            ),
          ),
        ]);
        final installer = _installer(manager, reader);

        final inspection = await installer.inspect(
          PluginInstallationSource.tarball(
            Uri.parse('https://example.invalid/plugin.tar.gz'),
            expectedSha256Hex: 'a' * 64,
          ),
        );

        expect(inspection.ok, isFalse);
        expect(
          inspection.issue?.code,
          PluginInstallationIssueCode.integrityMismatch,
        );
        expect(inspection.bundle, isNull);
        expect(store.saveCalls, 0);
        expect(installer.logs.last.level, PluginInstallationLogLevel.error);
        expect(
          installer.logs.last.issueCode,
          PluginInstallationIssueCode.integrityMismatch,
        );
      },
    );

    test(
      'maps malformed package loader issues to inspection failure',
      () async {
        final store = InMemoryPluginManagerStore();
        final manager = _manager(store);
        final reader = _FakeReader(<PluginSourceReadResult>[
          PluginSourceReadResult.success(Uint8List.fromList(<int>[1, 2, 3])),
        ]);
        final installer = _installer(manager, reader);

        final inspection = await installer.inspect(_local());

        expect(inspection.ok, isFalse);
        expect(
          inspection.issue?.code,
          PluginInstallationIssueCode.packageInvalid,
        );
        expect(inspection.loadIssues, isNotEmpty);
        expect(inspection.bundle, isNull);
        expect(store.saveCalls, 0);
      },
    );

    test('remote package retains its required integrity pin', () async {
      final built = _package();
      final manager = _manager(InMemoryPluginManagerStore());
      final reader = _FakeReader(<PluginSourceReadResult>[
        PluginSourceReadResult.success(built.bytes),
      ]);
      final installer = _installer(manager, reader);
      final source = PluginInstallationSource.remotePackage(
        Uri.parse('https://example.invalid/demo.jingyu-plugin'),
        expectedSha256Hex: built.sha256Hex,
      );

      final inspection = await installer.inspect(source);

      expect(inspection.ok, isTrue, reason: '${inspection.issue}');
      expect(
        inspection.source.kind,
        PluginInstallationSourceKind.remotePackage,
      );
      expect(inspection.sha256Hex, built.sha256Hex);
    });

    test('retains a resolved Git commit in the inspection', () async {
      final built = _package();
      const commit = '0123456789abcdef0123456789abcdef01234567';
      final manager = _manager(InMemoryPluginManagerStore());
      final reader = _FakeReader(<PluginSourceReadResult>[
        PluginSourceReadResult.success(built.bytes, resolvedCommit: commit),
      ]);
      final installer = _installer(manager, reader);

      final inspection = await installer.inspect(
        PluginInstallationSource.git(
          Uri.parse('https://example.invalid/repo.git'),
          ref: 'refs/heads/main',
          expectedCommit: commit,
        ),
      );

      expect(inspection.ok, isTrue, reason: '${inspection.issue}');
      expect(inspection.resolvedCommit, commit);
      expect(inspection.source.kind, PluginInstallationSourceKind.git);
    });

    test(
      'turns an unexpected reader exception into a structured failure',
      () async {
        final manager = _manager(InMemoryPluginManagerStore());
        final reader = _ThrowingReader();
        final installer = _installer(manager, reader);

        final inspection = await installer.inspect(_local());

        expect(inspection.ok, isFalse);
        expect(
          inspection.issue?.code,
          PluginInstallationIssueCode.sourceReadFailed,
        );
        expect(manager.installed, isEmpty);
        expect(inspection.issue?.message, isNot(contains('user:secret')));
        expect(installer.logs.last.message, isNot(contains('token=secret')));
        expect(installer.logs.last.message, isNot(contains('response-body')));
      },
    );

    test(
      'checks cancellation after reading and before package inspection',
      () async {
        final built = _package();
        final cancellation = PluginOperationCancellation();
        final manager = _manager(InMemoryPluginManagerStore());
        final reader = _FakeReader(<PluginSourceReadResult>[
          PluginSourceReadResult.success(built.bytes),
        ])..onRead = ((token) => token?.cancel());
        final installer = _installer(manager, reader);

        final inspection = await installer.inspect(
          _local(),
          cancellation: cancellation,
        );

        expect(inspection.ok, isFalse);
        expect(inspection.issue?.code, PluginInstallationIssueCode.cancelled);
        expect(inspection.bundle, isNull);
      },
    );
  });

  group('confirmed installation', () {
    test(
      'does not call manager install without explicit user approval',
      () async {
        final built = _package();
        final store = InMemoryPluginManagerStore();
        final manager = _manager(store);
        final reader = _FakeReader(<PluginSourceReadResult>[
          PluginSourceReadResult.success(built.bytes),
        ]);
        final installer = _installer(manager, reader);
        final inspection = await installer.inspect(_local());

        final result = await installer.install(inspection);

        expect(result.ok, isFalse);
        expect(
          result.issue?.code,
          PluginInstallationIssueCode.approvalRequired,
        );
        expect(result.managerOutcome, isNull);
        expect(store.saveCalls, 0);
        expect(manager.installed, isEmpty);
        expect(reader.sources, hasLength(1), reason: 'apply must not re-read');
      },
    );

    test('approved install persists the already inspected bytes', () async {
      final built = _package(permissions: <String>['chat.send']);
      final store = InMemoryPluginManagerStore();
      final manager = _manager(store);
      final reader = _FakeReader(<PluginSourceReadResult>[
        PluginSourceReadResult.success(built.bytes),
      ]);
      final installer = _installer(manager, reader);
      final inspection = await installer.inspect(_local());

      final result = await installer.install(
        inspection,
        userApproved: true,
        grantedPermissions: <String>{'chat.send'},
      );

      expect(result.ok, isTrue, reason: '${result.issue}');
      expect(result.bundleId, 'com.example.demo');
      expect(result.managerOutcome?.ok, isTrue);
      expect(store.saveCalls, 1);
      expect(manager.installed.single.sha256Hex, built.sha256Hex);
      expect(manager.installed.single.source, PluginInstallSource.imported);
      expect(manager.installed.single.grantedPermissions, <String>{
        'chat.send',
      });
      expect(reader.sources, hasLength(1));
      expect(installer.logs.last.operation, 'install');
      expect(installer.logs.last.stage, 'complete');
    });

    test(
      'market install records market and rejects unapproved source kinds',
      () async {
        final built = _package();
        final manager = _RecordingManager(InMemoryPluginManagerStore());
        final reader = _FakeReader(<PluginSourceReadResult>[
          PluginSourceReadResult.success(built.bytes),
        ]);
        final installer = _installer(manager, reader);
        final inspection = await installer.inspect(_local());

        final invalid = await _installer(
          manager,
          reader,
          installSource: PluginInstallSource.bundled,
        ).install(inspection, userApproved: true);
        expect(invalid.ok, isFalse);
        expect(invalid.issue?.code, PluginInstallationIssueCode.invalidSource);
        expect(manager.installed, isEmpty);

        final result = await _installer(
          manager,
          reader,
          installSource: PluginInstallSource.market,
        ).install(inspection, userApproved: true);
        expect(result.ok, isTrue);
        expect(manager.recordedInstallSource, PluginInstallSource.market);
        expect(manager.installed.single.source, PluginInstallSource.market);
      },
    );

    test(
      'cross-installer apply cannot bypass a required signature policy',
      () async {
        final built = _package();
        final store = InMemoryPluginManagerStore();
        final manager = _manager(store);
        final reader = _FakeReader(<PluginSourceReadResult>[
          PluginSourceReadResult.success(built.bytes),
        ]);
        final inspection = await _installer(manager, reader).inspect(_local());
        final requiredInstaller = PluginInstaller(
          manager: manager,
          reader: reader,
          platform: 'windows',
          signatureVerifier: PluginSignatureVerifier(
            trustStore: PluginSignatureTrustStore(
              trustedKeys: const <TrustedPublisherKey>[],
            ),
          ),
        );

        final result = await requiredInstaller.install(
          inspection,
          userApproved: true,
        );

        expect(result.ok, isFalse);
        expect(
          result.issue?.code,
          PluginInstallationIssueCode.signatureInvalid,
        );
        expect(manager.installed, isEmpty);
        expect(store.saveCalls, 0);
      },
    );

    test('cross-installer apply rechecks the current trusted keys', () async {
      final built = _package();
      final identity = await _signingIdentity();
      final otherIdentity = await _signingIdentity();
      final store = InMemoryPluginManagerStore();
      final manager = _manager(store);
      final reader = _FakeReader(<PluginSourceReadResult>[
        PluginSourceReadResult.success(built.bytes),
      ]);
      final inspectingInstaller = PluginInstaller(
        manager: manager,
        reader: reader,
        platform: 'windows',
        signatureVerifier: PluginSignatureVerifier(
          trustStore: PluginSignatureTrustStore(
            trustedKeys: <TrustedPublisherKey>[identity.trustedKey],
          ),
          policy: PluginSignaturePolicy.optional,
        ),
      );
      final inspection = await inspectingInstaller.inspect(
        _local(),
        signatureEnvelope: await _signedEnvelope(
          identity.keyPair,
          built: built,
        ),
      );
      final applyingInstaller = PluginInstaller(
        manager: manager,
        reader: reader,
        platform: 'windows',
        signatureVerifier: PluginSignatureVerifier(
          trustStore: PluginSignatureTrustStore(
            trustedKeys: <TrustedPublisherKey>[otherIdentity.trustedKey],
          ),
        ),
      );

      final result = await applyingInstaller.install(
        inspection,
        userApproved: true,
      );

      expect(result.ok, isFalse);
      expect(result.issue?.code, PluginInstallationIssueCode.signatureInvalid);
      expect(manager.installed, isEmpty);
      expect(store.saveCalls, 0);
    });

    test(
      'cross-installer update cannot bypass a required signature policy',
      () async {
        final first = _package();
        final next = _package(version: '1.0.1');
        final store = InMemoryPluginManagerStore();
        final manager = _manager(store);
        final reader = _FakeReader(<PluginSourceReadResult>[
          PluginSourceReadResult.success(first.bytes),
          PluginSourceReadResult.success(next.bytes),
        ]);
        final installer = _installer(manager, reader);
        final initial = await installer.inspect(_local());
        expect(
          (await installer.install(initial, userApproved: true)).ok,
          isTrue,
        );
        final updateInspection = await installer.inspect(_local());
        final requiredInstaller = PluginInstaller(
          manager: manager,
          reader: reader,
          platform: 'windows',
          signatureVerifier: PluginSignatureVerifier(
            trustStore: PluginSignatureTrustStore(
              trustedKeys: const <TrustedPublisherKey>[],
            ),
          ),
        );

        final result = await requiredInstaller.update(
          updateInspection,
          userApproved: true,
        );

        expect(result.ok, isFalse);
        expect(
          result.issue?.code,
          PluginInstallationIssueCode.signatureInvalid,
        );
        expect(manager.installed.single.version.toString(), '1.0.0');
        expect(store.saveCalls, 1);
      },
    );

    test('cross-installer update rechecks the current trusted keys', () async {
      final first = _package();
      final next = _package(version: '1.0.1');
      final identity = await _signingIdentity();
      final otherIdentity = await _signingIdentity();
      final store = InMemoryPluginManagerStore();
      final manager = _manager(store);
      final verifier = PluginSignatureVerifier(
        trustStore: PluginSignatureTrustStore(
          trustedKeys: <TrustedPublisherKey>[identity.trustedKey],
        ),
        policy: PluginSignaturePolicy.optional,
      );
      final inspectingInstaller = PluginInstaller(
        manager: manager,
        reader: _FakeReader(<PluginSourceReadResult>[]),
        platform: 'windows',
        signatureVerifier: verifier,
      );
      final installInspection = await PluginInstaller(
        manager: manager,
        reader: _FakeReader(<PluginSourceReadResult>[
          PluginSourceReadResult.success(first.bytes),
        ]),
        platform: 'windows',
      ).inspect(_local());
      expect(
        (await inspectingInstaller.install(
          installInspection,
          userApproved: true,
        )).ok,
        isTrue,
      );
      final reader = _FakeReader(<PluginSourceReadResult>[
        PluginSourceReadResult.success(next.bytes),
      ]);
      final signedInstaller = PluginInstaller(
        manager: manager,
        reader: reader,
        platform: 'windows',
        signatureVerifier: verifier,
      );
      final updateInspection = await signedInstaller.inspect(
        _local(),
        signatureEnvelope: await _signedEnvelope(
          identity.keyPair,
          built: next,
          version: '1.0.1',
        ),
      );
      final applyingInstaller = PluginInstaller(
        manager: manager,
        reader: reader,
        platform: 'windows',
        signatureVerifier: PluginSignatureVerifier(
          trustStore: PluginSignatureTrustStore(
            trustedKeys: <TrustedPublisherKey>[otherIdentity.trustedKey],
          ),
        ),
      );

      final result = await applyingInstaller.update(
        updateInspection,
        userApproved: true,
      );

      expect(result.ok, isFalse);
      expect(result.issue?.code, PluginInstallationIssueCode.signatureInvalid);
      expect(manager.installed.single.version.toString(), '1.0.0');
      expect(store.saveCalls, 1);
    });

    test('cancellation before an approved install prevents mutation', () async {
      final built = _package();
      final store = InMemoryPluginManagerStore();
      final manager = _manager(store);
      final reader = _FakeReader(<PluginSourceReadResult>[
        PluginSourceReadResult.success(built.bytes),
      ]);
      final installer = _installer(manager, reader);
      final inspection = await installer.inspect(_local());
      final cancellation = PluginOperationCancellation()..cancel();

      final result = await installer.install(
        inspection,
        userApproved: true,
        cancellation: cancellation,
      );

      expect(result.ok, isFalse);
      expect(result.issue?.code, PluginInstallationIssueCode.cancelled);
      expect(store.saveCalls, 0);
      expect(manager.installed, isEmpty);
    });

    test('failed inspection cannot be installed', () async {
      final store = InMemoryPluginManagerStore();
      final manager = _manager(store);
      final reader = _FakeReader(<PluginSourceReadResult>[
        PluginSourceReadResult.success(Uint8List.fromList(<int>[1, 2, 3])),
      ]);
      final installer = _installer(manager, reader);
      final inspection = await installer.inspect(_local());

      final result = await installer.install(inspection, userApproved: true);

      expect(result.ok, isFalse);
      expect(
        result.issue?.code,
        PluginInstallationIssueCode.inspectionRequired,
      );
      expect(store.saveCalls, 0);
    });

    test(
      'preserves a manager rejection and leaves prior state intact',
      () async {
        final built = _package();
        final store = InMemoryPluginManagerStore();
        final manager = _manager(store);
        final reader = _FakeReader(<PluginSourceReadResult>[
          PluginSourceReadResult.success(built.bytes),
          PluginSourceReadResult.success(built.bytes),
        ]);
        final installer = _installer(manager, reader);
        final first = await installer.inspect(_local());
        expect((await installer.install(first, userApproved: true)).ok, isTrue);
        final duplicate = await installer.inspect(_local());

        final result = await installer.install(duplicate, userApproved: true);

        expect(result.ok, isFalse);
        expect(result.issue?.code, PluginInstallationIssueCode.installFailed);
        expect(
          result.managerOutcome?.issue?.code,
          PluginManagerIssueCode.alreadyInstalled,
        );
        expect(manager.installed, hasLength(1));
        expect(store.saveCalls, 1);
      },
    );

    test(
      'install pins manager integrity check to the inspected digest',
      () async {
        final built = _package();
        final manager = _RecordingManager(InMemoryPluginManagerStore());
        final reader = _FakeReader(<PluginSourceReadResult>[
          PluginSourceReadResult.success(built.bytes),
        ]);
        final installer = _installer(manager, reader);
        final inspection = await installer.inspect(_local());

        final result = await installer.install(inspection, userApproved: true);

        expect(result.ok, isTrue);
        expect(manager.installExpectedSha256, built.sha256Hex);
      },
    );

    test(
      'update pins manager integrity check to the inspected digest',
      () async {
        final v1 = _package();
        final v2 = _package(version: '2.0.0');
        final manager = _RecordingManager(InMemoryPluginManagerStore());
        expect(
          (await manager.install(
            v1.bytes,
            source: PluginInstallSource.imported,
            userApproved: true,
          )).ok,
          isTrue,
        );
        final reader = _FakeReader(<PluginSourceReadResult>[
          PluginSourceReadResult.success(v2.bytes),
        ]);
        final installer = _installer(manager, reader);
        final inspection = await installer.inspect(_local());

        final result = await installer.update(inspection, userApproved: true);

        expect(result.ok, isTrue);
        expect(manager.updateExpectedSha256, v2.sha256Hex);
      },
    );

    test('failed inspection cannot be updated', () async {
      final store = InMemoryPluginManagerStore();
      final manager = _manager(store);
      final reader = _FakeReader(<PluginSourceReadResult>[
        PluginSourceReadResult.success(Uint8List.fromList(<int>[1, 2, 3])),
      ]);
      final installer = _installer(manager, reader);
      final inspection = await installer.inspect(_local());

      final result = await installer.update(inspection, userApproved: true);

      expect(result.ok, isFalse);
      expect(
        result.issue?.code,
        PluginInstallationIssueCode.inspectionRequired,
      );
      expect(store.saveCalls, 0);
    });

    test(
      'cancellation during manager save does not claim a rollback',
      () async {
        final built = _package();
        final cancellation = PluginOperationCancellation();
        final store = _CancellingStore(cancellation);
        final manager = _manager(store);
        final reader = _FakeReader(<PluginSourceReadResult>[
          PluginSourceReadResult.success(built.bytes),
        ]);
        final installer = _installer(manager, reader);
        final inspection = await installer.inspect(_local());

        final result = await installer.install(
          inspection,
          userApproved: true,
          cancellation: cancellation,
        );

        expect(result.ok, isTrue);
        expect(result.issue, isNull);
        expect(manager.installed, hasLength(1));
        expect(store.saveCalls, 1);
      },
    );

    test(
      'structured logs omit source URL credentials queries and bodies',
      () async {
        const commit = '0123456789abcdef0123456789abcdef01234567';
        final built = _package();
        final manager = _manager(InMemoryPluginManagerStore());
        final reader = _FakeReader(<PluginSourceReadResult>[
          PluginSourceReadResult.success(built.bytes, resolvedCommit: commit),
        ]);
        final installer = _installer(manager, reader);

        await installer.inspect(
          PluginInstallationSource.git(
            Uri.parse(
              'https://user:secret@example.invalid/repo.git?token=secret#private',
            ),
            expectedCommit: commit,
          ),
        );

        final encodedLogs = jsonEncode(
          installer.logs.map((entry) => entry.fields).toList(),
        );
        expect(encodedLogs, isNot(contains('user:secret')));
        expect(encodedLogs, isNot(contains('token=secret')));
        expect(encodedLogs, isNot(contains('<html>demo</html>')));
      },
    );

    test(
      'approved update uses manager update and also requires approval',
      () async {
        final store = InMemoryPluginManagerStore();
        final manager = _manager(store);
        final reader = _FakeReader(<PluginSourceReadResult>[
          PluginSourceReadResult.success(_package().bytes),
          PluginSourceReadResult.success(_package(version: '2.0.0').bytes),
        ]);
        final installer = _installer(manager, reader);
        final initial = await installer.inspect(_local());
        expect(
          (await installer.install(initial, userApproved: true)).ok,
          isTrue,
        );
        final update = await installer.inspect(_local());

        final denied = await installer.update(update);
        expect(
          denied.issue?.code,
          PluginInstallationIssueCode.approvalRequired,
        );
        expect(manager.installed.single.version, '1.0.0');
        expect(store.saveCalls, 1);

        final result = await installer.update(update, userApproved: true);
        expect(result.ok, isTrue, reason: '${result.issue}');
        expect(manager.installed.single.version, '2.0.0');
        expect(store.saveCalls, 2);
      },
    );

    test('manager update failure remains available to the caller', () async {
      final store = InMemoryPluginManagerStore();
      final manager = _manager(store);
      final reader = _FakeReader(<PluginSourceReadResult>[
        PluginSourceReadResult.success(_package().bytes),
      ]);
      final installer = _installer(manager, reader);
      final inspection = await installer.inspect(_local());

      final result = await installer.update(inspection, userApproved: true);

      expect(result.ok, isFalse);
      expect(result.issue?.code, PluginInstallationIssueCode.updateFailed);
      expect(
        result.managerOutcome?.issue?.code,
        PluginManagerIssueCode.notFound,
      );
      expect(store.saveCalls, 0);
    });
  });
}

final class _RecordingManager extends PluginManager {
  _RecordingManager(InMemoryPluginManagerStore store)
    : super(store: store, platform: 'windows');

  String? installExpectedSha256;
  String? updateExpectedSha256;
  PluginInstallSource? recordedInstallSource;

  @override
  Future<PluginInstallOutcome> install(
    Uint8List bytes, {
    required PluginInstallSource source,
    Set<String> grantedPermissions = const <String>{},
    bool userApproved = false,
    String? expectedSha256Hex,
  }) {
    installExpectedSha256 = expectedSha256Hex;
    recordedInstallSource = source;
    return super.install(
      bytes,
      source: source,
      grantedPermissions: grantedPermissions,
      userApproved: userApproved,
      expectedSha256Hex: expectedSha256Hex,
    );
  }

  @override
  Future<PluginInstallOutcome> update(
    Uint8List bytes, {
    Set<String> grantedPermissions = const <String>{},
    bool userApproved = false,
    String? expectedSha256Hex,
  }) {
    updateExpectedSha256 = expectedSha256Hex;
    return super.update(
      bytes,
      grantedPermissions: grantedPermissions,
      userApproved: userApproved,
      expectedSha256Hex: expectedSha256Hex,
    );
  }
}

final class _CancellingStore extends InMemoryPluginManagerStore {
  _CancellingStore(this.cancellation);

  final PluginOperationCancellation cancellation;

  @override
  Future<void> save(PluginManagerState state) async {
    cancellation.cancel();
    await super.save(state);
  }
}

final class _ThrowingReader implements PluginSourceReader {
  @override
  Future<PluginSourceReadResult> read(
    PluginInstallationSource source, {
    PluginOperationCancellation? cancellation,
  }) async {
    throw StateError(
      'https://user:secret@example.invalid/repo?token=secret response-body',
    );
  }
}
