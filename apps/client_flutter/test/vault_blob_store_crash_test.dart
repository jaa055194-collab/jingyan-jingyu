import 'dart:convert';

import 'package:client_flutter/data/android_private_ai_vault.dart';
import 'package:client_flutter/data/vault_blob_store.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

/// In-memory record store. Each single-record write/remove is atomic, which
/// mirrors the native vault (fsync + rename per record). Multi-record
/// atomicity is the blob store's own responsibility.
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

/// Fault injector: "kills the process" at the Nth write or remove boundary.
/// [applyFirst] models a crash after the record reached stable storage but
/// before the call returned; otherwise the record never lands. The crash is
/// one-shot: afterwards the same records stay readable, like a restart.
class _CrashVault implements VaultRecordStore {
  _CrashVault(this.base);

  final _MemoryVault base;
  int? crashAtWrite;
  int? crashAtRemove;
  bool applyFirst = false;
  int writes = 0;
  int removes = 0;

  @override
  Future<Map<String, Object?>?> readRecord(String scope) =>
      base.readRecord(scope);

  @override
  Future<void> writeRecord(String scope, Map<String, Object?> record) async {
    final n = writes++;
    if (crashAtWrite == n) {
      crashAtWrite = null;
      if (applyFirst) await base.writeRecord(scope, record);
      throw const AndroidPrivateAiVaultException();
    }
    await base.writeRecord(scope, record);
  }

  @override
  Future<void> removeRecord(String scope) async {
    final n = removes++;
    if (crashAtRemove == n) {
      crashAtRemove = null;
      if (applyFirst) await base.removeRecord(scope);
      throw const AndroidPrivateAiVaultException();
    }
    await base.removeRecord(scope);
  }
}

String _legacyScope(String key, String part) => sha256
    .convert(utf8.encode('jingyu.client-blob.v1|$key|$part'))
    .toString();

void main() {
  const key = 'account';
  final oldBytes = utf8.encode('abcdefghij'); // 3 chunks at chunkBytes: 4
  final newBytes = utf8.encode('0123456789ABCDEF'); // 4 chunks
  final shortBytes = utf8.encode('xy'); // 1 chunk

  // Every write boundary of a rewrite must leave either the complete old
  // snapshot or the complete new snapshot readable, and a later successful
  // write must reclaim every interrupted-attempt record (no orphan leaks).
  for (final applyFirst in [false, true]) {
    test(
      'rewrite crash at any write boundary keeps a complete value '
      '(applyFirst=$applyFirst)',
      () async {
        for (var k = 0; k < 12; k++) {
          final base = _MemoryVault();
          final vault = _CrashVault(base);
          final blobs = VaultBlobStore(vault, chunkBytes: 4);
          await blobs.write(key, oldBytes);
          vault.crashAtWrite = vault.writes + k;
          vault.applyFirst = applyFirst;
          Object? failure;
          try {
            await blobs.write(key, newBytes);
          } on Object catch (error) {
            failure = error;
          }
          final restarted = VaultBlobStore(vault, chunkBytes: 4);
          final value = await restarted.read(key);
          expect(
            value,
            anyOf(equals(oldBytes), equals(newBytes)),
            reason: 'crash at write #$k (applyFirst=$applyFirst) must leave '
                'the complete old or new snapshot readable',
          );
          if (failure == null) {
            // k is past the last write boundary: the write completed.
            expect(value, equals(newBytes), reason: 'completed write #$k');
            expect(base.records, hasLength(5), reason: 'no leaks after #$k');
            continue;
          }
          expect(failure, isA<AndroidPrivateAiVaultException>());
          await restarted.write(key, newBytes);
          expect(await restarted.read(key), equals(newBytes));
          expect(
            base.records,
            hasLength(5),
            reason: 'retry after crash at write #$k must reclaim all '
                'interrupted-attempt and old-generation records',
          );
        }
      },
    );

    test(
      'first write crash at any boundary leaves null or the complete value '
      '(applyFirst=$applyFirst)',
      () async {
        for (var k = 0; k < 12; k++) {
          final base = _MemoryVault();
          final vault = _CrashVault(base);
          vault.crashAtWrite = vault.writes + k;
          vault.applyFirst = applyFirst;
          final blobs = VaultBlobStore(vault, chunkBytes: 4);
          Object? failure;
          try {
            await blobs.write(key, newBytes);
          } on Object catch (error) {
            failure = error;
          }
          final restarted = VaultBlobStore(vault, chunkBytes: 4);
          final value = await restarted.read(key);
          expect(
            value,
            anyOf(isNull, equals(newBytes)),
            reason: 'first-write crash at #$k must not expose partial bytes',
          );
          if (failure != null) {
            expect(failure, isA<AndroidPrivateAiVaultException>());
            await restarted.write(key, newBytes);
          }
          expect(await restarted.read(key), equals(newBytes));
          expect(base.records, hasLength(5));
        }
      },
    );

    test(
      'crash while reclaiming the old generation keeps the new value '
      '(applyFirst=$applyFirst)',
      () async {
        for (var k = 0; k < 8; k++) {
          final base = _MemoryVault();
          final vault = _CrashVault(base);
          final blobs = VaultBlobStore(vault, chunkBytes: 4);
          await blobs.write(key, oldBytes);
          vault.crashAtRemove = vault.removes + k;
          vault.applyFirst = applyFirst;
          Object? failure;
          try {
            await blobs.write(key, shortBytes);
          } on Object catch (error) {
            failure = error;
          }
          final restarted = VaultBlobStore(vault, chunkBytes: 4);
          // The index commit precedes reclamation, so the new value must
          // already be complete at every remove boundary.
          expect(
            await restarted.read(key),
            equals(shortBytes),
            reason: 'crash at remove #$k must keep the committed new value',
          );
          if (failure != null) {
            expect(failure, isA<AndroidPrivateAiVaultException>());
            await restarted.write(key, shortBytes);
            expect(await restarted.read(key), equals(shortBytes));
          }
          expect(
            base.records,
            hasLength(2),
            reason: 'after remove crash #$k everything must be reclaimed',
          );
        }
      },
    );
  }

  test(
    'a larger aborted attempt is fully reclaimed by a later smaller write',
    () async {
      final base = _MemoryVault();
      final vault = _CrashVault(base);
      final blobs = VaultBlobStore(vault, chunkBytes: 4);
      await blobs.write(key, utf8.encode('ab')); // 1 chunk
      // Abort a 4-chunk attempt after its third chunk landed: chunks 0..2 of
      // the attempted generation exist, the index still names 1 old chunk.
      // Attempt writes: journal + chunk0 + chunk1, then die on chunk2.
      vault.crashAtWrite = vault.writes + 3;
      vault.applyFirst = true;
      await expectLater(
        blobs.write(key, newBytes),
        throwsA(isA<AndroidPrivateAiVaultException>()),
      );
      final restarted = VaultBlobStore(vault, chunkBytes: 4);
      expect(await restarted.read(key), equals(utf8.encode('ab')));
      // The next write is smaller than the aborted attempt; every orphaned
      // chunk of the attempt must still be reclaimed.
      await restarted.write(key, shortBytes);
      expect(await restarted.read(key), equals(shortBytes));
      expect(base.records, hasLength(2));
    },
  );

  test(
    'legacy pre-generation snapshots read, migrate and survive crashes',
    () async {
      final base = _MemoryVault();
      // Hand-build the legacy on-disk format: index without a generation and
      // unversioned chunk keys, exactly as released builds wrote them.
      final digest = sha256.convert(oldBytes).toString();
      base.records[_legacyScope(key, 'index')] = {
        'v': 1,
        'chunks': 3,
        'length': oldBytes.length,
        'sha256': digest,
      };
      for (var i = 0; i < 3; i++) {
        final end = i * 4 + 4 < oldBytes.length ? i * 4 + 4 : oldBytes.length;
        base.records[_legacyScope(key, 'chunk:$i')] = {
          'v': 1,
          'data': base64Encode(oldBytes.sublist(i * 4, end)),
        };
      }
      final blobs = VaultBlobStore(base, chunkBytes: 4);
      expect(await blobs.read(key), equals(oldBytes));

      // A crash during migration must keep the legacy snapshot readable.
      final vault = _CrashVault(base);
      final crashing = VaultBlobStore(vault, chunkBytes: 4);
      vault.crashAtWrite = vault.writes + 2;
      await expectLater(
        crashing.write(key, newBytes),
        throwsA(isA<AndroidPrivateAiVaultException>()),
      );
      final restarted = VaultBlobStore(vault, chunkBytes: 4);
      expect(await restarted.read(key), equals(oldBytes));

      // A completed migration replaces the legacy records entirely. The
      // index lives at the same scope but must now carry a generation.
      await restarted.write(key, newBytes);
      expect(await restarted.read(key), equals(newBytes));
      expect(base.records, hasLength(5));
      final migratedIndex = base.records[_legacyScope(key, 'index')];
      expect(migratedIndex, isNotNull);
      expect(migratedIndex!['gen'], isA<int>());
      expect(migratedIndex['gen'], greaterThanOrEqualTo(1));
      for (var i = 0; i < 3; i++) {
        expect(
          base.records.containsKey(_legacyScope(key, 'chunk:$i')),
          isFalse,
          reason: 'legacy chunk $i must be reclaimed after migration',
        );
      }
    },
  );

  test('remove clears committed and interrupted-attempt records', () async {
    final base = _MemoryVault();
    final vault = _CrashVault(base);
    final blobs = VaultBlobStore(vault, chunkBytes: 4);
    await blobs.write(key, oldBytes);
    vault.crashAtWrite = vault.writes + 3;
    vault.applyFirst = true;
    await expectLater(
      blobs.write(key, newBytes),
      throwsA(isA<AndroidPrivateAiVaultException>()),
    );
    // Committed old generation + orphaned attempt records all exist now.
    expect(base.records.length, greaterThan(4));
    final restarted = VaultBlobStore(vault, chunkBytes: 4);
    await restarted.remove(key);
    expect(await restarted.read(key), isNull);
    expect(base.records, isEmpty);
  });

  test('corrupt journal fails closed on write but never breaks reads', () async {
    final base = _MemoryVault();
    final vault = _CrashVault(base);
    final blobs = VaultBlobStore(vault, chunkBytes: 4);
    await blobs.write(key, oldBytes);
    // Die right after the attempt journal landed (journal + first chunk).
    vault.crashAtWrite = vault.writes + 1;
    vault.applyFirst = true;
    await expectLater(
      blobs.write(key, newBytes),
      throwsA(isA<AndroidPrivateAiVaultException>()),
    );
    final restarted = VaultBlobStore(vault, chunkBytes: 4);
    expect(await restarted.read(key), equals(oldBytes));
    // The interrupted attempt must have left a journal record beside the
    // index and the committed chunks; corrupt it.
    // index + 3 committed chunks + journal + 1 orphaned attempt chunk.
    expect(base.records, hasLength(6));
    final journalScope = base.records.keys.firstWhere(
      (scope) =>
          scope != _legacyScope(key, 'index') &&
          base.records[scope]!.containsKey('gen') &&
          !base.records[scope]!.containsKey('sha256'),
    );
    base.records[journalScope] = {'v': 2};
    await expectLater(
      restarted.write(key, newBytes),
      throwsFormatException,
    );
    expect(await restarted.read(key), equals(oldBytes));
    // remove stays available as the escape hatch for a corrupt journal.
    await restarted.remove(key);
    expect(await restarted.read(key), isNull);
  });

  test('corrupt committed index fails closed on write', () async {
    final base = _MemoryVault();
    final blobs = VaultBlobStore(base, chunkBytes: 4);
    await blobs.write(key, oldBytes);
    base.records[_legacyScope(key, 'index')] = {'v': 1, 'chunks': 'many'};
    await expectLater(blobs.write(key, newBytes), throwsFormatException);
  });
}
