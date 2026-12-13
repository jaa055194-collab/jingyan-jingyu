import 'dart:convert';
import 'dart:typed_data';

import 'package:jingyu_core/jingyu_core.dart';

import '../../storage/cipher.dart';
import '../../storage/database.dart';

/// What a stored vector points at. The two kinds never share a row.
enum RecallSourceKind { memory, message }

/// One decrypted vector row. Never carries text: callers still have to read
/// and verify the canonical source before using it as evidence.
final class StoredEmbedding {
  const StoredEmbedding({
    required this.sourceId,
    required this.vector,
    required this.dimensions,
    required this.sourceRevision,
    required this.contentHash,
    required this.updatedAt,
  });

  final String sourceId;
  final List<double> vector;
  final int dimensions;
  final String sourceRevision;
  final String contentHash;
  final DateTime updatedAt;
}

/// Encrypted exact-vector storage for owner-private memory and messages.
///
/// The vector is written as an authenticated AES-GCM envelope whose plaintext
/// is the base64 of a little-endian float32 buffer. The database therefore
/// stores a BLOB of sealed text: no JSON, no plaintext floats. Scope filters
/// run in SQL before any decryption, and the model key is part of the primary
/// key so vectors from different models are never compared.
final class MemoryEmbeddingStore {
  MemoryEmbeddingStore({
    required Database database,
    required ColumnCipher cipher,
    required this.modelKey,
    Clock? clock,
  }) : _database = database,
       _cipher = cipher,
       _clock = clock ?? const SystemClock();

  final Database _database;
  final ColumnCipher _cipher;
  final String modelKey;
  final Clock _clock;

  static const int maxDimensions = 4096;
  static final RegExp _id = RegExp(r'^[A-Za-z0-9_:.@-]{1,160}$');
  static final RegExp _modelKeyPattern = RegExp(r'^[A-Za-z0-9_.:+-]{1,160}$');
  static final RegExp _revision = RegExp(r'^[A-Za-z0-9_.:-]{1,160}$');

  String _aad({
    required String owner,
    required String aiProfileId,
    required String scopeKey,
    required RecallSourceKind sourceKind,
    required String sourceId,
  }) => jsonEncode(<String>[
    'memory-recall-embedding:v1',
    owner,
    aiProfileId,
    scopeKey,
    sourceKind.name,
    sourceId,
    modelKey,
  ]);

  bool _valid(
    String owner,
    String aiProfileId,
    String scopeKey,
    String sourceId,
    List<double> vector,
    String sourceRevision,
    String contentHash,
  ) =>
      _modelKeyPattern.hasMatch(modelKey) &&
      _id.hasMatch(owner) &&
      _id.hasMatch(aiProfileId) &&
      _id.hasMatch(scopeKey) &&
      _id.hasMatch(sourceId) &&
      _revision.hasMatch(sourceRevision) &&
      _revision.hasMatch(contentHash) &&
      vector.isNotEmpty &&
      vector.length <= maxDimensions &&
      vector.every((value) => value.isFinite);

  Future<Result<void>> upsert({
    required String owner,
    required String aiProfileId,
    required String scopeKey,
    required RecallSourceKind sourceKind,
    required String sourceId,
    required List<double> vector,
    required String sourceRevision,
    required String contentHash,
  }) async {
    if (!_valid(
      owner,
      aiProfileId,
      scopeKey,
      sourceId,
      vector,
      sourceRevision,
      contentHash,
    )) {
      return err(FailureCode.invalidArgument, 'Invalid embedding row');
    }
    final sealed = _cipher.encrypt(
      base64Encode(_encodeFloat32(vector)),
      aad: _aad(
        owner: owner,
        aiProfileId: aiProfileId,
        scopeKey: scopeKey,
        sourceKind: sourceKind,
        sourceId: sourceId,
      ),
    );
    final now = _clock.now().toUtc().toIso8601String();
    try {
      await _database.execute(
        '''
INSERT INTO memory_embeddings
(owner_id, ai_profile_id, scope_key, source_kind, source_id,
 embedding_model_key, dimensions, vector, content_hash, source_revision,
 created_at, updated_at)
VALUES (?,?,?,?,?,?,?,?,?,?,?,?)
ON CONFLICT(owner_id, ai_profile_id, scope_key, source_kind, source_id,
            embedding_model_key)
DO UPDATE SET dimensions=excluded.dimensions, vector=excluded.vector,
 content_hash=excluded.content_hash, source_revision=excluded.source_revision,
 updated_at=excluded.updated_at''',
        [
          owner,
          aiProfileId,
          scopeKey,
          sourceKind.name,
          sourceId,
          modelKey,
          vector.length,
          Uint8List.fromList(utf8.encode(sealed)),
          contentHash,
          sourceRevision,
          now,
          now,
        ],
      );
    } catch (_) {
      return err(FailureCode.internal, 'Embedding storage unavailable');
    }
    return const Ok(null);
  }

  /// Scoped read: SQL narrows owner/AI/scope/kind/model before decrypting.
  /// Corrupt, wrong-dimension or non-finite rows are skipped, never thrown.
  Future<Result<List<StoredEmbedding>>> read({
    required String owner,
    required String aiProfileId,
    required String scopeKey,
    required RecallSourceKind sourceKind,
    Iterable<String>? sourceIds,
    int limit = 200,
  }) async {
    if (!_modelKeyPattern.hasMatch(modelKey) ||
        !_id.hasMatch(owner) ||
        !_id.hasMatch(aiProfileId) ||
        !_id.hasMatch(scopeKey) ||
        limit < 1 ||
        limit > 1000) {
      return err(FailureCode.invalidArgument, 'Invalid embedding query');
    }
    final args = <Object?>[
      owner,
      aiProfileId,
      scopeKey,
      sourceKind.name,
      modelKey,
    ];
    var sql =
        'SELECT source_id, vector, dimensions, source_revision, content_hash, '
        'updated_at FROM memory_embeddings WHERE owner_id=? AND ai_profile_id=? '
        'AND scope_key=? AND source_kind=? AND embedding_model_key=?';
    final ids = sourceIds?.toSet().toList();
    if (ids != null) {
      if (ids.isEmpty) return const Ok([]);
      sql += ' AND source_id IN (${List.filled(ids.length, '?').join(',')})';
      args.addAll(ids);
    }
    sql += ' ORDER BY updated_at DESC, source_id LIMIT ?';
    args.add(limit);
    List<Map<String, Object?>> rows;
    try {
      rows = await _database.query(sql, args);
    } catch (_) {
      return err(FailureCode.internal, 'Embedding storage unavailable');
    }
    final result = <StoredEmbedding>[];
    for (final row in rows) {
      final sourceId = row['source_id'] as String;
      final dimensions = row['dimensions'] as int;
      final raw = row['vector'];
      if (raw is! List<int> || dimensions < 1) continue;
      final plain = _cipher.decrypt(
        utf8.decode(raw),
        aad: _aad(
          owner: owner,
          aiProfileId: aiProfileId,
          scopeKey: scopeKey,
          sourceKind: sourceKind,
          sourceId: sourceId,
        ),
      );
      if (plain.isErr) continue;
      final List<double> vector;
      try {
        vector = _decodeFloat32(base64Decode(plain.value));
      } on FormatException {
        continue;
      }
      if (vector.length != dimensions ||
          vector.any((value) => !value.isFinite)) {
        continue;
      }
      result.add(
        StoredEmbedding(
          sourceId: sourceId,
          vector: vector,
          dimensions: dimensions,
          sourceRevision: row['source_revision']! as String,
          contentHash: row['content_hash']! as String,
          updatedAt: DateTime.parse(row['updated_at']! as String),
        ),
      );
    }
    return Ok(List.unmodifiable(result));
  }

  Future<void> deleteSource({
    required String owner,
    required String aiProfileId,
    required String scopeKey,
    required RecallSourceKind sourceKind,
    required String sourceId,
  }) => _database.execute(
    'DELETE FROM memory_embeddings WHERE owner_id=? AND ai_profile_id=? '
    'AND scope_key=? AND source_kind=? AND source_id=? AND embedding_model_key=?',
    [owner, aiProfileId, scopeKey, sourceKind.name, sourceId, modelKey],
  );

  Future<void> deleteScope({
    required String owner,
    required String aiProfileId,
    required String scopeKey,
  }) => _database.execute(
    'DELETE FROM memory_embeddings WHERE owner_id=? AND ai_profile_id=? '
    'AND scope_key=?',
    [owner, aiProfileId, scopeKey],
  );

  Future<int> count({
    required String owner,
    required String aiProfileId,
    required String scopeKey,
    RecallSourceKind? sourceKind,
    String? modelKey,
  }) async {
    final rows = await _database.query(
      'SELECT COUNT(*) AS n FROM memory_embeddings WHERE owner_id=? '
      'AND ai_profile_id=? AND scope_key=?'
      '${sourceKind == null ? '' : ' AND source_kind=?'}'
      '${modelKey == null ? '' : ' AND embedding_model_key=?'}',
      [
        owner,
        aiProfileId,
        scopeKey,
        ?sourceKind?.name,
        ?modelKey,
      ],
    );
    return rows.single['n']! as int;
  }

  static Uint8List _encodeFloat32(List<double> vector) {
    final bytes = ByteData(vector.length * 4);
    for (var i = 0; i < vector.length; i++) {
      bytes.setFloat32(i * 4, vector[i], Endian.little);
    }
    return bytes.buffer.asUint8List();
  }

  static List<double> _decodeFloat32(List<int> bytes) {
    if (bytes.isEmpty || bytes.length % 4 != 0) {
      throw const FormatException('invalid float32 buffer');
    }
    final data = ByteData.sublistView(Uint8List.fromList(bytes));
    return <double>[
      for (var offset = 0; offset < bytes.length; offset += 4)
        data.getFloat32(offset, Endian.little),
    ];
  }
}
