import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:jingyu_client_kit/jingyu_client_kit.dart';

import 'android_private_ai_vault.dart';

/// One encrypted JSON record store. The production implementation is backed by
/// the Android Keystore vault; tests use an in-memory fake.
abstract interface class VaultRecordStore {
  Future<Map<String, Object?>?> readRecord(String scope);
  Future<void> writeRecord(String scope, Map<String, Object?> record);
  Future<void> removeRecord(String scope);
}

/// Adapter over the existing Android-only encrypted record store. No new
/// native APIs or Keystore aliases are introduced: the same non-exportable
/// key already used for private AI data seals these records too.
class AndroidPrivateAiVaultRecordStore implements VaultRecordStore {
  const AndroidPrivateAiVaultRecordStore();

  static const _delegate = AndroidPrivateAiVault();

  @override
  Future<Map<String, Object?>?> readRecord(String scope) =>
      _delegate.read(scope);

  @override
  Future<void> writeRecord(String scope, Map<String, Object?> record) =>
      _delegate.write(scope, record);

  @override
  Future<void> removeRecord(String scope) => _delegate.remove(scope);
}

/// Splits arbitrary bytes into bounded encrypted records so a whole account
/// snapshot can live in the existing 1 MiB-per-record Android vault.
///
/// The index record is written last: a failed or interrupted write leaves the
/// previous index readable. Old chunks beyond a shorter new payload are removed
/// only after the new index is committed.
class VaultBlobStore {
  VaultBlobStore(
    this._records, {
    this.chunkBytes = 512 * 1024,
    this.namespace = 'jingyu.client-blob.v1',
  }) : assert(chunkBytes > 0 && chunkBytes <= 512 * 1024);

  final VaultRecordStore _records;
  final int chunkBytes;
  final String namespace;

  static const int maxChunks = 512;
  static const int maxBytes = 256 * 1024 * 1024;

  String _scope(String key, String part) =>
      sha256.convert(utf8.encode('$namespace|$key|$part')).toString();

  Future<Map<String, Object?>?> _readIndex(String key) =>
      _records.readRecord(_scope(key, 'index'));

  Future<Uint8List?> read(String key) async {
    final index = await _readIndex(key);
    if (index == null) return null;
    final version = index['v'];
    final count = index['chunks'];
    final length = index['length'];
    final digest = index['sha256'];
    if (version != 1 ||
        count is! int ||
        count < 0 ||
        count > maxChunks ||
        length is! int ||
        length < 0 ||
        length > maxBytes ||
        digest is! String ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(digest)) {
      throw const FormatException('Encrypted snapshot index is invalid');
    }
    final builder = BytesBuilder(copy: true);
    for (var i = 0; i < count; i++) {
      final record = await _records.readRecord(_scope(key, 'chunk:$i'));
      if (record == null || record['v'] != 1 || record['data'] is! String) {
        throw const FormatException('Encrypted snapshot chunk is missing');
      }
      try {
        builder.add(base64Decode(record['data']! as String));
      } on FormatException {
        throw const FormatException('Encrypted snapshot chunk is invalid');
      }
    }
    final bytes = builder.takeBytes();
    if (bytes.length != length || sha256.convert(bytes).toString() != digest) {
      throw const FormatException('Encrypted snapshot checksum mismatch');
    }
    return bytes;
  }

  Future<void> write(String key, List<int> bytes) async {
    if (bytes.isEmpty || bytes.length > maxBytes) {
      throw const FormatException('Encrypted snapshot size is invalid');
    }
    final chunks = <List<int>>[];
    for (var offset = 0; offset < bytes.length; offset += chunkBytes) {
      final end = offset + chunkBytes < bytes.length
          ? offset + chunkBytes
          : bytes.length;
      chunks.add(bytes.sublist(offset, end));
    }
    if (chunks.length > maxChunks) {
      throw const FormatException('Encrypted snapshot has too many chunks');
    }
    final old = await _readIndex(key);
    final oldCount = old?['chunks'];
    for (var i = 0; i < chunks.length; i++) {
      await _records.writeRecord(_scope(key, 'chunk:$i'), {
        'v': 1,
        'data': base64Encode(chunks[i]),
      });
    }
    await _records.writeRecord(_scope(key, 'index'), {
      'v': 1,
      'chunks': chunks.length,
      'length': bytes.length,
      'sha256': sha256.convert(bytes).toString(),
    });
    if (oldCount is int && oldCount > chunks.length) {
      for (var i = chunks.length; i < oldCount; i++) {
        await _records.removeRecord(_scope(key, 'chunk:$i'));
      }
    }
  }

  Future<void> remove(String key) async {
    final index = await _readIndex(key);
    await _records.removeRecord(_scope(key, 'index'));
    final count = index?['chunks'];
    if (count is int && count >= 0 && count <= maxChunks) {
      for (var i = 0; i < count; i++) {
        await _records.removeRecord(_scope(key, 'chunk:$i'));
      }
    }
  }
}

/// A [ClientPersistence] backed by one encrypted blob. The snapshot remains a
/// JSON map to callers; only the at-rest representation changes.
class VaultClientPersistence implements ClientPersistence {
  VaultClientPersistence(this._blobs, {required this.blobKey});

  final VaultBlobStore _blobs;
  final String blobKey;

  @override
  Future<Map<String, Object?>?> read() async {
    final bytes = await _blobs.read(blobKey);
    if (bytes == null) return null;
    final decoded = jsonDecode(utf8.decode(bytes));
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('Encrypted snapshot is not an object');
    }
    return decoded.cast<String, Object?>();
  }

  @override
  Future<void> write(Map<String, Object?> snapshot) async {
    final bytes = utf8.encode(jsonEncode(snapshot));
    await _blobs.write(blobKey, bytes);
  }
}
