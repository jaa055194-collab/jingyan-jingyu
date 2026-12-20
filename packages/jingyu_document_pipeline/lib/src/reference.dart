/// In-memory reference implementations of the document pipeline ports.
///
/// These are for tests and for adapters (DSH/Android) that need a reference
/// contract; the production host uses its SQLite + attachment storage
/// implementation. They deliberately model the transactional guarantees the
/// real store must provide: atomic commit of version + card + receipt,
/// idempotent replay, base-version conflicts and staged-blob cleanup.
library;

import 'dart:typed_data';

import 'format.dart';
import 'models.dart';
import 'ports.dart';

final class _MemoryTempFile implements DocumentTempFile {
  _MemoryTempFile(this.id, this._area);

  @override
  final String id;
  final InMemoryDocumentTempArea _area;
  final BytesBuilder _bytes = BytesBuilder(copy: false);
  bool _deleted = false;

  @override
  Future<void> write(List<int> chunk) async {
    if (_deleted) throw StateError('temp file $id already deleted');
    _bytes.add(chunk);
  }

  @override
  Future<List<int>> readAll() async => _bytes.toBytes();

  @override
  Future<void> delete() async {
    if (_deleted) return;
    _deleted = true;
    _area._deletedIds.add(id);
    _area._active.remove(id);
  }
}

/// In-memory private temp area that tracks opened/active/deleted files so
/// tests can prove cancellation and failure paths clean up.
final class InMemoryDocumentTempArea implements DocumentTempArea {
  final Map<String, _MemoryTempFile> _active = {};
  final List<String> _deletedIds = [];
  int _next = 1;

  /// Number of temp files opened so far.
  int openedCount = 0;

  /// Temp files that currently exist (not yet deleted).
  int get activeCount => _active.length;

  /// Ids of temp files deleted so far, in deletion order.
  List<String> get deletedIds => List.unmodifiable(_deletedIds);

  @override
  Future<DocumentTempFile> open({
    required String ownerId,
    required String aiProfileId,
    required String callKey,
  }) async {
    final id = 'tmp_${_next++}';
    final file = _MemoryTempFile(id, this);
    _active[id] = file;
    openedCount++;
    return file;
  }
}

/// Programmable admission policy for tests.
final class StaticDocumentAdmission implements DocumentAdmission {
  StaticDocumentAdmission({this.allowed = true, this.denyCode, this.onAdmit});

  bool allowed;
  String? denyCode;

  /// Optional per-request override; when null [allowed]/[denyCode] apply.
  DocumentAdmissionDecision Function(DocumentAdmissionRequest request)? onAdmit;

  /// Every admission request in call order.
  final List<DocumentAdmissionRequest> requests = [];

  @override
  Future<DocumentAdmissionDecision> admit(DocumentAdmissionRequest request) async {
    requests.add(request);
    final override = onAdmit;
    if (override != null) return override(request);
    return allowed
        ? const DocumentAdmissionDecision.allow()
        : DocumentAdmissionDecision.deny(
            denyCode ?? DocumentPipelineErrorCode.admissionDenied,
          );
  }
}

final class _StagedBlob {
  _StagedBlob(this.write);

  final DocumentBlobWrite write;
  late final Uint8List bytes = Uint8List.fromList(write.bytes);
}

/// In-memory document persistence with transactional commit semantics.
final class InMemoryDocumentPersistence implements DocumentPersistence {
  final Map<String, StoredDocumentReceipt> _receipts = {};
  final Map<String, List<DocumentArtifactVersion>> _versions = {};
  final Map<String, OwnerDocumentCard> _cards = {};
  final Map<String, _StagedBlob> _staged = {};
  final Map<String, Uint8List> _blobs = {};
  final List<DocumentCommit> commitLog = [];

  int storeBlobCalls = 0;
  int commitCalls = 0;
  int discardBlobCalls = 0;

  /// If set, the next [storeBlob] throws this error (without storing bytes).
  Object? nextStoreBlobError;

  /// If set, the next [commit] throws this error before committing anything.
  Object? nextCommitError;

  /// When true, the next [commit] commits everything and then throws (models
  /// a commit whose acknowledgement was lost).
  bool throwAfterNextCommit = false;

  String _artifactKey(String ownerId, String aiProfileId, String artifactId) =>
      '$ownerId|$aiProfileId|$artifactId';

  @override
  Future<StoredDocumentReceipt?> findReceipt(String callKey) async =>
      _receipts[callKey];

  @override
  Future<int?> currentVersion({
    required String ownerId,
    required String aiProfileId,
    required String artifactId,
  }) async {
    final rows = _versions[_artifactKey(ownerId, aiProfileId, artifactId)];
    if (rows == null || rows.isEmpty) return null;
    return rows.last.version;
  }

  @override
  Future<DocumentBlobRef> storeBlob(DocumentBlobWrite write) async {
    storeBlobCalls++;
    final error = nextStoreBlobError;
    if (error != null) {
      nextStoreBlobError = null;
      throw error;
    }
    final key =
        'blob|${write.ownerId}|${write.aiProfileId}|${write.artifactId}|'
        'v${write.version}|${write.callKey}';
    _staged[key] = _StagedBlob(write);
    return DocumentBlobRef(
      storageKey: key,
      size: write.bytes.length,
      sha256: write.sha256,
    );
  }

  @override
  Future<StoredDocumentReceipt> commit(DocumentCommit commit) async {
    commitCalls++;
    final error = nextCommitError;
    if (error != null) {
      nextCommitError = null;
      throw error;
    }
    final existing = _receipts[commit.callKey];
    if (existing != null) {
      if (existing.argumentsDigest != commit.argumentsDigest) {
        throw const DocumentCallConflict();
      }
      return existing;
    }
    final staged = _staged[commit.blob.storageKey];
    if (staged == null) {
      throw StateError('blob ${commit.blob.storageKey} is not staged');
    }
    if (staged.bytes.length != commit.size ||
        staged.write.sha256 != commit.sha256) {
      throw StateError('staged blob does not match commit size/digest');
    }
    final key = _artifactKey(
      commit.ownerId,
      commit.aiProfileId,
      commit.artifactId,
    );
    final rows = _versions.putIfAbsent(key, () => []);
    final current = rows.isEmpty ? null : rows.last.version;
    if (commit.version == 1) {
      if (current != null) throw const DocumentArtifactConflict();
      if (commit.baseVersion != null) throw const DocumentArtifactConflict();
    } else {
      if (commit.baseVersion == null ||
          current == null ||
          current != commit.baseVersion ||
          commit.version != commit.baseVersion! + 1) {
        throw const DocumentArtifactConflict();
      }
    }
    final previewRef = 'ref_${commit.artifactId}_v${commit.version}';
    final version = DocumentArtifactVersion(
      ownerId: commit.ownerId,
      aiProfileId: commit.aiProfileId,
      artifactId: commit.artifactId,
      version: commit.version,
      baseVersion: commit.baseVersion,
      format: commit.format,
      name: commit.name,
      mime: commit.mime,
      size: commit.size,
      sha256: commit.sha256,
      storageKey: commit.blob.storageKey,
      previewRef: previewRef,
      callKey: commit.callKey,
      createdAtMs: commit.createdAtMs,
      target: commit.target,
      delivery: commit.delivery,
    );
    rows.add(version);
    _cards[key] = OwnerDocumentCard(
      ownerId: commit.ownerId,
      aiProfileId: commit.aiProfileId,
      artifactId: commit.artifactId,
      version: commit.version,
      format: commit.format,
      name: commit.name,
      mime: commit.mime,
      size: commit.size,
      sha256: commit.sha256,
      previewRef: previewRef,
      updatedAtMs: commit.createdAtMs,
    );
    final receipt = StoredDocumentReceipt(
      receiptId: commit.receiptId,
      callKey: commit.callKey,
      argumentsDigest: commit.argumentsDigest,
      ownerId: commit.ownerId,
      aiProfileId: commit.aiProfileId,
      artifactId: commit.artifactId,
      version: commit.version,
      baseVersion: commit.baseVersion,
      format: commit.format,
      name: commit.name,
      mime: commit.mime,
      bytes: commit.size,
      sha256: commit.sha256,
      previewRef: previewRef,
      delivery: commit.delivery,
      createdAtMs: commit.createdAtMs,
      target: commit.target,
    );
    _receipts[commit.callKey] = receipt;
    _blobs[commit.blob.storageKey] = staged.bytes;
    _staged.remove(commit.blob.storageKey);
    commitLog.add(commit);
    if (throwAfterNextCommit) {
      throwAfterNextCommit = false;
      throw StateError('simulated lost commit acknowledgement');
    }
    return receipt;
  }

  @override
  Future<void> discardBlob(DocumentBlobRef blob) async {
    discardBlobCalls++;
    _staged.remove(blob.storageKey);
  }

  @override
  Future<void> discardStaged({
    required String ownerId,
    required String aiProfileId,
    required String callKey,
  }) async {
    _staged.removeWhere(
      (_, staged) =>
          staged.write.callKey == callKey &&
          staged.write.ownerId == ownerId &&
          staged.write.aiProfileId == aiProfileId,
    );
  }

  @override
  Future<List<OwnerDocumentCard>> listOwnerCards({
    required String ownerId,
    required String aiProfileId,
  }) async {
    final cards = _cards.values
        .where(
          (card) =>
              card.ownerId == ownerId && card.aiProfileId == aiProfileId,
        )
        .toList()
      ..sort((a, b) {
        final byTime = b.updatedAtMs.compareTo(a.updatedAtMs);
        return byTime != 0 ? byTime : a.artifactId.compareTo(b.artifactId);
      });
    return cards;
  }

  // --- Test inspection helpers ------------------------------------------------

  /// All committed versions of one artifact, oldest first.
  List<DocumentArtifactVersion> versionsFor(
    String ownerId,
    String aiProfileId,
    String artifactId,
  ) => List.unmodifiable(
    _versions[_artifactKey(ownerId, aiProfileId, artifactId)] ??
        const <DocumentArtifactVersion>[],
  );

  /// Bytes of a committed artifact version, or null when unknown.
  List<int>? committedBytes(
    String ownerId,
    String aiProfileId,
    String artifactId,
    int version,
  ) {
    final rows = _versions[_artifactKey(ownerId, aiProfileId, artifactId)];
    if (rows == null) return null;
    for (final row in rows) {
      if (row.version == version) return _blobs[row.storageKey];
    }
    return null;
  }

  /// Number of staged (stored but not yet committed) blobs.
  int get stagedBlobCount => _staged.length;

  /// Number of committed blobs.
  int get committedBlobCount => _blobs.length;

  /// Number of committed receipts.
  int get receiptCount => _receipts.length;

  /// Number of owner cards across all artifacts.
  int get cardCount => _cards.length;
}
