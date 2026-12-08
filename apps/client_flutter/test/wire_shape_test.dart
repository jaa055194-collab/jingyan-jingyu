import 'package:client_flutter/net/wire_shape.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('requireFields', () {
    test('requires every declared field even when unknown keys are present', () {
      expect(
        () => WireShape.requireFields(<String, Object?>{'id': 'a'}, const {'id'}),
        returnsNormally,
      );
      expect(
        () => WireShape.requireFields(<String, Object?>{}, const {'id'}),
        throwsFormatException,
      );
      expect(
        () => WireShape.requireFields(<String, Object?>{'other': 1}, const {'id'}),
        throwsFormatException,
      );
      expect(
        () => WireShape.requireFields(<String, Object?>{'id': 'a', 'kind': 'local'}, const {
          'id',
          'kind',
        }, optional: const {'kind'}),
        returnsNormally,
      );
    });

    test('ignores unknown benign response keys for forward compatibility', () {
      for (final key in const <String>[
        'latencyHintMs',
        'dailyLimit',
        'kindLabel',
        'authorId',
        'serverEditedAt',
        'noteCount',
        'monkey',
        'usageNote',
        'usageWindow',
      ]) {
        expect(
          () => WireShape.requireFields(<String, Object?>{'id': 'a', key: 1}, const {
            'id',
          }),
          returnsNormally,
          reason: key,
        );
      }
    });

    test('still denies unknown keys that name credential material', () {
      for (final key in const <String>[
        'api_key',
        'apiKey',
        'apikey',
        'API_KEY',
        'encrypted_key',
        'vendorKey',
        'access_token',
        'accessToken',
        'refresh_token',
        'session_key',
        'signing_key',
        'x-api-key',
        'privateKey',
        'clientSecret',
        'client_secret',
        'secret',
        'password',
        'passphrase',
        'authorization',
        'Authorization',
        'bearer',
        'cookie',
        'keyMask',
        'key_mask',
        'key',
      ]) {
        expect(
          () => WireShape.requireFields(<String, Object?>{
            'id': 'a',
            key: 'fixture-secret',
          }, const {'id'}),
          throwsFormatException,
          reason: key,
        );
      }
    });

    test('declared fields win over the sensitive-word heuristic', () {
      // `key_mask` is the host's masked-key metadata and `token` is the voice
      // session ticket: both are contract fields, not an unexpected echo.
      expect(
        () => WireShape.requireFields(<String, Object?>{
          'id': 'a',
          'key_mask': '****abcd',
          'token': 'opaque-ticket',
        }, const {'id', 'key_mask', 'token'}),
        returnsNormally,
      );
      // ...but the same names must never slip in as *extra* fields.
      expect(
        () => WireShape.requireFields(<String, Object?>{'id': 'a', 'token': 'x'}, const {
          'id',
        }),
        throwsFormatException,
      );
    });

    test('forbidden keys are rejected even though they are benign', () {
      expect(
        () => WireShape.requireFields(<String, Object?>{
          'id': 'a',
          'extractedText': 'decrypted content',
        }, const {'id'}, forbidden: const {'extractedText', 'bytes'}),
        throwsFormatException,
      );
      // A forbidden key is not rescued by declaring it optional.
      expect(
        () => WireShape.requireFields(<String, Object?>{
          'id': 'a',
          'bytes': 'AAAA',
        }, const {'id'}, optional: const {'bytes'}, forbidden: const {'bytes'}),
        throwsFormatException,
      );
    });

    test('rejects non-string keys instead of casting them', () {
      expect(
        () => WireShape.requireFields(<Object?, Object?>{'id': 'a', 7: 'x'}, const {'id'}),
        throwsFormatException,
      );
    });
  });

  group('requireDomainKeys', () {
    test('keeps closed domain-keyed maps exact in both directions', () {
      expect(
        () => WireShape.requireDomainKeys(<String, Object?>{'chat': 1}, const {'chat'}),
        returnsNormally,
      );
      // An unknown layer must never be dropped: the totals would be wrong.
      expect(
        () => WireShape.requireDomainKeys(<String, Object?>{'chat': 1, 'b5Invented': 1}, const {
          'chat',
        }),
        throwsFormatException,
      );
      expect(
        () => WireShape.requireDomainKeys(<String, Object?>{}, const {'chat'}),
        throwsFormatException,
      );
      expect(
        () => WireShape.requireDomainKeys(<Object?, Object?>{'chat': 1, 3: 2}, const {'chat'}),
        throwsFormatException,
      );
      // A closed set may still declare known-optional members (persona v2).
      expect(
        () => WireShape.requireDomainKeys(
          <String, Object?>{'p0': 1, 'p1': 1, 'p2': 1, 'v2': 1},
          const {'p0', 'p1', 'p2'},
          optional: const {'v2'},
        ),
        returnsNormally,
      );
      expect(
        () => WireShape.requireDomainKeys(
          <String, Object?>{'p0': 1, 'p1': 1, 'p2': 1, 'p3': 1},
          const {'p0', 'p1', 'p2'},
          optional: const {'v2'},
        ),
        throwsFormatException,
      );
      expect(
        () => WireShape.requireDomainKeys(
          <String, Object?>{'p0': 1, 'v2': 1},
          const {'p0', 'p1', 'p2'},
          optional: const {'v2'},
        ),
        throwsFormatException,
      );
    });
  });

  test('isSensitiveKey matches whole words, not substrings', () {
    expect(WireShape.isSensitiveKey('authorId'), isFalse);
    expect(WireShape.isSensitiveKey('monkey'), isFalse);
    expect(WireShape.isSensitiveKey('kindLabel'), isFalse);
    expect(WireShape.isSensitiveKey('apiKey'), isTrue);
    expect(WireShape.isSensitiveKey('api_key'), isTrue);
    expect(WireShape.isSensitiveKey('AUTHORIZATION'), isTrue);
    expect(WireShape.isSensitiveKey('x-api-key'), isTrue);
    expect(WireShape.isSensitiveKey('vendor_key'), isTrue);
    expect(WireShape.isSensitiveKey('access.token'), isTrue);
  });
}
