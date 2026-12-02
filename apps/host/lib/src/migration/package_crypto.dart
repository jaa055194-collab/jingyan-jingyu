/// Cryptographic primitives for the `JYHOSTPKG1` host migration package.
///
/// Format v1 (code is the only normative implementation):
///
/// * passphrase key: PBKDF2-HMAC-SHA256, 600000 iterations, 16-byte salt,
///   32-byte derived key.
/// * payload chunk: AES-256-GCM, 96-bit random nonce, 128-bit tag,
///   AAD = UTF-8 `JYHOSTPKG1|<packageId>|<chunkIndex>`.
/// * key verifier: HMAC-SHA256(derivedKey, `JYHOSTPKG1-kdf-verifier`),
///   truncated to 16 bytes. It lets the reader distinguish "wrong passphrase"
///   from "corrupted ciphertext" without weakening the package.
///
/// The derived key and its buffers are treated as secrets: callers must call
/// [PackageKeyMaterial.destroy] and [PackageChunkCipher.dispose] when done.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:pointycastle/export.dart';

import 'migration_errors.dart';

/// First bytes of every package file.
const String packageMagic = 'JYHOSTPKG1\n';

/// Header format identifier stored in the plaintext header JSON.
const String packageFormat = 'jingyu-host-package';

/// Package format version implemented by this file.
const int packageFormatVersion = 1;

/// Plaintext bytes carried per encrypted chunk (1 MiB).
const int packageChunkSize = 1024 * 1024;

/// PBKDF2-HMAC-SHA256 iteration count written for new packages.
const int packageKdfIterations = 600000;

/// Lower bound accepted when reading packages. New packages always use
/// [packageKdfIterations]; this bound only rejects obviously broken headers.
const int packageMinKdfIterations = 100000;

/// Upper bound accepted when reading packages (defensive against DoS).
const int packageMaxKdfIterations = 5000000;

const int packageSaltLength = 16;
const int packageIdLength = 16;
const int packageNonceLength = 12;
const int packageTagLength = 16;
const int packageMaxHeaderBytes = 64 * 1024;
const int packageMaxManifestBytes = 8 * 1024 * 1024;
const int packageMaxMembers = 200000;
const int packageMaxMemberBytes = 1 << 40; // 1 TiB defensive cap
const int packageMaxMemberPathChars = 512;
const int packageMaxMemberPathSegmentChars = 255;

const String packageKdfName = 'pbkdf2-hmac-sha256';
const String packageCipherName = 'aes-256-gcm';
const String _verifierLabel = 'JYHOSTPKG1-kdf-verifier';

/// Cryptographically secure random bytes.
Uint8List packageRandomBytes(int length) {
  final random = Random.secure();
  return Uint8List.fromList(List.generate(length, (_) => random.nextInt(256)));
}

/// Key material derived from the operator passphrase.
///
/// [key] is the AES-256 key. [verifier] is the base64 key-check value stored
/// in the plaintext header.
final class PackageKeyMaterial {
  PackageKeyMaterial({
    required Uint8List key,
    required Uint8List salt,
    required this.iterations,
    required this.verifier,
  }) : _key = key,
       salt = Uint8List.fromList(salt);

  final Uint8List _key;
  final Uint8List salt;
  final int iterations;
  final String verifier;
  bool _destroyed = false;

  Uint8List get key {
    if (_destroyed) throw StateError('Package key material is destroyed');
    return _key;
  }

  void destroy() {
    if (_destroyed) return;
    _key.fillRange(0, _key.length, 0);
    _destroyed = true;
  }
}

/// Passphrase-based key derivation used by format v1.
///
/// Production always uses [Pbkdf2PackageKdf]. The interface is injectable so
/// tests can exercise package framing with a cheap KDF; it is not a security
/// boundary and never appears in a written header.
abstract interface class PackageKdf {
  Uint8List derive(List<int> passphrase, Uint8List salt, int iterations);
}

/// PBKDF2-HMAC-SHA256.
final class Pbkdf2PackageKdf implements PackageKdf {
  const Pbkdf2PackageKdf();

  @override
  Uint8List derive(List<int> passphrase, Uint8List salt, int iterations) =>
      _pbkdf2(passphrase, salt, iterations);
}

/// Derives package key material. Use a fresh random [salt] for every export;
/// pass [salt] only when re-deriving for an existing package header.
PackageKeyMaterial preparePackageKey(
  List<int> passphrase, {
  List<int>? salt,
  int iterations = packageKdfIterations,
  PackageKdf kdf = const Pbkdf2PackageKdf(),
}) {
  if (iterations < packageMinKdfIterations ||
      iterations > packageMaxKdfIterations) {
    throw const MigrationException.usage(
      'kdf_iterations_invalid',
      'KDF 迭代次数超出允许范围',
    );
  }
  final actualSalt = salt == null
      ? packageRandomBytes(packageSaltLength)
      : Uint8List.fromList(salt);
  if (actualSalt.length != packageSaltLength) {
    throw const MigrationException.usage(
      'kdf_salt_invalid',
      'KDF 盐长度必须是 16 字节',
    );
  }
  final key = kdf.derive(passphrase, actualSalt, iterations);
  if (key.length != 32) {
    key.fillRange(0, key.length, 0);
    throw const MigrationException.io('kdf_failed', 'KDF 输出长度异常');
  }
  return PackageKeyMaterial(
    key: key,
    salt: actualSalt,
    iterations: iterations,
    verifier: _keyVerifier(key),
  );
}

/// Derives only the AES key (used by tests and by callers that already know
/// the header verifier).
Uint8List derivePackageKey(
  List<int> passphrase,
  List<int> salt, {
  int iterations = packageKdfIterations,
  PackageKdf kdf = const Pbkdf2PackageKdf(),
}) {
  if (salt.length != packageSaltLength) {
    throw const MigrationException.corrupted(
      'kdf_salt_invalid',
      '包头 KDF 盐长度非法',
    );
  }
  return kdf.derive(
    Uint8List.fromList(passphrase),
    Uint8List.fromList(salt),
    iterations,
  );
}

Uint8List _pbkdf2(List<int> passphrase, List<int> salt, int iterations) {
  final derivator = PBKDF2KeyDerivator(HMac(SHA256Digest(), 64))
    ..init(Pbkdf2Parameters(Uint8List.fromList(salt), iterations, 32));
  final key = derivator.process(Uint8List.fromList(passphrase));
  if (key.length != 32) {
    key.fillRange(0, key.length, 0);
    throw const MigrationException.io('kdf_failed', 'KDF 输出长度异常');
  }
  return key;
}

String _keyVerifier(Uint8List key) {
  final hmac = HMac(SHA256Digest(), 64)
    ..init(KeyParameter(Uint8List.fromList(key)));
  final digest = hmac.process(Uint8List.fromList(utf8.encode(_verifierLabel)));
  return base64Encode(digest.sublist(0, 16));
}

/// AAD bytes for one payload chunk.
Uint8List packageChunkAad(String packageId, int index) =>
    Uint8List.fromList(utf8.encode('$packageMagic|$packageId|$index'));

/// Seals and opens payload chunks for a single package key.
///
/// The package id is authenticated by every chunk AAD, so a header edit that
/// changes the id is detected as ciphertext authentication failure.
final class PackageChunkCipher {
  PackageChunkCipher({required String packageId, required List<int> key})
    : _packageId = packageId,
      _key = _validateKey(key);

  final String _packageId;
  final Uint8List _key;
  bool _disposed = false;

  static Uint8List _validateKey(List<int> key) {
    if (key.length != 32) {
      throw const MigrationException.corrupted(
        'cipher_key_invalid',
        'AES-256 密钥长度必须是 32 字节',
      );
    }
    return Uint8List.fromList(key);
  }

  void _checkActive() {
    if (_disposed) throw StateError('Package chunk cipher is disposed');
  }

  /// Returns `nonce (12) | ciphertext | tag (16)`.
  Uint8List seal(int index, List<int> plaintext) {
    _checkActive();
    if (plaintext.isEmpty || plaintext.length > packageChunkSize) {
      throw const MigrationException.io('chunk_size_invalid', '加密分块大小非法');
    }
    final nonce = packageRandomBytes(packageNonceLength);
    final cipher = GCMBlockCipher(AESEngine())
      ..init(
        true,
        AEADParameters(
          KeyParameter(_key),
          packageTagLength * 8,
          nonce,
          packageChunkAad(_packageId, index),
        ),
      );
    final sealed = cipher.process(Uint8List.fromList(plaintext));
    return Uint8List.fromList([...nonce, ...sealed]);
  }

  /// [payload] is `nonce (12) | ciphertext | tag (16)`; returns plaintext.
  Uint8List open(int index, Uint8List payload) {
    _checkActive();
    if (payload.length < packageNonceLength + packageTagLength) {
      throw const MigrationException.corrupted('chunk_truncated', '加密分块长度不足');
    }
    final nonce = payload.sublist(0, packageNonceLength);
    final sealed = payload.sublist(packageNonceLength);
    final cipher = GCMBlockCipher(AESEngine())
      ..init(
        false,
        AEADParameters(
          KeyParameter(_key),
          packageTagLength * 8,
          nonce,
          packageChunkAad(_packageId, index),
        ),
      );
    try {
      final plaintext = cipher.process(sealed);
      if (plaintext.isEmpty || plaintext.length > packageChunkSize) {
        throw const MigrationException.corrupted(
          'chunk_plaintext_invalid',
          '解密后的分块长度非法',
        );
      }
      return plaintext;
    } on InvalidCipherTextException {
      throw const MigrationException.corrupted(
        'chunk_auth_failed',
        '分块认证失败：包内容被篡改或损坏',
      );
    }
  }

  void dispose() {
    if (_disposed) return;
    _key.fillRange(0, _key.length, 0);
    _disposed = true;
  }
}

/// Constant-time comparison for authentication values.
bool constantTimeEquals(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  var difference = 0;
  for (var i = 0; i < a.length; i++) {
    difference |= a[i] ^ b[i];
  }
  return difference == 0;
}

/// Lower-case hex SHA-256 of [bytes].
String sha256Hex(List<int> bytes) => crypto.sha256.convert(bytes).toString();

/// Lower-case hex SHA-256 of a file (async, streaming).
Future<String> sha256FileHex(String path) async {
  final digest = await crypto.sha256.bind(File(path).openRead()).first;
  return digest.toString();
}

/// Lower-case hex SHA-256 of a file (sync, streaming).
String sha256FileHexSync(String path) {
  final accumulator = Sha256Accumulator();
  final file = File(path).openSync();
  try {
    final buffer = Uint8List(1024 * 1024);
    while (true) {
      final read = file.readIntoSync(buffer);
      if (read == 0) break;
      accumulator.add(Uint8List.sublistView(buffer, 0, read));
    }
  } finally {
    file.closeSync();
  }
  return accumulator.closeHex();
}

/// Streaming SHA-256 accumulator used by package framing and member checks.
final class Sha256Accumulator {
  Sha256Accumulator() {
    _input = crypto.sha256.startChunkedConversion(_capture);
  }

  final _DigestCapture _capture = _DigestCapture();
  late final Sink<List<int>> _input;
  bool _closed = false;

  void add(List<int> bytes) {
    if (_closed) throw StateError('SHA-256 accumulator is closed');
    _input.add(bytes);
  }

  String closeHex() {
    if (_closed) return _capture.digest.toString();
    _closed = true;
    _input.close();
    return _capture.digest.toString();
  }
}

final class _DigestCapture implements Sink<crypto.Digest> {
  late crypto.Digest digest;

  @override
  void add(crypto.Digest data) => digest = data;

  @override
  void close() {}
}
