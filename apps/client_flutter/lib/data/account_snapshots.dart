import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:jingyu_core/jingyu_core.dart';

import 'file_persistence.dart';
import 'vault_blob_store.dart';

/// A private index maps validated host/account/device identity to a random
/// filename. Legacy unscoped client.json is deliberately never read/migrated.
///
/// When [vault] is supplied (the Android client), each account snapshot is one
/// encrypted vault blob keyed by its identity. Existing plaintext snapshots are
/// migrated and removed before the plaintext identity index is deleted; a
/// migration failure keeps both the plaintext data and the index so the next
/// launch can retry.
class AccountSnapshots {
  AccountSnapshots(this.root, {this.vault});
  final Directory root;
  final VaultRecordStore? vault;
  static final Map<String, Future<void>> _pending = {};

  Future<ClientPersistence> open(
    Uri host,
    String accountId,
    String deviceId,
  ) async {
    validateId(accountId, kind: 'account');
    validateId(deviceId, kind: 'device');
    if (!host.hasAuthority ||
        !['http', 'https'].contains(host.scheme) ||
        host.userInfo.isNotEmpty ||
        host.hasQuery ||
        host.hasFragment ||
        (host.path.isNotEmpty && host.path != '/')) {
      throw const FormatException('Invalid host origin');
    }
    final identity = jsonEncode([host.origin, accountId, deviceId]);
    final store = vault;
    if (store != null) {
      await _migratePlaintextAccounts(store);
      return VaultClientPersistence(
        VaultBlobStore(store),
        blobKey: 'account-snapshot|$identity',
      );
    }

    final indexPath = '${root.absolute.path}/accounts/index.json';
    final previous = _pending[indexPath] ?? Future<void>.value();
    late String filename;
    final operation = previous.then((_) async {
      final index = File(indexPath);
      var entries = <String, Object?>{};
      if (await index.exists()) {
        final decoded = jsonDecode(await index.readAsString());
        if (decoded is! Map<String, dynamic>) {
          throw const FormatException('Invalid identity index');
        }
        entries = decoded;
      }
      final existing = entries[identity];
      if (existing != null) {
        if (existing is! String ||
            !RegExp(r'^[a-f0-9]{32}$').hasMatch(existing)) {
          throw const FormatException('Invalid identity snapshot reference');
        }
        filename = existing;
      } else {
        final random = Random.secure();
        do {
          filename = List.generate(
            16,
            (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
          ).join();
        } while (entries.values.contains(filename));
        entries[identity] = filename;
        await index.parent.create(recursive: true);
        final temporary = File('$indexPath.tmp');
        await temporary.writeAsString(jsonEncode(entries), flush: true);
        await temporary.rename(indexPath);
      }
    });
    _pending[indexPath] = operation.then(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    await operation;
    return FilePersistence(File('${root.path}/accounts/$filename.json'));
  }

  /// Migrates every entry of the legacy plaintext index into the vault and
  /// deletes the plaintext files plus the index only after all writes succeed.
  Future<void> _migratePlaintextAccounts(VaultRecordStore store) async {
    final indexPath = '${root.absolute.path}/accounts/index.json';
    final index = File(indexPath);
    if (!await index.exists()) return;
    Object? decoded;
    try {
      decoded = jsonDecode(await index.readAsString());
    } on FormatException {
      throw const FormatException('Invalid identity index');
    }
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('Invalid identity index');
    }
    for (final entry in decoded.entries) {
      final filename = entry.value;
      final identity = entry.key;
      if (filename is! String ||
          !RegExp(r'^[a-f0-9]{32}$').hasMatch(filename)) {
        throw const FormatException('Invalid identity snapshot reference');
      }
      Object? parts;
      try {
        parts = jsonDecode(identity);
      } on FormatException {
        throw const FormatException('Invalid identity index');
      }
      if (parts is! List ||
          parts.length != 3 ||
          parts.any((part) => part is! String)) {
        throw const FormatException('Invalid identity index');
      }
      final file = File('${root.path}/accounts/$filename.json');
      final backup = File('${file.path}.bak');
      final secure = VaultClientPersistence(
        VaultBlobStore(store),
        blobKey: 'account-snapshot|$identity',
      );
      if (await file.exists() || await backup.exists()) {
        final plaintext = await FilePersistence(file).read();
        if (plaintext.isNotEmpty) {
          await secure.write(plaintext);
        }
        await _deleteIfPresent(file);
        await _deleteIfPresent(backup);
      }
    }
    await _deleteIfPresent(index);
  }

  static Future<void> _deleteIfPresent(File file) async {
    try {
      await file.delete();
    } on FileSystemException {
      // The encrypted copy exists; retry the cleanup on a later open.
    }
  }
}
