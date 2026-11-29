import 'dart:io';

import 'package:client_flutter/data/account_snapshots.dart';
import 'package:client_flutter/data/file_persistence.dart';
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
  test('Android account snapshot migrates plaintext into the vault', () async {
    final root = await Directory.systemTemp.createTemp('m11-vault-account-');
    addTearDown(() => root.delete(recursive: true));
    final host = Uri.parse('https://host.example');
    final plain = await AccountSnapshots(root).open(host, 'alice', 'phone');
    expect(plain, isA<FilePersistence>());
    await plain.write({'draft': 'alice private'});
    final plainPath = (plain as FilePersistence).file;
    expect(await plainPath.exists(), isTrue);

    final vault = _MemoryVault();
    final secure = await AccountSnapshots(
      root,
      vault: vault,
    ).open(host, 'alice', 'phone');
    expect(await secure.read(), {'draft': 'alice private'});
    expect(vault.records, isNotEmpty);
    expect(await plainPath.exists(), isFalse);
    expect(await File('${plainPath.path}.bak').exists(), isFalse);

    final again = await AccountSnapshots(
      root,
      vault: vault,
    ).open(host, 'alice', 'phone');
    expect(await again.read(), {'draft': 'alice private'});
    final other = await AccountSnapshots(
      root,
      vault: vault,
    ).open(host, 'alice', 'desktop');
    expect(await other.read(), isNull);
    final plainFiles = root
        .listSync(recursive: true)
        .whereType<File>()
        .map((file) => file.path.split(Platform.pathSeparator).last)
        .toList();
    expect(plainFiles, isEmpty);
  });
}
