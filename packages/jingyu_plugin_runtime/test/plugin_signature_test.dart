import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:cryptography/cryptography.dart';
import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:jingyu_plugin_runtime/jingyu_plugin_runtime.dart';
import 'package:jingyu_plugin_runtime/plugin_signature.dart';
import 'package:test/test.dart';

void main() {
  group('detached Ed25519 verification', () {
    test(
      'accepts a valid signature bound to loaded identity and package',
      () async {
        final fixture = await _fixture();
        final result = await _verifier(fixture).verify(
          loadResult: fixture.loadResult,
          retainedPackageBytes: fixture.packageBytes,
          envelope: fixture.envelope,
        );

        expect(result.accepted, isTrue);
        expect(result.status, PluginSignatureStatus.verified);
        expect(result.isPublisherVerified, isTrue);
        expect(result.keyId, fixture.trustedKey.keyId);
        expect(
          result.packageSha256Hex,
          sha256.convert(fixture.packageBytes).toString(),
        );
      },
    );

    test(
      'rejects a signature for different bytes with the same identity',
      () async {
        final fixture = await _fixture();
        final envelope = await _signEnvelope(
          fixture.signingKey,
          bundleId: 'com.example.plugin',
          bundleVersion: '1.2.3',
          packageBytes: <int>[...fixture.packageBytes, 0],
        );

        final result = await _verifier(fixture).verify(
          loadResult: fixture.loadResult,
          retainedPackageBytes: fixture.packageBytes,
          envelope: envelope,
        );

        expect(result.accepted, isFalse);
        expect(result.status, PluginSignatureStatus.invalidSignature);
      },
    );

    test('rejects a signature for a different loaded bundle id', () async {
      final fixture = await _fixture();
      final envelope = await _signEnvelope(
        fixture.signingKey,
        bundleId: 'com.example.other',
        bundleVersion: '1.2.3',
        packageBytes: fixture.packageBytes,
      );

      final result = await _verifier(fixture).verify(
        loadResult: fixture.loadResult,
        retainedPackageBytes: fixture.packageBytes,
        envelope: envelope,
      );

      expect(result.status, PluginSignatureStatus.invalidSignature);
    });

    test('rejects a signature for a different loaded bundle version', () async {
      final fixture = await _fixture();
      final envelope = await _signEnvelope(
        fixture.signingKey,
        bundleId: 'com.example.plugin',
        bundleVersion: '1.2.4',
        packageBytes: fixture.packageBytes,
      );

      final result = await _verifier(fixture).verify(
        loadResult: fixture.loadResult,
        retainedPackageBytes: fixture.packageBytes,
        envelope: envelope,
      );

      expect(result.status, PluginSignatureStatus.invalidSignature);
    });

    test('rejects a signature made by a different private key', () async {
      final fixture = await _fixture();
      final attacker = await Ed25519().newKeyPair();
      final envelope = await _signEnvelope(
        attacker,
        bundleId: 'com.example.plugin',
        bundleVersion: '1.2.3',
        packageBytes: fixture.packageBytes,
        keyIdOverride: fixture.trustedKey.keyId,
      );

      final result = await _verifier(fixture).verify(
        loadResult: fixture.loadResult,
        retainedPackageBytes: fixture.packageBytes,
        envelope: envelope,
      );

      expect(result.status, PluginSignatureStatus.invalidSignature);
    });

    test('rejects a modified signature', () async {
      final fixture = await _fixture();
      final signature = fixture.envelope['signature']! as String;
      final replacement = signature[0] == '0' ? '1' : '0';
      fixture.envelope['signature'] = '$replacement${signature.substring(1)}';

      final result = await _verifier(fixture).verify(
        loadResult: fixture.loadResult,
        retainedPackageBytes: fixture.packageBytes,
        envelope: fixture.envelope,
      );

      expect(result.status, PluginSignatureStatus.invalidSignature);
    });

    test('snapshots retained bytes before asynchronous verification', () async {
      final fixture = await _fixture();
      final mutableBytes = Uint8List.fromList(fixture.packageBytes);
      final pending = _verifier(fixture).verify(
        loadResult: fixture.loadResult,
        retainedPackageBytes: mutableBytes,
        envelope: fixture.envelope,
      );
      mutableBytes.fillRange(0, mutableBytes.length, 0);

      final result = await pending;

      expect(result.status, PluginSignatureStatus.verified);
    });
  });

  group('unsigned policy and loader/package binding', () {
    test('optional policy accepts an absent envelope as unsigned', () async {
      final fixture = await _fixture();
      final result =
          await _verifier(
            fixture,
            policy: PluginSignaturePolicy.optional,
          ).verify(
            loadResult: fixture.loadResult,
            retainedPackageBytes: fixture.packageBytes,
            envelope: null,
          );

      expect(result.accepted, isTrue);
      expect(result.status, PluginSignatureStatus.unsignedAllowed);
      expect(result.isPublisherVerified, isFalse);
      expect(result.keyId, isNull);
    });

    test('required policy rejects an absent envelope', () async {
      final fixture = await _fixture();
      final result = await _verifier(fixture).verify(
        loadResult: fixture.loadResult,
        retainedPackageBytes: fixture.packageBytes,
        envelope: null,
      );

      expect(result.accepted, isFalse);
      expect(result.status, PluginSignatureStatus.signatureRequired);
    });

    test(
      'optional policy does not ignore a malformed supplied envelope',
      () async {
        final fixture = await _fixture();
        final result =
            await _verifier(
              fixture,
              policy: PluginSignaturePolicy.optional,
            ).verify(
              loadResult: fixture.loadResult,
              retainedPackageBytes: fixture.packageBytes,
              envelope: <String, Object?>{},
            );

        expect(result.accepted, isFalse);
        expect(result.status, PluginSignatureStatus.malformedEnvelope);
      },
    );

    test(
      'rejects a failed load even when unsigned packages are optional',
      () async {
        final fixture = await _fixture();
        final failedLoad = loadPluginBundle(
          Uint8List.fromList(<int>[1, 2, 3]),
          platform: 'windows',
        );
        final result =
            await _verifier(
              fixture,
              policy: PluginSignaturePolicy.optional,
            ).verify(
              loadResult: failedLoad,
              retainedPackageBytes: fixture.packageBytes,
              envelope: null,
            );

        expect(result.status, PluginSignatureStatus.bundleNotLoaded);
      },
    );

    test(
      'rejects retained bytes that do not match the loader digest',
      () async {
        final fixture = await _fixture();
        final changedBytes = Uint8List.fromList(fixture.packageBytes);
        changedBytes[0] ^= 1;
        final result =
            await _verifier(
              fixture,
              policy: PluginSignaturePolicy.optional,
            ).verify(
              loadResult: fixture.loadResult,
              retainedPackageBytes: changedBytes,
              envelope: null,
            );

        expect(result.status, PluginSignatureStatus.packageHashMismatch);
      },
    );
  });

  group('immutable trust policy', () {
    test('rejects an unknown key', () async {
      final fixture = await _fixture();
      final stranger = await _fixture(id: 'com.example.stranger');
      final result =
          await PluginSignatureVerifier(
            trustStore: PluginSignatureTrustStore(
              trustedKeys: <TrustedPublisherKey>[stranger.trustedKey],
            ),
          ).verify(
            loadResult: fixture.loadResult,
            retainedPackageBytes: fixture.packageBytes,
            envelope: fixture.envelope,
          );

      expect(result.status, PluginSignatureStatus.unknownKey);
    });

    test('rejects a revoked key even with a valid signature', () async {
      final fixture = await _fixture();
      final result =
          await PluginSignatureVerifier(
            trustStore: PluginSignatureTrustStore(
              trustedKeys: <TrustedPublisherKey>[fixture.trustedKey],
              revokedKeyIds: <String>{fixture.trustedKey.keyId},
            ),
          ).verify(
            loadResult: fixture.loadResult,
            retainedPackageBytes: fixture.packageBytes,
            envelope: fixture.envelope,
          );

      expect(result.status, PluginSignatureStatus.revokedKey);
    });

    test('rejects a key before and after its validity window', () async {
      final fixture = await _fixture();
      final verifier = PluginSignatureVerifier(
        trustStore: PluginSignatureTrustStore(
          trustedKeys: <TrustedPublisherKey>[
            await _trustedKey(
              fixture.signingKey,
              notBefore: DateTime.utc(2026, 1, 10),
              notAfter: DateTime.utc(2026, 1, 20),
            ),
          ],
        ),
      );

      final early = await verifier.verify(
        loadResult: fixture.loadResult,
        retainedPackageBytes: fixture.packageBytes,
        envelope: fixture.envelope,
        now: DateTime.utc(2026, 1, 9),
      );
      final late = await verifier.verify(
        loadResult: fixture.loadResult,
        retainedPackageBytes: fixture.packageBytes,
        envelope: fixture.envelope,
        now: DateTime.utc(2026, 1, 21),
      );

      expect(early.status, PluginSignatureStatus.keyNotYetValid);
      expect(late.status, PluginSignatureStatus.keyExpired);
    });

    test('validity window includes both boundary instants', () async {
      final fixture = await _fixture();
      final verifier = PluginSignatureVerifier(
        trustStore: PluginSignatureTrustStore(
          trustedKeys: <TrustedPublisherKey>[
            await _trustedKey(
              fixture.signingKey,
              notBefore: DateTime.utc(2026, 1, 10),
              notAfter: DateTime.utc(2026, 1, 20),
            ),
          ],
        ),
      );

      for (final instant in <DateTime>[
        DateTime.utc(2026, 1, 10),
        DateTime.utc(2026, 1, 20),
      ]) {
        final result = await verifier.verify(
          loadResult: fixture.loadResult,
          retainedPackageBytes: fixture.packageBytes,
          envelope: fixture.envelope,
          now: instant,
        );
        expect(result.status, PluginSignatureStatus.verified);
      }
    });

    test(
      'trust store snapshots inputs and exposes immutable collections',
      () async {
        final fixture = await _fixture();
        final publicKey = await fixture.signingKey.extractPublicKey();
        final mutablePublicBytes = Uint8List.fromList(publicKey.bytes);
        final key = TrustedPublisherKey(publicKeyBytes: mutablePublicBytes);
        final mutableKeys = <TrustedPublisherKey>[key];
        final mutableRevocations = <String>{};
        final store = PluginSignatureTrustStore(
          trustedKeys: mutableKeys,
          revokedKeyIds: mutableRevocations,
        );

        mutablePublicBytes.fillRange(0, mutablePublicBytes.length, 0);
        mutableKeys.clear();
        mutableRevocations.add(key.keyId);

        final result = await PluginSignatureVerifier(trustStore: store).verify(
          loadResult: fixture.loadResult,
          retainedPackageBytes: fixture.packageBytes,
          envelope: fixture.envelope,
        );

        expect(result.status, PluginSignatureStatus.verified);
        expect(() => store.trustedKeys.add(key), throwsUnsupportedError);
        expect(
          () => store.revokedKeyIds.add(key.keyId),
          throwsUnsupportedError,
        );
        expect(() => key.publicKeyBytes[0] = 0, throwsUnsupportedError);
      },
    );

    test('rejects malformed trusted keys and duplicate key ids', () async {
      expect(
        () => TrustedPublisherKey(publicKeyBytes: Uint8List(31)),
        throwsFormatException,
      );

      final fixture = await _fixture();
      expect(
        () => PluginSignatureTrustStore(
          trustedKeys: <TrustedPublisherKey>[
            fixture.trustedKey,
            fixture.trustedKey,
          ],
        ),
        throwsFormatException,
      );
      expect(
        () => PluginSignatureTrustStore(
          trustedKeys: <TrustedPublisherKey>[],
          revokedKeyIds: <String>{'not-a-key-id'},
        ),
        throwsFormatException,
      );
    });

    test('rejects a reversed trusted-key validity window', () async {
      final fixture = await _fixture();
      await expectLater(
        _trustedKey(
          fixture.signingKey,
          notBefore: DateTime.utc(2026, 2),
          notAfter: DateTime.utc(2026, 1),
        ),
        throwsFormatException,
      );
    });
  });

  group('strict envelope parsing', () {
    test('rejects non-object envelopes and every malformed field', () async {
      final fixture = await _fixture();
      final valid = fixture.envelope;
      final malformed = <Object?>[
        'not an envelope',
        42,
        <Object?>[],
        <Object?, Object?>{'schemaVersion': 1},
        <String, Object?>{...valid, 'payload': 'caller controlled'},
        <String, Object?>{...valid, 'schemaVersion': '1'},
        <String, Object?>{...valid, 'schemaVersion': 2},
        <String, Object?>{...valid, 'algorithm': 'Ed25519'},
        <String, Object?>{...valid, 'keyId': 'A' * 64},
        <String, Object?>{...valid, 'keyId': 'g' * 64},
        <String, Object?>{...valid, 'keyId': 'a' * 63},
        <String, Object?>{...valid, 'signature': 'A' * 128},
        <String, Object?>{...valid, 'signature': 'g' * 128},
        <String, Object?>{...valid, 'signature': 'a' * 127},
        <String, Object?>{...valid, 'signature': null},
      ];

      for (final envelope in malformed) {
        final result =
            await _verifier(
              fixture,
              policy: PluginSignaturePolicy.optional,
            ).verify(
              loadResult: fixture.loadResult,
              retainedPackageBytes: fixture.packageBytes,
              envelope: envelope,
            );
        expect(
          result.status,
          PluginSignatureStatus.malformedEnvelope,
          reason: 'envelope: $envelope',
        );
        expect(result.accepted, isFalse);
      }
    });
  });
}

class _Fixture {
  const _Fixture({
    required this.signingKey,
    required this.trustedKey,
    required this.packageBytes,
    required this.loadResult,
    required this.envelope,
  });

  final SimpleKeyPair signingKey;
  final TrustedPublisherKey trustedKey;
  final Uint8List packageBytes;
  final PluginBundleLoadResult loadResult;
  final Map<String, Object?> envelope;
}

Future<_Fixture> _fixture({
  String id = 'com.example.plugin',
  String version = '1.2.3',
}) async {
  final built = buildPluginPackage(
    manifest: <String, Object?>{
      'id': id,
      'name': 'Signature test plugin',
      'version': version,
      'apiVersion': 1,
      'plugins': <Object?>[
        <String, Object?>{'runtime': 'declarative'},
      ],
      'platforms': <Object?>['windows'],
    },
    files: const <String, List<int>>{},
  );
  final packageBytes = Uint8List.fromList(built.bytes);
  final loadResult = loadPluginBundle(packageBytes, platform: 'windows');
  expect(loadResult.ok, isTrue, reason: loadResult.issues.join(', '));
  final signingKey = await Ed25519().newKeyPair();
  final trustedKey = await _trustedKey(signingKey);
  final envelope = await _signEnvelope(
    signingKey,
    bundleId: id,
    bundleVersion: version,
    packageBytes: packageBytes,
  );
  return _Fixture(
    signingKey: signingKey,
    trustedKey: trustedKey,
    packageBytes: packageBytes,
    loadResult: loadResult,
    envelope: envelope,
  );
}

PluginSignatureVerifier _verifier(
  _Fixture fixture, {
  PluginSignaturePolicy policy = PluginSignaturePolicy.required,
}) => PluginSignatureVerifier(
  policy: policy,
  trustStore: PluginSignatureTrustStore(
    trustedKeys: <TrustedPublisherKey>[fixture.trustedKey],
  ),
);

Future<TrustedPublisherKey> _trustedKey(
  SimpleKeyPair keyPair, {
  DateTime? notBefore,
  DateTime? notAfter,
}) async {
  final publicKey = await keyPair.extractPublicKey();
  return TrustedPublisherKey(
    publicKeyBytes: publicKey.bytes,
    notBefore: notBefore,
    notAfter: notAfter,
  );
}

Future<Map<String, Object?>> _signEnvelope(
  SimpleKeyPair keyPair, {
  required String bundleId,
  required String bundleVersion,
  required List<int> packageBytes,
  String? keyIdOverride,
}) async {
  final algorithm = Ed25519();
  final publicKey = await keyPair.extractPublicKey();
  final signature = await algorithm.sign(
    _canonicalForTest(bundleId, bundleVersion, packageBytes),
    keyPair: keyPair,
  );
  return <String, Object?>{
    'schemaVersion': 1,
    'algorithm': 'ed25519',
    'keyId': keyIdOverride ?? sha256.convert(publicKey.bytes).toString(),
    'signature': _hex(signature.bytes),
  };
}

// Independent implementation of the documented v1 wire format. Production
// canonicalization must not be called by the signing fixture.
List<int> _canonicalForTest(
  String bundleId,
  String bundleVersion,
  List<int> packageBytes,
) {
  final id = utf8.encode(bundleId);
  final version = utf8.encode(bundleVersion);
  return <int>[
    ...ascii.encode('jingyu.plugin.package.signature.v1'),
    0,
    ..._uint32be(id.length),
    ...id,
    ..._uint32be(version.length),
    ...version,
    ...sha256.convert(packageBytes).bytes,
  ];
}

List<int> _uint32be(int value) => <int>[
  (value >> 24) & 0xff,
  (value >> 16) & 0xff,
  (value >> 8) & 0xff,
  value & 0xff,
];

String _hex(List<int> bytes) =>
    bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
