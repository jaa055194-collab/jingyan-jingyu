/// Typed request, receipt, version, card and port payloads for the R3/D2
/// document pipeline.
library;

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_documents/jingyu_documents.dart';

import 'format.dart';

/// Typed invalid-argument failure while decoding `create_document` arguments.
final class DocumentArgumentException implements Exception {
  const DocumentArgumentException(this.code, this.message);

  final String code;
  final String message;

  @override
  String toString() => 'DocumentArgumentException($code): $message';
}

/// Optional delivery target named in the request. Naming a target never sends
/// anything: sending to any conversation requires its own owner approval.
final class DocumentTarget {
  const DocumentTarget({required this.conversationId});

  final String conversationId;

  Map<String, Object?> toJson() => {'conversationId': conversationId};

  @override
  bool operator ==(Object other) =>
      other is DocumentTarget && other.conversationId == conversationId;

  @override
  int get hashCode => conversationId.hashCode;

  @override
  String toString() => 'DocumentTarget($conversationId)';

  static DocumentTarget? tryParse(Object? raw) {
    if (raw == null) return null;
    if (raw is! Map) {
      throw const DocumentArgumentException(
        DocumentPipelineErrorCode.invalidArguments,
        'target must be an object',
      );
    }
    final keys = raw.keys.toList();
    if (keys.any((key) => key != 'conversationId') || keys.length != 1) {
      throw const DocumentArgumentException(
        DocumentPipelineErrorCode.invalidArguments,
        'target must contain only conversationId',
      );
    }
    final conversationId = raw['conversationId'];
    if (conversationId is! String || conversationId.trim().isEmpty) {
      throw const DocumentArgumentException(
        DocumentPipelineErrorCode.invalidArguments,
        'target.conversationId must be a non-empty string',
      );
    }
    return DocumentTarget(conversationId: conversationId);
  }
}

/// Decoded and semantically validated `create_document` request.
///
/// Ownership (`ownerId` / `aiProfileId`) comes from the authenticated
/// [ToolInvocation], never from model-provided arguments.
final class DocumentCreateRequest {
  const DocumentCreateRequest({
    required this.ownerId,
    required this.aiProfileId,
    required this.format,
    required this.name,
    required this.ir,
    this.baseArtifactId,
    this.baseVersion,
    this.target,
  });

  final String ownerId;
  final String aiProfileId;
  final String format;
  final String name;

  /// Raw JSON-compatible IR map; still needs [validateDocumentIr].
  final Map<String, Object?> ir;

  /// Earlier artifact id being continued (with [baseVersion]), or null for a
  /// brand-new artifact.
  final String? baseArtifactId;
  final int? baseVersion;

  /// Optional conversation target that later needs a separate send approval.
  final DocumentTarget? target;

  bool get continuesExisting => baseArtifactId != null;

  DocumentFormatInfo get formatInfo => documentFormatInfo(format)!;

  /// Parses [arguments] (already schema-checked by the adapter or by
  /// [validateJingyuToolArguments]) into a request. Unknown keys are rejected
  /// again here so a direct caller cannot bypass the shared schema.
  factory DocumentCreateRequest.fromArguments({
    required String ownerId,
    required String aiProfileId,
    required Map<String, Object?> arguments,
  }) {
    const allowed = {
      'format',
      'name',
      'ir',
      'baseArtifactId',
      'baseVersion',
      'target',
    };
    for (final key in arguments.keys) {
      if (!allowed.contains(key)) {
        throw DocumentArgumentException(
          DocumentPipelineErrorCode.invalidArguments,
          'unexpected argument: $key',
        );
      }
    }
    final rawFormat = arguments['format'];
    if (rawFormat is! String || documentFormatInfo(rawFormat) == null) {
      throw const DocumentArgumentException(
        DocumentPipelineErrorCode.unsupportedFormat,
        'format must be docx, xlsx, pptx, html or markdown',
      );
    }
    final rawName = arguments['name'];
    if (rawName is! String) {
      throw const DocumentArgumentException(
        DocumentPipelineErrorCode.invalidName,
        'name must be a string',
      );
    }
    final nameError = validateDocumentName(rawName);
    if (nameError != null) {
      throw DocumentArgumentException(
        DocumentPipelineErrorCode.invalidName,
        nameError,
      );
    }
    final rawIr = arguments['ir'];
    if (rawIr is! Map) {
      throw const DocumentArgumentException(
        DocumentPipelineErrorCode.invalidDocumentIr,
        'ir must be an object',
      );
    }
    final ir = <String, Object?>{};
    for (final entry in rawIr.entries) {
      final key = entry.key;
      if (key is! String) {
        throw const DocumentArgumentException(
          DocumentPipelineErrorCode.invalidDocumentIr,
          'ir keys must be strings',
        );
      }
      ir[key] = entry.value;
    }
    final rawBaseId = arguments['baseArtifactId'];
    final rawBaseVersion = arguments['baseVersion'];
    String? baseArtifactId;
    int? baseVersion;
    if (rawBaseId != null) {
      if (rawBaseId is! String) {
        throw const DocumentArgumentException(
          DocumentPipelineErrorCode.invalidArtifactId,
          'baseArtifactId must be a string',
        );
      }
      final error = validateDocumentArtifactId(rawBaseId);
      if (error != null) {
        throw DocumentArgumentException(
          DocumentPipelineErrorCode.invalidArtifactId,
          error,
        );
      }
      baseArtifactId = rawBaseId;
    }
    if (rawBaseVersion != null) {
      if (rawBaseVersion is! int || rawBaseVersion < 1) {
        throw const DocumentArgumentException(
          DocumentPipelineErrorCode.invalidArguments,
          'baseVersion must be an integer >= 1',
        );
      }
      baseVersion = rawBaseVersion;
    }
    if ((baseArtifactId == null) != (baseVersion == null)) {
      throw const DocumentArgumentException(
        DocumentPipelineErrorCode.invalidArguments,
        'baseArtifactId and baseVersion must be provided together',
      );
    }
    final target = (() {
      try {
        return DocumentTarget.tryParse(arguments['target']);
      } on DocumentArgumentException {
        rethrow;
      }
    })();
    return DocumentCreateRequest(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
      format: rawFormat,
      name: rawName,
      ir: Map.unmodifiable(ir),
      baseArtifactId: baseArtifactId,
      baseVersion: baseVersion,
      target: target,
    );
  }
}

/// Reference to bytes written to final storage before the database commit.
final class DocumentBlobRef {
  const DocumentBlobRef({
    required this.storageKey,
    required this.size,
    required this.sha256,
  });

  /// Opaque storage key owned by the persistence implementation.
  final String storageKey;
  final int size;
  final String sha256;

  Map<String, Object?> toJson() => {
    'storageKey': storageKey,
    'size': size,
    'sha256': sha256,
  };
}

/// Input for [DocumentPersistence.storeBlob].
final class DocumentBlobWrite {
  const DocumentBlobWrite({
    required this.ownerId,
    required this.aiProfileId,
    required this.callKey,
    required this.artifactId,
    required this.version,
    required this.format,
    required this.name,
    required this.mime,
    required this.sha256,
    required this.bytes,
  });

  final String ownerId;
  final String aiProfileId;
  final String callKey;
  final String artifactId;
  final int version;
  final String format;
  final String name;
  final String mime;
  final String sha256;
  final List<int> bytes;
}

/// One immutable artifact version committed in the business transaction.
final class DocumentArtifactVersion {
  const DocumentArtifactVersion({
    required this.ownerId,
    required this.aiProfileId,
    required this.artifactId,
    required this.version,
    required this.format,
    required this.name,
    required this.mime,
    required this.size,
    required this.sha256,
    required this.storageKey,
    required this.previewRef,
    required this.callKey,
    required this.createdAtMs,
    this.baseVersion,
    this.target,
    this.delivery = DocumentDeliveryState.library,
  });

  final String ownerId;
  final String aiProfileId;
  final String artifactId;
  final int version;
  final int? baseVersion;
  final String format;
  final String name;
  final String mime;
  final int size;
  final String sha256;
  final String storageKey;

  /// A2 content-reference id used for authorized reads and previews.
  final String previewRef;
  final String callKey;
  final int createdAtMs;
  final DocumentTarget? target;
  final String delivery;
}

/// Owner-private artifact card. Exactly one card exists per
/// `(ownerId, aiProfileId, artifactId)`; a new version refreshes that card.
final class OwnerDocumentCard {
  const OwnerDocumentCard({
    required this.ownerId,
    required this.aiProfileId,
    required this.artifactId,
    required this.version,
    required this.format,
    required this.name,
    required this.mime,
    required this.size,
    required this.sha256,
    required this.previewRef,
    required this.updatedAtMs,
  });

  final String ownerId;
  final String aiProfileId;
  final String artifactId;
  final int version;
  final String format;
  final String name;
  final String mime;
  final int size;
  final String sha256;
  final String previewRef;
  final int updatedAtMs;

  String get cardKey => '$ownerId|$aiProfileId|$artifactId';

  Map<String, Object?> toJson() => {
    'ownerId': ownerId,
    'aiProfileId': aiProfileId,
    'artifactId': artifactId,
    'version': version,
    'format': format,
    'name': name,
    'mime': mime,
    'size': size,
    'sha256': sha256,
    'previewRef': previewRef,
    'updatedAtMs': updatedAtMs,
  };
}

/// Request for the single business transaction that publishes a document.
final class DocumentCommit {
  const DocumentCommit({
    required this.receiptId,
    required this.ownerId,
    required this.aiProfileId,
    required this.callKey,
    required this.argumentsDigest,
    required this.artifactId,
    required this.version,
    required this.format,
    required this.name,
    required this.mime,
    required this.size,
    required this.sha256,
    required this.blob,
    required this.delivery,
    required this.createdAtMs,
    this.baseVersion,
    this.target,
  });

  final String receiptId;
  final String ownerId;
  final String aiProfileId;
  final String callKey;
  final String argumentsDigest;
  final String artifactId;
  final int version;
  final int? baseVersion;
  final String format;
  final String name;
  final String mime;
  final int size;
  final String sha256;
  final DocumentBlobRef blob;
  final String delivery;
  final int createdAtMs;
  final DocumentTarget? target;
}

/// Durable, immutable receipt for one committed `create_document` call.
final class StoredDocumentReceipt {
  const StoredDocumentReceipt({
    required this.receiptId,
    required this.callKey,
    required this.argumentsDigest,
    required this.ownerId,
    required this.aiProfileId,
    required this.artifactId,
    required this.version,
    required this.format,
    required this.name,
    required this.mime,
    required this.bytes,
    required this.sha256,
    required this.previewRef,
    required this.delivery,
    required this.createdAtMs,
    this.baseVersion,
    this.target,
  });

  final String receiptId;
  final String callKey;
  final String argumentsDigest;
  final String ownerId;
  final String aiProfileId;
  final String artifactId;
  final int version;
  final int? baseVersion;
  final String format;
  final String name;
  final String mime;
  final int bytes;
  final String sha256;
  final String previewRef;
  final String delivery;
  final int createdAtMs;
  final DocumentTarget? target;

  /// Wire shape of the shared `create_document` output ([DocumentReceipt]).
  Map<String, Object?> toReceiptOutput() => {
    'artifactId': artifactId,
    'version': version,
    'bytes': bytes,
    'digest': sha256,
    'previewRef': previewRef,
    'delivery': delivery,
  };

  DocumentReceipt toDocumentReceipt() => DocumentReceipt(
    artifactId: artifactId,
    version: version,
    bytes: bytes,
    digest: sha256,
    previewRef: previewRef,
    delivery: delivery,
  );

  Map<String, Object?> toJson() => {
    'receiptId': receiptId,
    'callKey': callKey,
    'argumentsDigest': argumentsDigest,
    'ownerId': ownerId,
    'aiProfileId': aiProfileId,
    'artifactId': artifactId,
    'version': version,
    'baseVersion': baseVersion,
    'format': format,
    'name': name,
    'mime': mime,
    'bytes': bytes,
    'sha256': sha256,
    'previewRef': previewRef,
    'delivery': delivery,
    'createdAtMs': createdAtMs,
    'target': target?.toJson(),
  };
}

/// Why a persistence commit was rejected because another version won.
final class DocumentArtifactConflict implements Exception {
  const DocumentArtifactConflict([this.message = 'artifact_version_conflict']);

  final String message;

  @override
  String toString() => 'DocumentArtifactConflict($message)';
}

/// Why a persistence commit was rejected because the same call id was already
/// committed with different arguments.
final class DocumentCallConflict implements Exception {
  const DocumentCallConflict([this.message = 'call_conflict']);

  final String message;

  @override
  String toString() => 'DocumentCallConflict($message)';
}

/// Phase of an admission check.
enum DocumentAdmissionPhase {
  /// Before any byte is generated: fail fast when revoked/over quota.
  beforeGenerate,

  /// After generation/validation, before the final blob is stored and the
  /// business transaction commits: re-read live authorization and quota.
  beforeCommit,
}

/// Input to [DocumentAdmission.admit].
final class DocumentAdmissionRequest {
  const DocumentAdmissionRequest({
    required this.phase,
    required this.ownerId,
    required this.aiProfileId,
    required this.runId,
    required this.callId,
    required this.request,
    required this.ir,
    required this.usage,
    required this.artifactId,
    required this.version,
    this.baseVersion,
    this.estimatedBytes,
    this.actualBytes,
  });

  final DocumentAdmissionPhase phase;
  final String ownerId;
  final String aiProfileId;
  final String runId;
  final String callId;
  final DocumentCreateRequest request;
  final DocumentIr ir;
  final DocumentUsage usage;
  final String artifactId;
  final int version;
  final int? baseVersion;

  /// Heuristic expected size, known before generation.
  final int? estimatedBytes;

  /// Real generated size, known before commit.
  final int? actualBytes;
}

/// Admission decision.
final class DocumentAdmissionDecision {
  const DocumentAdmissionDecision.allow() : allowed = true, code = null;
  const DocumentAdmissionDecision.deny(String this.code) : allowed = false;

  final bool allowed;

  /// Machine code when denied: `revoked`, `quota_exceeded`, or any stable
  /// deployment-specific reason (surfaced as [DocumentPipelineErrorCode.admissionDenied]
  /// when null).
  final String? code;
}

/// Admission/quota recheck port. Implementations must read live state on every
/// call; returning [DocumentAdmissionDecision.allow] earlier never caches.
abstract interface class DocumentAdmission {
  Future<DocumentAdmissionDecision> admit(DocumentAdmissionRequest request);
}
