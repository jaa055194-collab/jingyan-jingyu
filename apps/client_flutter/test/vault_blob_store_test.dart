import 'dart:convert';

import 'package:client_flutter/data/vault_blob_store.dart';
import 'package:flutter_test/flutter_test.dart';

class _MemoryVault implements VaultRecordStore {
  final records = <String, Map<String, Object?>>{};

  @override
  Future<Map<String, Object?>?> readRecord(String scope) async =>
      records[scope] == null
      ? null
      : Map<String, Object?>.from(records[scope]!);

  @override
  Future<void> writeRecord(String scope, Map<String, Object?> record) async =>
      records[scope] = Map<String, Object?>.from(record);

  @override
  Future<void> removeRecord(String scope) async => records.remove(scope);
}

void main() {
  test('blob store round-trips across encrypted chunks', () async {
    final vault = _MemoryVault();
    final blobs = VaultBlobStore(vault, chunkBytes: 4);
    final bytes = utf8.encode('abcdefghij');
    await blobs.write('account', bytes);
    expect(await blobs.read('account'), bytes);
    expect(vault.records, hasLength(4)); // index + 3 chunks
    await blobs.remove('account');
    expect(await blobs.read('account'), isNull);
    expect(vault.records, isEmpty);
  });

  test(
    'shorter rewrite drops obsolete chunks and keeps the new bytes',
    () async {
      final vault = _MemoryVault();
      final blobs = VaultBlobStore(vault, chunkBytes: 4);
      await blobs.write('account', utf8.encode('abcdefghij'));
      await blobs.write('account', utf8.encode('xy'));
      expect(await blobs.read('account'), utf8.encode('xy'));
      expect(vault.records, hasLength(2));
    },
  );

  test('corrupt chunk and invalid index fail closed', () async {
    final vault = _MemoryVault();
    final blobs = VaultBlobStore(vault, chunkBytes: 4);
    await blobs.write('account', utf8.encode('abcdefghij'));
    final chunkScope = vault.records.keys.firstWhere(
      (scope) => vault.records[scope]!['data'] == 'YWJjZA==',
    );
    vault.records[chunkScope] = {'v': 1, 'data': 'YWJjZGU='};
    await expectLater(blobs.read('account'), throwsFormatException);

    final other = _MemoryVault();
    final otherBlobs = VaultBlobStore(other, chunkBytes: 4);
    await otherBlobs.write('account', utf8.encode('abcd'));
    final indexScope = other.records.keys.firstWhere(
      (scope) => other.records[scope]!['chunks'] == 1,
    );
    other.records[indexScope] = {'v': 2, 'chunks': 1, 'length': 4};
    await expectLater(
      otherBlobs.read('account'),
      throwsFormatException,
    );
  });

  test('vault client persistence keeps JSON map semantics', () async {
    final vault = _MemoryVault();
    final persistence = VaultClientPersistence(
      VaultBlobStore(vault, chunkBytes: 8),
      blobKey: 'snapshot',
    );
    expect(await persistence.read(), isNull);
    await persistence.write({
      'draft': 'private',
      'outbox': ['id'],
    });
    expect(await persistence.read(), {
      'draft': 'private',
      'outbox': ['id'],
    });
  });
}
