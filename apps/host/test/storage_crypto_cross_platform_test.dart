import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:test/test.dart';

Uint8List _hex(String value) => Uint8List.fromList([
  for (var i = 0; i < value.length; i += 2)
    int.parse(value.substring(i, i + 2), radix: 16),
]);

String _sealed({
  required String nonce,
  required String ciphertext,
  required String tag,
}) => 'v1:${base64Encode([..._hex(nonce), ..._hex(ciphertext), ..._hex(tag)])}';

// NIST SP 800-38D / GCM specification Appendix B, AES-256 test cases 13-16
// (96-bit IV, 128-bit tag). Cross-checked against OpenSSL 3 before pinning.
const _zeroKey =
    '0000000000000000000000000000000000000000000000000000000000000000';
const _zeroIv = '000000000000000000000000';
const _feffeKey =
    'feffe9928665731c6d6a8f9467308308feffe9928665731c6d6a8f9467308308';
const _nistIv = 'cafebabefacedbaddecaf888';
const _nistPlaintext60 =
    'd9313225f88406e5a55909c5aff5269a86a7a9531534f7da2e4c303d8a318a72'
    '1c3c0c95956809532fcf0e2449a6b525b16aedf5aa0de657ba637b39';
const _nistCiphertext60 =
    '522dc1f099567d07f47f37a32a84427d643a8cdcbfe5c0c97598a2bd2555d1aa'
    '8cb08e48590dbb3da7b08b1056828838c5f61e6393ba7a0abcc9f662';
const _nistAad = 'feedfacedeadbeeffeedfacedeadbeefabaddad2';

// Reference vectors generated with OpenSSL 3 (`node:crypto`, aes-256-gcm) to
// pin the exact ciphertext/tag carried by the sealed envelope for realistic
// AAD strings. They are not NIST vectors, but they are independent of the
// implementation under test.
const _refKey =
    '000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f';
const _refIv = '101112131415161718191a1b';
const _ref1Plaintext = '{"type":"text","body":"hello 鲸言鲸语"}';
const _ref1Aad = 'messages:body:42';
const _ref1Ciphertext =
    '06dcec6f39ac1889e8016d657b5b4571b53f2a7739f875d982958e087ebde663b841d7ea471e8640d314ef';
const _ref1Tag = 'f14c1f505c99e18b53d3fab76309e94d';
const _ref2Plaintext =
    'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA';
const _ref2Aad = 'attachments:media:49:family-album';
const _ref2Ciphertext =
    '3cbfd95708887bf28b34495c4e38281296110f4f5a8316f0a6b8a3261f15159a'
    '11a81642b4e72fae3f77d310cbd9525a52fd0632a2ca18b3fd5f7b70b2d6e52a';
const _ref2Tag = '159ff9b4393848800b18fe78b13cf881';

void main() {
  void nistVectors(AesGcmColumnCipher Function(List<int> key) create) {
    test('test case 13: empty plaintext and empty AAD', () {
      final cipher = create(_hex(_zeroKey));
      final sealed = _sealed(
        nonce: _zeroIv,
        ciphertext: '',
        tag: '530f8afbc74536b9a963b4f1c4cb738b',
      );
      final result = cipher.decryptBytes(sealed, aadBytes: const []);
      expect(result.isOk, isTrue);
      expect(result.value, isEmpty);
    });

    test('test case 14: 16-byte plaintext and empty AAD', () {
      final cipher = create(_hex(_zeroKey));
      final sealed = _sealed(
        nonce: _zeroIv,
        ciphertext: 'cea7403d4d606b6e074ec5d3baf39d18',
        tag: 'd0d1c8a799996bf0265b98b5d48ab919',
      );
      final result = cipher.decryptBytes(sealed, aadBytes: const []);
      expect(result.isOk, isTrue);
      expect(
        result.value,
        orderedEquals(_hex('00000000000000000000000000000000')),
      );
    });

    test('test case 15: 60-byte plaintext and empty AAD', () {
      final cipher = create(_hex(_feffeKey));
      final sealed = _sealed(
        nonce: _nistIv,
        ciphertext: _nistCiphertext60,
        tag: 'eb9f796c8d356fc31a8433884b696f4f',
      );
      final result = cipher.decryptBytes(sealed, aadBytes: const []);
      expect(result.isOk, isTrue);
      expect(result.value, orderedEquals(_hex(_nistPlaintext60)));
    });

    test('test case 16: 60-byte plaintext with 20-byte AAD', () {
      final cipher = create(_hex(_feffeKey));
      final sealed = _sealed(
        nonce: _nistIv,
        ciphertext: _nistCiphertext60,
        tag: '76fc6ece0f4e1768cddf8853bb2d551b',
      );
      final result = cipher.decryptBytes(sealed, aadBytes: _hex(_nistAad));
      expect(result.isOk, isTrue);
      expect(result.value, orderedEquals(_hex(_nistPlaintext60)));
    });

    test('test case 16 rejects a modified tag and the wrong AAD', () {
      final cipher = create(_hex(_feffeKey));
      final sealed = _sealed(
        nonce: _nistIv,
        ciphertext: _nistCiphertext60,
        tag: '76fc6ece0f4e1768cddf8853bb2d551b',
      );
      expect(cipher.decryptBytes(sealed, aadBytes: const [0]).isErr, isTrue);
      final bytes = base64Decode(sealed.substring(3));
      bytes[bytes.length - 1] ^= 0x01;
      expect(
        cipher
            .decryptBytes('v1:${base64Encode(bytes)}', aadBytes: _hex(_nistAad))
            .isErr,
        isTrue,
      );
    });
  }

  group(
    'NIST AES-256-GCM vectors (default platform backend)',
    () => nistVectors(AesGcmColumnCipher.new),
  );
  group(
    'NIST AES-256-GCM vectors (forced pure-Dart backend)',
    () => nistVectors(AesGcmColumnCipher.dartBackend),
  );

  void referenceVectors(AesGcmColumnCipher Function(List<int> key) create) {
    test('vector 1: non-ASCII UTF-8 plaintext', () {
      final cipher = create(_hex(_refKey));
      final sealed = _sealed(
        nonce: _refIv,
        ciphertext: _ref1Ciphertext,
        tag: _ref1Tag,
      );
      expect(
        cipher.decryptBytes(sealed, aadBytes: utf8.encode(_ref1Aad)).value,
        orderedEquals(utf8.encode(_ref1Plaintext)),
      );
      expect(cipher.decrypt(sealed, aad: _ref1Aad).value, _ref1Plaintext);
    });

    test('vector 2: multi-block plaintext and AAD', () {
      final cipher = create(_hex(_refKey));
      final sealed = _sealed(
        nonce: _refIv,
        ciphertext: _ref2Ciphertext,
        tag: _ref2Tag,
      );
      expect(
        cipher.decryptBytes(sealed, aadBytes: utf8.encode(_ref2Aad)).value,
        orderedEquals(utf8.encode(_ref2Plaintext)),
      );
      expect(cipher.decrypt(sealed, aad: _ref2Aad).value, _ref2Plaintext);
    });

    test('the wrong AAD is rejected', () {
      final cipher = create(_hex(_refKey));
      final sealed = _sealed(
        nonce: _refIv,
        ciphertext: _ref1Ciphertext,
        tag: _ref1Tag,
      );
      expect(cipher.decrypt(sealed, aad: 'messages:body:43').isErr, isTrue);
    });
  }

  group(
    'OpenSSL reference vectors (default platform backend)',
    () => referenceVectors(AesGcmColumnCipher.new),
  );
  group(
    'OpenSSL reference vectors (forced pure-Dart backend)',
    () => referenceVectors(AesGcmColumnCipher.dartBackend),
  );

  test('default backend and forced pure-Dart backend interoperate', () {
    final key = List<int>.generate(32, (index) => (index * 7 + 3) % 256);
    final platformCipher = AesGcmColumnCipher(key);
    final dartCipher = AesGcmColumnCipher.dartBackend(key);
    const aad = 'messages:body:7';
    const plaintext = '鲸言鲸语 cross-backend sealed column 🔐';
    final sealedByPlatform = platformCipher.encrypt(plaintext, aad: aad);
    final sealedByDart = dartCipher.encrypt(plaintext, aad: aad);
    expect(dartCipher.decrypt(sealedByPlatform, aad: aad).value, plaintext);
    expect(platformCipher.decrypt(sealedByDart, aad: aad).value, plaintext);
  });

  group('Windows native <-> pure-Dart interoperability', () {
    final key = List<int>.generate(32, (index) => (index * 11 + 5) % 256);

    test('native ciphertext decrypts with the pure-Dart backend', () {
      final native = AesGcmColumnCipher(key);
      final dart = AesGcmColumnCipher.dartBackend(key);
      for (final aad in ['', 'messages:body:42', 'attachments:media:49']) {
        final plaintext = 'native->dart $aad 鲸言鲸语';
        final sealed = native.encrypt(plaintext, aad: aad);
        expect(
          dart.decryptBytes(sealed, aadBytes: utf8.encode(aad)).value,
          orderedEquals(utf8.encode(plaintext)),
        );
        expect(dart.decrypt(sealed, aad: aad).value, plaintext);
      }
    });

    test('pure-Dart ciphertext decrypts with the native backend', () {
      final native = AesGcmColumnCipher(key);
      final dart = AesGcmColumnCipher.dartBackend(key);
      for (final aad in ['', 'messages:body:42', 'attachments:media:49']) {
        final plaintext = 'dart->native $aad 鲸言鲸语';
        final sealed = dart.encrypt(plaintext, aad: aad);
        expect(
          native.decryptBytes(sealed, aadBytes: utf8.encode(aad)).value,
          orderedEquals(utf8.encode(plaintext)),
        );
        expect(native.decrypt(sealed, aad: aad).value, plaintext);
      }
    });

    test('both backends reject tampering and the wrong AAD', () {
      final native = AesGcmColumnCipher(key);
      final dart = AesGcmColumnCipher.dartBackend(key);
      const aad = 'messages:body:42';
      final sealed = native.encrypt('secret', aad: aad);
      final bytes = base64Decode(sealed.substring(3));
      for (final index in [0, 12, bytes.length - 1]) {
        final changed = Uint8List.fromList(bytes)..[index] ^= 1;
        final changedSealed = 'v1:${base64Encode(changed)}';
        expect(dart.decrypt(changedSealed, aad: aad).isErr, isTrue);
        expect(native.decrypt(changedSealed, aad: aad).isErr, isTrue);
      }
      expect(dart.decrypt(sealed, aad: 'messages:body:43').isErr, isTrue);
      expect(native.decrypt(sealed, aad: 'messages:body:43').isErr, isTrue);
    });

    test('both backends use the same v1 envelope layout', () {
      final key = List<int>.filled(32, 9);
      const plaintext = 'layout';
      for (final cipher in [
        AesGcmColumnCipher(key),
        AesGcmColumnCipher.dartBackend(key),
      ]) {
        final sealed = cipher.encrypt(plaintext, aad: 'row');
        expect(sealed, startsWith('v1:'));
        final bytes = base64Decode(sealed.substring(3));
        expect(bytes.length, 12 + utf8.encode(plaintext).length + 16);
      }
    });
  }, skip: !Platform.isWindows ? 'Windows BCrypt backend required' : false);

  group('pure-Dart backend validation', () {
    test('rejects invalid key sizes', () {
      expect(
        () => AesGcmColumnCipher.dartBackend(List.filled(31, 0)),
        throwsArgumentError,
      );
      expect(
        () => AesGcmColumnCipher.dartBackend([...List.filled(31, 0), 256]),
        throwsArgumentError,
      );
    });

    test('returns errors instead of throwing for malformed envelopes', () {
      final cipher = AesGcmColumnCipher.dartBackend(List.filled(32, 7));
      for (final sealed in ['', 'v2:AAAA', 'v1:!', 'v1:AA==']) {
        expect(cipher.decrypt(sealed, aad: '').isErr, isTrue);
      }
    });
  });
}
