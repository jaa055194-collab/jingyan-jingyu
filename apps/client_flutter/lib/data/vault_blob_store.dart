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
/// Writes are transactional across records (audit A-04). Every attempt writes
/// a fresh, immutable generation of chunk records (`chunk:<gen>:<i>`) and
/// never touches the generation the committed index still names. Each single
/// record write is atomic and fsynced by the native vault, so the index
/// record — written after all chunks — is the single commit point: a crash at
/// any write boundary leaves either the complete old snapshot or the complete
/// new one readable. A small journal record names the in-flight attempt and
/// the superseded generation, so the next write (or [remove]) can reclaim
/// records orphaned by an interrupted attempt or an interrupted reclamation.
///
/// Legacy snapshots (index without `gen`, chunks under `chunk:<i>`) are read
/// as generation 0 and migrated on the next successful write.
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

  /// Generation 0 is the legacy pre-generation chunk layout.
  String _chunkScope(String key, int generation, int index) => _scope(
    key,
    generation == 0 ? 'chunk:$index' : 'chunk:$generation:$index',
  );

  Future<Map<String, Object?>?> _readIndex(String key) =>
      _readRecordQuietly(_scope(key, 'index'));

  /// Android Keystore entries can be invalidated (for example after app data
  /// was restored without the non-exportable key). Authorized self-heal: an
  /// unreadable encrypted record is treated as absent so login is not
  /// permanently blocked; the stale ciphertext stays unreachable and the next
  /// write rebuilds the blob. Deliberate malformed records still fail closed
  /// as FormatException.
  Future<Map<String, Object?>?> _readRecordQuietly(String scope) async {
    try {
      return await _records.readRecord(scope);
    } on AndroidPrivateAiVaultException {
      return null;
    }
  }

  /// Validates the committed index; null means "no snapshot". Fails closed on
  /// a malformed index so a damaged record can never direct a write.
  ({int generation, int count, int length, String digest})? _committedIndex(
    Map<String, Object?>? index,
  ) {
    if (index == null) return null;
    final version = index['v'];
    final count = index['chunks'];
    final length = index['length'];
    final digest = index['sha256'];
    final generation = index['gen'];
    if (version != 1 ||
        count is! int ||
        count < 0 ||
        count > maxChunks ||
        length is! int ||
        length < 0 ||
        length > maxBytes ||
        digest is! String ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(digest) ||
        (generation != null && (generation is! int || generation < 1))) {
      throw const FormatException('Encrypted snapshot index is invalid');
    }
    return (
      generation: generation == null ? 0 : generation as int,
      count: count,
      length: length,
      digest: digest,
    );
  }

  /// The in-flight attempt journal, or null. Fails closed when malformed.
  ({int generation, int count, int? oldGeneration, int? oldCount})? _journal(
    Map<String, Object?>? record,
  ) {
    if (record == null) return null;
    final version = record['v'];
    final generation = record['gen'];
    final count = record['chunks'];
    final oldGeneration = record['oldGen'];
    final oldCount = record['oldChunks'];
    if (version != 1 ||
        generation is! int ||
        generation < 1 ||
        count is! int ||
        count < 0 ||
        count > maxChunks ||
        (oldGeneration == null) != (oldCount == null) ||
        (oldGeneration != null &&
            (oldGeneration is! int || oldGeneration < 0)) ||
        (oldCount != null &&
            (oldCount is! int || oldCount < 0 || oldCount > maxChunks))) {
      throw const FormatException('Encrypted snapshot journal is invalid');
    }
    return (
      generation: generation,
      count: count,
      oldGeneration: oldGeneration as int?,
      oldCount: oldCount as int?,
    );
  }

  Future<Uint8List?> read(String key) async {
    final index = _committedIndex(await _readIndex(key));
    if (index == null) return null;
    final builder = BytesBuilder(copy: true);
    var unavailable = false;
    for (var i = 0; i < index.count; i++) {
      Map<String, Object?>? record;
      try {
        record = await _records.readRecord(
          _chunkScope(key, index.generation, i),
        );
      } on AndroidPrivateAiVaultException {
        unavailable = true;
        continue;
      }
      if (record == null || record['v'] != 1 || record['data'] is! String) {
        throw const FormatException('Encrypted snapshot chunk is missing');
      }
      try {
        builder.add(base64Decode(record['data']! as String));
      } on FormatException {
        throw const FormatException('Encrypted snapshot chunk is invalid');
      }
    }
    // An unreadable sealed chunk cannot be recovered (its Keystore key is
    // gone), so the whole stale snapshot is quarantined instead of failing.
    if (unavailable) return null;
    final bytes = builder.takeBytes();
    if (bytes.length != index.length ||
        sha256.convert(bytes).toString() != index.digest) {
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
    final committed = _committedIndex(await _readIndex(key));
    final journal = _journal(
      await _readRecordQuietly(_scope(key, 'pending')),
    );
    if (journal != null) {
      if (journal.generation != committed?.generation) {
        // The journaled attempt never committed: reclaim its orphaned chunks
        // before reusing the generation identifier.
        for (var i = 0; i < journal.count; i++) {
          await _records.removeRecord(_chunkScope(key, journal.generation, i));
        }
      } else if (journal.oldGeneration != null &&
          journal.oldGeneration != committed!.generation) {
        // The attempt committed but reclaiming the superseded generation was
        // interrupted; finish that reclamation now.
        for (var i = 0; i < journal.oldCount!; i++) {
          await _records.removeRecord(
            _chunkScope(key, journal.oldGeneration!, i),
          );
        }
      }
      await _records.removeRecord(_scope(key, 'pending'));
    }

    final generation = (committed?.generation ?? 0) + 1;
    // Journal the attempt first so any later crash can be fully reclaimed.
    await _records.writeRecord(_scope(key, 'pending'), {
      'v': 1,
      'gen': generation,
      'chunks': chunks.length,
      'oldGen': committed?.generation,
      'oldChunks': committed?.count,
    });
    // Immutable generation: the committed index's chunks are never touched.
    for (var i = 0; i < chunks.length; i++) {
      await _records.writeRecord(_chunkScope(key, generation, i), {
        'v': 1,
        'data': base64Encode(chunks[i]),
      });
    }
    // Single-record atomic commit point (native fsync + rename).
    await _records.writeRecord(_scope(key, 'index'), {
      'v': 1,
      'gen': generation,
      'chunks': chunks.length,
      'length': bytes.length,
      'sha256': sha256.convert(bytes).toString(),
    });
    // Reclaim the superseded generation only after the commit.
    if (committed != null) {
      for (var i = 0; i < committed.count; i++) {
        await _records.removeRecord(_chunkScope(key, committed.generation, i));
      }
    }
    await _records.removeRecord(_scope(key, 'pending'));
  }

  Future<void> remove(String key) async {
    final index = await _readIndex(key);
    final journal = await _readRecordQuietly(_scope(key, 'pending'));
    await _records.removeRecord(_scope(key, 'index'));
    await _records.removeRecord(_scope(key, 'pending'));
    // Delete every generation the index or journal can still name. This is
    // the escape hatch for damaged records, so parsing stays best-effort:
    // the key becomes unreadable even when some orphaned bytes cannot be
    // named any more.
    final counts = <int, int>{};
    void addGeneration(Object? generation, Object? count) {
      if (count is! int || count < 0 || count > maxChunks) return;
      final gen = generation is int && generation >= 0 ? generation : 0;
      counts[gen] = (counts[gen] ?? 0) > count ? counts[gen]! : count;
    }

    addGeneration(index?['gen'], index?['chunks']);
    addGeneration(journal?['gen'], journal?['chunks']);
    addGeneration(journal?['oldGen'], journal?['oldChunks']);
    for (final entry in counts.entries) {
      for (var i = 0; i < entry.value; i++) {
        await _records.removeRecord(_chunkScope(key, entry.key, i));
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
