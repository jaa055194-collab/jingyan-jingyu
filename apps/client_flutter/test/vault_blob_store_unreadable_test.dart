import 'dart:convert';

import 'package:client_flutter/data/android_private_ai_vault.dart';
import 'package:client_flutter/data/vault_blob_store.dart';
import 'package:flutter_test/flutter_test.dart';

/// Models the real failure: the Keystore key that sealed existing records is
/// gone, so reads of already-stored records fail while new writes still
/// succeed under a freshly created key.
class _UnreadableVault implements VaultRecordStore {
  final records = <String, Map<String, Object?>>{};
  bool unreadable = true;
  int reads = 0;
  int writes = 0;

  @override
  Future<Map<String, Object?>?> readRecord(String scope) async {
    reads++;
    if (unreadable) throw const AndroidPrivateAiVaultException();
    return records[scope] == null
        ? null
        : Map<String, Object?>.from(records[scope]!);
  }

  @override
  Future<void> writeRecord(String scope, Map<String, Object?> record) async {
    writes++;
    records[scope] = Map<String, Object?>.from(record);
  }

  @override
  Future<void> removeRecord(String scope) async => records.remove(scope);
}

/// The committed index still reads, but every later read (the chunk records)
/// fails, which is what an unreadable sealed payload looks like.
class _ChunkUnreadableVault implements VaultRecordStore {
  _ChunkUnreadableVault(this.base);
  final _UnreadableVault base;
  int reads = 0;

  @override
  Future<Map<String, Object?>?> readRecord(String scope) async {
    reads++;
    if (reads > 1) throw const AndroidPrivateAiVaultException();
    return base.readRecord(scope);
  }

  @override
  Future<void> writeRecord(String scope, Map<String, Object?> record) =>
      base.writeRecord(scope, record);

  @override
  Future<void> removeRecord(String scope) => base.removeRecord(scope);
}

void main() {
  const key = 'account-snapshot|identity';
  final bytes = utf8.encode('{"private":"cached"}');

  test('an unreadable vault reads as no snapshot instead of failing', () async {
    final vault = _UnreadableVault();
    final blobs = VaultBlobStore(vault, chunkBytes: 8);

    expect(await blobs.read(key), isNull);
  });

  test('a write after an unreadable read stores a fresh readable snapshot',
      () async {
    final vault = _UnreadableVault();
    final blobs = VaultBlobStore(vault, chunkBytes: 8);

    expect(await blobs.read(key), isNull);
    await blobs.write(key, bytes);
    expect(vault.writes, greaterThan(0));

    vault.unreadable = false;
    expect(await blobs.read(key), bytes);
  });

  test('remove tolerates an unreadable index', () async {
    final vault = _UnreadableVault()..unreadable = false;
    final blobs = VaultBlobStore(vault, chunkBytes: 8);
    await blobs.write(key, bytes);

    vault.unreadable = true;
    await expectLater(blobs.remove(key), completes);
  });

  test('an unreadable chunk quarantines the whole snapshot', () async {
    final vault = _UnreadableVault()..unreadable = false;
    final blobs = VaultBlobStore(vault, chunkBytes: 4);
    await blobs.write(key, utf8.encode('0123456789'));

    final quarantined = VaultBlobStore(_ChunkUnreadableVault(vault),
        chunkBytes: 4);
    expect(await quarantined.read(key), isNull);
  });
}
