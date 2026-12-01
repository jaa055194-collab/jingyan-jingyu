/// B5 PAR-17 detached publisher-signature verification with trusted keys,
/// revocations and optional validity windows.
///
/// The signed bytes are reconstructed here from a successfully loaded bundle
/// and a defensive snapshot of its retained archive bytes. The caller cannot
/// supply a payload, package hash or bundle identity independently.
library;

import 'dart:collection';
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:cryptography/cryptography.dart';

import 'plugin_loader.dart';

const String _domain = 'jingyu.plugin.package.signature.v1';
final RegExp _keyIdPattern = RegExp(r'^[0-9a-f]{64}$');
final RegExp _signaturePattern = RegExp(r'^[0-9a-f]{128}$');
const Set<String> _envelopeFields = <String>{
  'schemaVersion',
  'algorithm',
  'keyId',
  'signature',
};

/// Whether a package without a detached envelope is allowed by policy.
enum PluginSignaturePolicy {
  /// Accept `null` as an explicitly unsigned package. Malformed envelopes are
  /// still rejected; this is not a fallback for verification failures.
  optional,

  /// Require a valid signature from a trusted key. This is the default.
  required,
}

/// Verification outcome suitable for a host's composition/authorization step.
enum PluginSignatureStatus {
  /// A trusted Ed25519 signature verified against identity and archive digest.
  verified,

  /// No envelope was supplied and the policy permits unsigned packages.
  unsignedAllowed,

  /// No envelope was supplied while signatures are required.
  signatureRequired,

  /// The loader did not produce a successful bundle.
  bundleNotLoaded,

  /// Retained archive bytes do not match the loader's digest.
  packageHashMismatch,

  /// A supplied envelope is not exactly the supported v1 shape.
  malformedEnvelope,

  /// The envelope key id is not in the immutable trusted-key set.
  unknownKey,

  /// The trusted key id is revoked.
  revokedKey,

  /// The verification instant precedes the key's `notBefore` instant.
  keyNotYetValid,

  /// The verification instant follows the key's `notAfter` instant.
  keyExpired,

  /// The signature is cryptographically invalid for the reconstructed bytes.
  invalidSignature,

  /// The cryptographic implementation could not complete verification.
  verificationFailed,
}

/// A single trusted raw Ed25519 public key with an optional validity window.
///
/// [keyId] is always derived as lowercase SHA-256 of the 32 raw public-key
/// bytes; callers cannot declare a different id. Validity instants are stored
/// in UTC and both boundaries are inclusive.
final class TrustedPublisherKey {
  factory TrustedPublisherKey({
    required List<int> publicKeyBytes,
    DateTime? notBefore,
    DateTime? notAfter,
  }) {
    if (publicKeyBytes.length != KeyPairType.ed25519.publicKeyLength) {
      throw const FormatException('Ed25519 public key must contain 32 bytes');
    }
    final normalizedNotBefore = notBefore?.toUtc();
    final normalizedNotAfter = notAfter?.toUtc();
    if (normalizedNotBefore != null &&
        normalizedNotAfter != null &&
        normalizedNotAfter.isBefore(normalizedNotBefore)) {
      throw const FormatException('notAfter must not precede notBefore');
    }

    final bytes = Uint8List.fromList(publicKeyBytes);
    return TrustedPublisherKey._(
      publicKeyBytes: bytes,
      keyId: crypto.sha256.convert(bytes).toString(),
      notBefore: normalizedNotBefore,
      notAfter: normalizedNotAfter,
    );
  }

  TrustedPublisherKey._({
    required Uint8List publicKeyBytes,
    required this.keyId,
    required DateTime? notBefore,
    required DateTime? notAfter,
  }) : _publicKeyBytes = publicKeyBytes,
       _notBefore = notBefore,
       _notAfter = notAfter;

  final Uint8List _publicKeyBytes;
  final DateTime? _notBefore;
  final DateTime? _notAfter;

  /// Lowercase 64-character SHA-256 hex digest of [publicKeyBytes].
  final String keyId;

  /// A read-only view of the private defensive copy of the raw public key.
  List<int> get publicKeyBytes => UnmodifiableListView<int>(_publicKeyBytes);

  /// Earliest accepted verification instant, inclusive, or no lower bound.
  DateTime? get notBefore => _notBefore;

  /// Latest accepted verification instant, inclusive, or no upper bound.
  DateTime? get notAfter => _notAfter;
}

/// Immutable snapshot of directly trusted publisher keys and revoked key ids.
///
/// v1 intentionally has no root/delegation certificates and performs no
/// network revocation lookup. Revoked ids need not currently have a trusted
/// key, allowing a snapshot to carry revocations ahead of later key additions.
final class PluginSignatureTrustStore {
  factory PluginSignatureTrustStore({
    required Iterable<TrustedPublisherKey> trustedKeys,
    Iterable<String> revokedKeyIds = const <String>{},
  }) {
    final keySnapshot = List<TrustedPublisherKey>.of(trustedKeys);
    final revocationSnapshot = Set<String>.of(revokedKeyIds);
    for (final id in revocationSnapshot) {
      if (!_keyIdPattern.hasMatch(id)) {
        throw const FormatException(
          'revoked key ids must be 64 lowercase hex characters',
        );
      }
    }

    final byId = <String, TrustedPublisherKey>{};
    for (final key in keySnapshot) {
      if (byId.containsKey(key.keyId)) {
        throw FormatException('duplicate trusted key id: ${key.keyId}');
      }
      byId[key.keyId] = key;
    }

    return PluginSignatureTrustStore._(
      trustedKeys: List<TrustedPublisherKey>.unmodifiable(keySnapshot),
      revokedKeyIds: Set<String>.unmodifiable(revocationSnapshot),
      keysById: Map<String, TrustedPublisherKey>.unmodifiable(byId),
    );
  }

  const PluginSignatureTrustStore._({
    required List<TrustedPublisherKey> trustedKeys,
    required Set<String> revokedKeyIds,
    required Map<String, TrustedPublisherKey> keysById,
  }) : _trustedKeys = trustedKeys,
       _revokedKeyIds = revokedKeyIds,
       _keysById = keysById;

  final List<TrustedPublisherKey> _trustedKeys;
  final Set<String> _revokedKeyIds;
  final Map<String, TrustedPublisherKey> _keysById;

  /// Immutable trusted-key list.
  List<TrustedPublisherKey> get trustedKeys => _trustedKeys;

  /// Immutable set of lowercase SHA-256 public-key ids.
  Set<String> get revokedKeyIds => _revokedKeyIds;
}

/// Outcome of applying signature policy to one successfully loaded package.
final class PluginSignatureVerificationResult {
  const PluginSignatureVerificationResult._({
    required this.status,
    this.keyId,
    this.packageSha256Hex,
  });

  /// Machine-readable result; diagnostic messages deliberately do not echo
  /// untrusted envelope content or signature bytes.
  final PluginSignatureStatus status;

  /// Envelope key id, when an otherwise valid envelope selected a key.
  final String? keyId;

  /// Recomputed archive SHA-256, once a successful load supplied a bundle.
  final String? packageSha256Hex;

  /// Whether this package satisfies the configured unsigned/signature policy.
  /// This can be true for [PluginSignatureStatus.unsignedAllowed].
  bool get accepted =>
      status == PluginSignatureStatus.verified ||
      status == PluginSignatureStatus.unsignedAllowed;

  /// Whether publisher identity was cryptographically authenticated.
  bool get isPublisherVerified => status == PluginSignatureStatus.verified;
}

/// Standalone verifier for detached publisher signatures.
///
/// Call only after `loadPluginBundle` succeeds. Pass that exact load result and
/// the retained archive bytes that produced it; both loader digests are checked
/// against a freshly computed hash before any signature is verified.
final class PluginSignatureVerifier {
  const PluginSignatureVerifier({
    required this.trustStore,
    this.policy = PluginSignaturePolicy.required,
  });

  /// Immutable key/revocation configuration.
  final PluginSignatureTrustStore trustStore;

  /// Unsigned compatibility policy, required by default.
  final PluginSignaturePolicy policy;

  /// Verify a detached envelope without accepting caller-supplied signed data.
  ///
  /// The envelope is either `null` (unsigned) or a decoded JSON object with
  /// exactly `schemaVersion`, `algorithm`, `keyId`, and `signature`. `now` is a
  /// clock injection for deterministic validity-window checks, not signed data.
  Future<PluginSignatureVerificationResult> verify({
    required PluginBundleLoadResult loadResult,
    required List<int> retainedPackageBytes,
    required Object? envelope,
    DateTime? now,
  }) async {
    final loaded = loadResult.bundle;
    if (!loadResult.ok || loaded == null) {
      return const PluginSignatureVerificationResult._(
        status: PluginSignatureStatus.bundleNotLoaded,
      );
    }

    final Uint8List packageSnapshot;
    try {
      // Snapshot before the first await so later caller mutations cannot alter
      // the digest/message being verified.
      packageSnapshot = Uint8List.fromList(retainedPackageBytes);
    } on Object {
      return const PluginSignatureVerificationResult._(
        status: PluginSignatureStatus.packageHashMismatch,
      );
    }

    final digest = crypto.sha256.convert(packageSnapshot);
    final packageSha256Hex = digest.toString();
    if (packageSha256Hex != loaded.sha256Hex ||
        packageSha256Hex != loadResult.sha256Hex) {
      return PluginSignatureVerificationResult._(
        status: PluginSignatureStatus.packageHashMismatch,
        packageSha256Hex: packageSha256Hex,
      );
    }

    if (envelope == null) {
      final status = policy == PluginSignaturePolicy.optional
          ? PluginSignatureStatus.unsignedAllowed
          : PluginSignatureStatus.signatureRequired;
      return PluginSignatureVerificationResult._(
        status: status,
        packageSha256Hex: packageSha256Hex,
      );
    }

    final detached = _parseEnvelope(envelope);
    if (detached == null) {
      return PluginSignatureVerificationResult._(
        status: PluginSignatureStatus.malformedEnvelope,
        packageSha256Hex: packageSha256Hex,
      );
    }

    final trustedKey = trustStore._keysById[detached.keyId];
    if (trustedKey == null) {
      return PluginSignatureVerificationResult._(
        status: PluginSignatureStatus.unknownKey,
        keyId: detached.keyId,
        packageSha256Hex: packageSha256Hex,
      );
    }
    if (trustStore._revokedKeyIds.contains(detached.keyId)) {
      return PluginSignatureVerificationResult._(
        status: PluginSignatureStatus.revokedKey,
        keyId: detached.keyId,
        packageSha256Hex: packageSha256Hex,
      );
    }

    final verificationInstant = (now ?? DateTime.now()).toUtc();
    final notBefore = trustedKey._notBefore;
    if (notBefore != null && verificationInstant.isBefore(notBefore)) {
      return PluginSignatureVerificationResult._(
        status: PluginSignatureStatus.keyNotYetValid,
        keyId: detached.keyId,
        packageSha256Hex: packageSha256Hex,
      );
    }
    final notAfter = trustedKey._notAfter;
    if (notAfter != null && verificationInstant.isAfter(notAfter)) {
      return PluginSignatureVerificationResult._(
        status: PluginSignatureStatus.keyExpired,
        keyId: detached.keyId,
        packageSha256Hex: packageSha256Hex,
      );
    }

    final canonicalBytes = _canonicalBytes(
      bundleId: loaded.bundle.id,
      bundleVersion: loaded.bundle.version.toString(),
      packageSha256Bytes: digest.bytes,
    );

    final bool valid;
    try {
      final publicKey = SimplePublicKey(
        Uint8List.fromList(trustedKey._publicKeyBytes),
        type: KeyPairType.ed25519,
      );
      final signature = Signature(
        _decodeHex64Bytes(detached.signature),
        publicKey: publicKey,
      );
      valid = await Ed25519().verify(canonicalBytes, signature: signature);
    } on Object {
      return PluginSignatureVerificationResult._(
        status: PluginSignatureStatus.verificationFailed,
        keyId: detached.keyId,
        packageSha256Hex: packageSha256Hex,
      );
    }

    return PluginSignatureVerificationResult._(
      status: valid
          ? PluginSignatureStatus.verified
          : PluginSignatureStatus.invalidSignature,
      keyId: detached.keyId,
      packageSha256Hex: packageSha256Hex,
    );
  }
}

_DetachedEnvelope? _parseEnvelope(Object? input) {
  if (input is! Map || input.length != _envelopeFields.length) return null;
  for (final key in input.keys) {
    if (key is! String || !_envelopeFields.contains(key)) return null;
  }

  final schemaVersion = input['schemaVersion'];
  final algorithm = input['algorithm'];
  final keyId = input['keyId'];
  final signature = input['signature'];
  if (schemaVersion is! int ||
      schemaVersion != 1 ||
      algorithm != 'ed25519' ||
      keyId is! String ||
      !_keyIdPattern.hasMatch(keyId) ||
      signature is! String ||
      !_signaturePattern.hasMatch(signature)) {
    return null;
  }

  return _DetachedEnvelope(keyId: keyId, signature: signature);
}

final class _DetachedEnvelope {
  const _DetachedEnvelope({required this.keyId, required this.signature});

  final String keyId;
  final String signature;
}

/// Domain-separated, unambiguous v1 message:
///
/// UTF-8("jingyu.plugin.package.signature.v1") || 0x00 ||
/// uint32be(id.length) || UTF-8(id) ||
/// uint32be(version.length) || UTF-8(version) || raw 32-byte SHA-256.
Uint8List _canonicalBytes({
  required String bundleId,
  required String bundleVersion,
  required List<int> packageSha256Bytes,
}) {
  final idBytes = utf8.encode(bundleId);
  final versionBytes = utf8.encode(bundleVersion);
  final builder = BytesBuilder(copy: false)
    ..add(utf8.encode(_domain))
    ..add(const <int>[0])
    ..add(_uint32be(idBytes.length))
    ..add(idBytes)
    ..add(_uint32be(versionBytes.length))
    ..add(versionBytes)
    ..add(packageSha256Bytes);
  return builder.takeBytes();
}

Uint8List _uint32be(int value) => Uint8List.fromList(<int>[
  (value >> 24) & 0xff,
  (value >> 16) & 0xff,
  (value >> 8) & 0xff,
  value & 0xff,
]);

Uint8List _decodeHex64Bytes(String hex) {
  final bytes = Uint8List(64);
  for (var index = 0; index < bytes.length; index++) {
    bytes[index] = int.parse(
      hex.substring(index * 2, index * 2 + 2),
      radix: 16,
    );
  }
  return bytes;
}
