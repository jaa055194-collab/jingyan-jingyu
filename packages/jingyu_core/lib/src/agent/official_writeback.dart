/// R3/G4b official-session write-back contracts, stable operation keys,
/// artifact versions, delivery preview approval and retry rules.
///
/// Pure Dart: shared by the client coordinator, the host write-back service and
/// the tests. It never performs I/O and never stores message text or persona
/// text; only stable IDs, digests, bounded previews and receipts leave a layer.
///
/// Identity model (GPT大人 G4b alignment, 2026-12-18):
///  * the business key is `ownerAccountId + aiProfileId + conversationId +
///    stableTurnId + eventKind + stableSourceId`; DSH session ID, session
///    generation, auth generation and event/call IDs are association evidence
///    and stale-submission fences only;
///  * question/answer use the stable source ID; artifacts use
///    `artifactId + version`;
///  * same key + same digest returns the original receipt; same key + different
///    digest is a conflict; a new generation can query existing receipts but an
///    old generation may never create a new write-back;
///  * artifact edits create a new version (v1 → v2) with `baseVersion`
///    checked; an older base version is rejected and never overwrites.
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../../r3_contracts.dart' show R3Json;

/// Maximum automatic attempts for an uncommitted transient failure (M1 rule).
const int officialWritebackMaxAttempts = 5;

/// Maximum runes shown in one preview field.
const int officialWritebackPreviewMaxRunes = 280;

/// Preview approval TTL (same two-minute window as G4a approvals).
const int officialWritebackPreviewTtlMs = 2 * 60 * 1000;

/// Upper bound the public host accepts for inline artifact bytes.
const int officialWritebackMaxArtifactBytes = 512 * 1024;

Never _bad(String key) => throw FormatException('invalid_field: $key');

String _text(Object? value, String key, {bool allowEmpty = false}) {
  if (value is! String) _bad(key);
  if (!allowEmpty && value.trim().isEmpty) _bad(key);
  return value;
}

int _int(Object? value, String key, {int min = 0}) {
  if (value is! int || value < min) _bad(key);
  return value;
}

int? _optInt(Object? value, String key, {int min = 0}) {
  if (value == null) return null;
  return _int(value, key, min: min);
}

bool _bool(Object? value, String key) {
  if (value is! bool) _bad(key);
  return value;
}

Map<String, Object?> _map(Object? value, String key) {
  if (value is! Map) _bad(key);
  final out = <String, Object?>{};
  for (final entry in value.entries) {
    if (entry.key is! String) _bad(key);
    out[entry.key as String] = entry.value;
  }
  return out;
}

String _sha256(String input) => sha256.convert(utf8.encode(input)).toString();

bool _isHexSha256(String value) =>
    RegExp(r'^[0-9a-f]{64}$').hasMatch(value);

bool _safeToken(String value) =>
    value.isNotEmpty &&
    value.length <= 160 &&
    RegExp(r'^[A-Za-z0-9._:@/\-]+$').hasMatch(value);

String _boundedPreview(String text) {
  final runes = text.runes.toList(growable: false);
  if (runes.length <= officialWritebackPreviewMaxRunes) return text;
  return String.fromCharCodes(runes.take(officialWritebackPreviewMaxRunes));
}

bool _previewTruncated(String text) =>
    text.runes.length > officialWritebackPreviewMaxRunes;

/// Which part of a turn is written back.
enum OfficialWritebackPart {
  question('question'),
  answer('answer'),
  artifact('artifact');

  const OfficialWritebackPart(this.wire);
  final String wire;

  static OfficialWritebackPart parse(Object? value) {
    for (final part in values) {
      if (part.wire == value) return part;
    }
    throw const FormatException('invalid_field: part');
  }
}

/// Where a write-back goes. A bound session defaults to [boundPrivateChat];
/// an independent session defaults to [standalone] (zero write-back) and only
/// an explicit share to [privateShare], [group] or [external] delivers a
/// result after preview approval.
enum OfficialWritebackTarget {
  boundPrivateChat('bound_private_chat'),
  standalone('standalone'),
  privateShare('private_share'),
  group('group'),
  external('external');

  const OfficialWritebackTarget(this.wire);
  final String wire;

  static OfficialWritebackTarget parse(Object? value) {
    for (final target in values) {
      if (target.wire == value) return target;
    }
    throw const FormatException('invalid_field: target');
  }

  /// Shares that need an explicit owner preview approval.
  bool get requiresPreview =>
      this == privateShare || this == group || this == external;
}

/// Retry classification for one failed write-back operation.
enum OfficialWritebackFailureKind {
  transient('transient'),
  unknown('unknown'),
  permanent('permanent'),
  stale('stale'),
  revoked('revoked');

  const OfficialWritebackFailureKind(this.wire);
  final String wire;

  static OfficialWritebackFailureKind parse(Object? value) {
    for (final kind in values) {
      if (kind.wire == value) return kind;
    }
    throw const FormatException('invalid_field: failureKind');
  }
}

/// One versioned artifact delivered with a turn.
///
/// [sha256] is the content digest of the file bytes; [digest] (the artifact
/// digest used for idempotency and version conflicts) covers the logical
/// identity and content metadata, never the transport attachment ID, so a
/// re-upload of the same bytes for a retry is still the same operation.
final class OfficialWritebackArtifact {
  const OfficialWritebackArtifact({
    required this.artifactId,
    required this.version,
    this.baseVersion,
    required this.name,
    required this.mime,
    this.attachmentId,
    this.contentBase64,
    this.sha256,
    this.size,
    this.sourceId,
  });

  final String artifactId;
  final int version;
  final int? baseVersion;
  final String name;
  final String mime;

  /// Source attachment (owner-uploaded or owner file) or inline content
  /// transport; excluded from [digest] so retries with a new upload match.
  final String? attachmentId;

  /// Inline base64 artifact bytes (alternative to [attachmentId]). Excluded
  /// from [digest]; the host verifies decoded size/sha256 and stages them as an
  /// AI-owned attachment. Max [officialWritebackMaxArtifactBytes] decoded.
  final String? contentBase64;
  final String? sha256;
  final int? size;

  /// Optional DSH-side stable artifact ID / event source (association only).
  final String? sourceId;

  /// Canonical content digest: identity, version/base version and content
  /// metadata. Never includes [attachmentId] or [sourceId].
  String get digest {
    final payload = <String, Object?>{
      'artifactId': artifactId,
      'version': version,
      'baseVersion': baseVersion,
      'name': name,
      'mime': mime,
      'sha256': sha256,
      'size': size,
    };
    return _sha256(jsonEncode(payload));
  }

  /// Validates the structural contract (throws [FormatException]).
  void validate() {
    if (!_safeToken(artifactId)) _bad('artifact.artifactId');
    if (version < 1) _bad('artifact.version');
    if (version == 1) {
      if (baseVersion != null) _bad('artifact.baseVersion');
    } else if (baseVersion != version - 1) {
      _bad('artifact.baseVersion');
    }
    if (name.trim().isEmpty || name.length > 255) _bad('artifact.name');
    if (mime.trim().isEmpty || mime.length > 255) _bad('artifact.mime');
    if (attachmentId != null && attachmentId!.trim().isEmpty) {
      _bad('artifact.attachmentId');
    }
    if (sha256 != null && !_isHexSha256(sha256!)) _bad('artifact.sha256');
    if (size != null && (size! < 0 || size! > 64 * 1024 * 1024)) {
      _bad('artifact.size');
    }
    if (sourceId != null && sourceId!.trim().isEmpty) _bad('artifact.sourceId');
    if (contentBase64 != null) {
      final List<int> decoded;
      try {
        decoded = base64.decode(contentBase64!);
      } on FormatException {
        _bad('artifact.contentBase64');
      }
      if (decoded.isEmpty || decoded.length > officialWritebackMaxArtifactBytes) {
        _bad('artifact.contentBase64');
      }
    }
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'artifactId': artifactId,
    'version': version,
    if (baseVersion != null) 'baseVersion': baseVersion,
    'name': name,
    'mime': mime,
    if (attachmentId != null) 'attachmentId': attachmentId,
    if (contentBase64 != null) 'contentBase64': contentBase64,
    if (sha256 != null) 'sha256': sha256,
    if (size != null) 'size': size,
    if (sourceId != null) 'sourceId': sourceId,
  };

  factory OfficialWritebackArtifact.fromJson(Object? raw) {
    final json = _map(raw, 'artifact');
    final artifact = OfficialWritebackArtifact(
      artifactId: _text(json['artifactId'], 'artifact.artifactId'),
      version: _int(json['version'], 'artifact.version', min: 1),
      baseVersion: _optInt(json['baseVersion'], 'artifact.baseVersion'),
      name: _text(json['name'], 'artifact.name'),
      mime: _text(json['mime'], 'artifact.mime'),
      attachmentId: json['attachmentId'] == null
          ? null
          : _text(json['attachmentId'], 'artifact.attachmentId'),
      contentBase64: json['contentBase64'] == null
          ? null
          : _text(json['contentBase64'], 'artifact.contentBase64'),
      sha256: json['sha256'] == null
          ? null
          : _text(json['sha256'], 'artifact.sha256'),
      size: _optInt(json['size'], 'artifact.size'),
      sourceId: json['sourceId'] == null
          ? null
          : _text(json['sourceId'], 'artifact.sourceId'),
    );
    artifact.validate();
    return artifact;
  }

  @override
  bool operator ==(Object other) =>
      other is OfficialWritebackArtifact &&
      other.artifactId == artifactId &&
      other.version == version &&
      other.baseVersion == baseVersion &&
      other.name == name &&
      other.mime == mime &&
      other.attachmentId == attachmentId &&
      other.contentBase64 == contentBase64 &&
      other.sha256 == sha256 &&
      other.size == size &&
      other.sourceId == sourceId;

  @override
  int get hashCode => Object.hash(
    artifactId,
    version,
    baseVersion,
    name,
    mime,
    attachmentId,
    contentBase64,
    sha256,
    size,
    sourceId,
  );
}

/// The turn result written back from the official DSH session.
///
/// [question] is a genuinely new question submitted in the official UI (never
/// an imported history turn or a plain Jingyu private-chat message); [answer]
/// is the final answer only (intermediate tool text is never written back);
/// [artifacts] are versioned file results.
final class OfficialWritebackTurn {
  const OfficialWritebackTurn({
    required this.turnKey,
    this.question,
    this.questionSourceId,
    this.answer,
    this.answerSourceId,
    this.artifacts = const <OfficialWritebackArtifact>[],
    this.occurredAtMs,
  });

  /// Stable business turn ID (from the trusted driver / official extension).
  final String turnKey;
  final String? question;
  final String? questionSourceId;
  final String? answer;
  final String? answerSourceId;
  final List<OfficialWritebackArtifact> artifacts;
  final int? occurredAtMs;

  bool get hasQuestion => question != null;
  bool get hasAnswer => answer != null;

  String get questionStableSourceId => questionSourceId ?? '$turnKey:question';
  String get answerStableSourceId => answerSourceId ?? '$turnKey:answer';

  /// Content digest over the question, final answer and artifact digests.
  String get contentDigest {
    final payload = <String, Object?>{
      'question': question,
      'answer': answer,
      'artifacts': <Object?>[
        for (final artifact in artifacts)
          <String, Object?>{'digest': artifact.digest},
      ],
    };
    return _sha256(jsonEncode(payload));
  }

  /// Validates the turn structure (throws [FormatException]).
  void validate() {
    if (!_safeToken(turnKey)) _bad('turn.turnKey');
    if (question != null && question!.trim().isEmpty) _bad('turn.question');
    if (answer != null && answer!.trim().isEmpty) _bad('turn.answer');
    if (question == null && answer == null && artifacts.isEmpty) {
      _bad('turn');
    }
    if (question != null && questionSourceId != null) {
      if (!_safeToken(questionSourceId!)) _bad('turn.questionSourceId');
    }
    if (answer != null && answerSourceId != null) {
      if (!_safeToken(answerSourceId!)) _bad('turn.answerSourceId');
    }
    final seen = <String>{};
    for (final artifact in artifacts) {
      artifact.validate();
      final key = '${artifact.artifactId}@${artifact.version}';
      if (!seen.add(key)) _bad('turn.artifacts');
    }
    if (occurredAtMs != null && occurredAtMs! < 0) _bad('turn.occurredAtMs');
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'turnKey': turnKey,
    if (question != null)
      'question': <String, Object?>{
        'text': question,
        'sourceId': questionStableSourceId,
      },
    if (answer != null)
      'answer': <String, Object?>{
        'text': answer,
        'sourceId': answerStableSourceId,
      },
    if (artifacts.isNotEmpty)
      'artifacts': <Object?>[for (final artifact in artifacts) artifact.toJson()],
    if (occurredAtMs != null) 'occurredAtMs': occurredAtMs,
  };

  factory OfficialWritebackTurn.fromJson(Object? raw) {
    final json = _map(raw, 'turn');
    String? text(Object? value, String key) {
      if (value == null) return null;
      final map = _map(value, key);
      return _text(map['text'], '$key.text');
    }

    String? sourceId(Object? value, String key) {
      if (value == null) return null;
      final map = _map(value, key);
      final raw = map['sourceId'];
      if (raw == null) return null;
      return _text(raw, '$key.sourceId');
    }

    final rawArtifacts = json['artifacts'];
    if (rawArtifacts != null && rawArtifacts is! List) _bad('turn.artifacts');
    final turn = OfficialWritebackTurn(
      turnKey: _text(json['turnKey'], 'turn.turnKey'),
      question: text(json['question'], 'turn.question'),
      questionSourceId: sourceId(json['question'], 'turn.question'),
      answer: text(json['answer'], 'turn.answer'),
      answerSourceId: sourceId(json['answer'], 'turn.answer'),
      artifacts: List<OfficialWritebackArtifact>.unmodifiable(
        <OfficialWritebackArtifact>[
          for (final item in (rawArtifacts as List?) ?? const <Object?>[])
            OfficialWritebackArtifact.fromJson(item),
        ],
      ),
      occurredAtMs: _optInt(json['occurredAtMs'], 'turn.occurredAtMs'),
    );
    turn.validate();
    return turn;
  }

  /// Parses the B1 `TurnExchange.commitTurn` result map:
  /// `{turnKey?, question?, text, artifacts?, occurredAtMs?}`. The B1 sample
  /// shape `{text: 'example'}` is accepted (answer only, no question).
  factory OfficialWritebackTurn.fromResult(String sourceKey, R3Json result) {
    final turnKey = result['turnKey'] == null
        ? sourceKey
        : _text(result['turnKey'], 'result.turnKey');
    final rawQuestion = result['question'];
    final String? question;
    String? questionSourceId;
    if (rawQuestion == null) {
      question = null;
    } else if (rawQuestion is String) {
      question = _text(rawQuestion, 'result.question');
    } else if (rawQuestion is Map) {
      final map = _map(rawQuestion, 'result.question');
      question = _text(map['text'], 'result.question.text');
      if (map['sourceId'] != null) {
        questionSourceId = _text(map['sourceId'], 'result.question.sourceId');
      }
    } else {
      _bad('result.question');
    }
    final rawText = result['text'];
    final String? answer;
    if (rawText == null) {
      answer = null;
    } else {
      answer = _text(rawText, 'result.text');
    }
    String? answerSourceId;
    if (result['answerSourceId'] != null) {
      answerSourceId = _text(
        result['answerSourceId'],
        'result.answerSourceId',
      );
    }
    final rawArtifacts = result['artifacts'];
    if (rawArtifacts != null && rawArtifacts is! List) {
      _bad('result.artifacts');
    }
    final artifacts = <OfficialWritebackArtifact>[
      for (final item in (rawArtifacts as List?) ?? const <Object?>[])
        OfficialWritebackArtifact.fromJson(item),
    ];
    final turn = OfficialWritebackTurn(
      turnKey: turnKey,
      question: question,
      questionSourceId: questionSourceId,
      answer: answer,
      answerSourceId: answerSourceId,
      artifacts: List<OfficialWritebackArtifact>.unmodifiable(artifacts),
      occurredAtMs: _optInt(result['occurredAtMs'], 'result.occurredAtMs'),
    );
    turn.validate();
    return turn;
  }
}

/// The write-back request for one turn from a bound official session.
final class OfficialWritebackRequest {
  const OfficialWritebackRequest({
    required this.ownerAccountId,
    required this.aiProfileId,
    required this.aiAccountId,
    required this.conversationId,
    required this.sessionId,
    required this.sessionGeneration,
    required this.authGeneration,
    this.target = OfficialWritebackTarget.boundPrivateChat,
    this.targetId,
    required this.turn,
  });

  final String ownerAccountId;
  final String aiProfileId;
  final String aiAccountId;
  final String conversationId;
  final String sessionId;
  final int sessionGeneration;
  final int authGeneration;
  final OfficialWritebackTarget target;
  final String? targetId;
  final OfficialWritebackTurn turn;

  /// Wire body for `POST /api/v1/ai-profiles/{aiId}/owner-direct-turns`.
  /// Owner/AI identity come from the authenticated request and the route.
  Map<String, Object?> toWireJson() => <String, Object?>{
    'conversationId': conversationId,
    'sessionId': sessionId,
    'sessionGeneration': sessionGeneration,
    'authGeneration': authGeneration,
    'turn': turn.toJson(),
  };

  /// Parses the wire body with identity supplied by the authenticated route.
  factory OfficialWritebackRequest.fromWireJson(
    Object? raw, {
    required String ownerAccountId,
    required String aiProfileId,
    required String aiAccountId,
    OfficialWritebackTarget target = OfficialWritebackTarget.boundPrivateChat,
    String? targetId,
  }) {
    final json = _map(raw, 'writebackRequest');
    final request = OfficialWritebackRequest(
      ownerAccountId: ownerAccountId,
      aiProfileId: aiProfileId,
      aiAccountId: aiAccountId,
      conversationId: _text(json['conversationId'], 'conversationId'),
      sessionId: _text(json['sessionId'], 'sessionId'),
      sessionGeneration: _int(
        json['sessionGeneration'],
        'sessionGeneration',
        min: 1,
      ),
      authGeneration: _int(json['authGeneration'], 'authGeneration'),
      target: target,
      targetId: targetId,
      turn: OfficialWritebackTurn.fromJson(json['turn']),
    );
    if (!_safeToken(request.sessionId)) _bad('sessionId');
    if (!_safeToken(request.conversationId)) _bad('conversationId');
    return request;
  }
}

/// One stable write-back operation derived from a turn.
final class OfficialWritebackOperation {
  const OfficialWritebackOperation({
    required this.part,
    required this.turnKey,
    required this.stableSourceId,
    required this.operationKey,
    required this.clientMsgId,
    required this.digest,
    this.text,
    this.artifact,
  });

  final OfficialWritebackPart part;
  final String turnKey;
  final String stableSourceId;

  /// Stable business operation key (`wb_` + 64 hex chars).
  final String operationKey;

  /// Deterministic message idempotency key (`wb_` + 56 hex chars, ≤ 64).
  final String clientMsgId;

  /// Content digest of this part (question/answer text or artifact digest).
  final String digest;
  final String? text;
  final OfficialWritebackArtifact? artifact;
}

/// Deterministic client message id for one operation key. Fits the host's
/// `client_msg_id` 1..64 character limit and is stable across retries.
String officialWritebackClientMsgIdForOperation(String operationKey) {
  if (operationKey.isEmpty) _bad('operationKey');
  return 'wb_${_sha256('clientMsgId|$operationKey').substring(0, 56)}';
}

/// Builds the ordered write-back operations for [turn]: question, answer, then
/// artifacts in turn order. Keys exclude DSH session/generation (association
/// evidence only), so a replay across a reconnect/generation still matches.
List<OfficialWritebackOperation> officialWritebackOperationsForTurn({
  required String ownerAccountId,
  required String aiProfileId,
  required String conversationId,
  String target = 'bound_private_chat',
  String? targetId,
  required OfficialWritebackTurn turn,
}) {
  turn.validate();
  if (ownerAccountId.trim().isEmpty ||
      aiProfileId.trim().isEmpty ||
      conversationId.trim().isEmpty) {
    _bad('identity');
  }
  final operations = <OfficialWritebackOperation>[];
  OfficialWritebackOperation build(
    OfficialWritebackPart part,
    String stableSourceId,
    String digest, {
    String? text,
    OfficialWritebackArtifact? artifact,
  }) {
    final logical = <String>[
      'v1',
      ownerAccountId,
      aiProfileId,
      conversationId,
      target,
      targetId ?? '',
      turn.turnKey,
      part.wire,
      stableSourceId,
    ].join('|');
    final operationKey = 'wb_${_sha256(logical)}';
    return OfficialWritebackOperation(
      part: part,
      turnKey: turn.turnKey,
      stableSourceId: stableSourceId,
      operationKey: operationKey,
      clientMsgId: officialWritebackClientMsgIdForOperation(operationKey),
      digest: digest,
      text: text,
      artifact: artifact,
    );
  }

  if (turn.question != null) {
    final sourceId = turn.questionStableSourceId;
    operations.add(
      build(
        OfficialWritebackPart.question,
        sourceId,
        _sha256('v1|question|${turn.question}'),
        text: turn.question,
      ),
    );
  }
  if (turn.answer != null) {
    final sourceId = turn.answerStableSourceId;
    operations.add(
      build(
        OfficialWritebackPart.answer,
        sourceId,
        _sha256('v1|answer|${turn.answer}'),
        text: turn.answer,
      ),
    );
  }
  for (final artifact in turn.artifacts) {
    operations.add(
      build(
        OfficialWritebackPart.artifact,
        '${artifact.artifactId}@${artifact.version}',
        artifact.digest,
        artifact: artifact,
      ),
    );
  }
  return List<OfficialWritebackOperation>.unmodifiable(operations);
}

/// One committed write-back receipt returned by the host or persisted by the
/// client ledger.
final class OfficialWritebackReceipt {
  const OfficialWritebackReceipt({
    required this.operationKey,
    required this.part,
    required this.messageId,
    required this.conversationId,
    required this.seq,
    required this.stableSourceId,
    required this.turnKey,
    required this.digest,
    required this.sentAt,
    this.artifactId,
    this.artifactVersion,
    this.attachmentId,
    this.name,
    this.mime,
    this.size,
    this.sha256,
    this.artifactState,
    this.duplicate = false,
  });

  final String operationKey;
  final OfficialWritebackPart part;
  final String messageId;
  final String conversationId;
  final int seq;
  final String stableSourceId;
  final String turnKey;
  final String digest;

  /// Host-assigned UTC timestamp of the committed message (ISO-8601 `Z`).
  final String sentAt;

  final String? artifactId;
  final int? artifactVersion;

  /// Delivered (AI-owned) attachment ID of an artifact file message.
  final String? attachmentId;
  final String? name;
  final String? mime;
  final int? size;
  final String? sha256;

  /// A1 state of the delivered artifact (`available`/`unavailable`).
  final String? artifactState;

  /// True when the host matched an existing receipt instead of writing again.
  final bool duplicate;

  Map<String, Object?> toJson() => <String, Object?>{
    'operationKey': operationKey,
    'part': part.wire,
    'messageId': messageId,
    'conversationId': conversationId,
    'seq': seq,
    'stableSourceId': stableSourceId,
    'turnKey': turnKey,
    'digest': digest,
    'sentAt': sentAt,
    if (artifactId != null) 'artifactId': artifactId,
    if (artifactVersion != null) 'artifactVersion': artifactVersion,
    if (attachmentId != null) 'attachmentId': attachmentId,
    if (name != null) 'name': name,
    if (mime != null) 'mime': mime,
    if (size != null) 'size': size,
    if (sha256 != null) 'sha256': sha256,
    if (artifactState != null) 'artifactState': artifactState,
    if (duplicate) 'duplicate': true,
  };

  factory OfficialWritebackReceipt.fromJson(Object? raw) {
    final json = _map(raw, 'receipt');
    final part = OfficialWritebackPart.parse(json['part']);
    final receipt = OfficialWritebackReceipt(
      operationKey: _text(json['operationKey'], 'receipt.operationKey'),
      part: part,
      messageId: _text(json['messageId'], 'receipt.messageId'),
      conversationId: _text(json['conversationId'], 'receipt.conversationId'),
      seq: _int(json['seq'], 'receipt.seq', min: 1),
      stableSourceId: _text(json['stableSourceId'], 'receipt.stableSourceId'),
      turnKey: _text(json['turnKey'], 'receipt.turnKey'),
      digest: _text(json['digest'], 'receipt.digest'),
      sentAt: _text(json['sentAt'], 'receipt.sentAt'),
      artifactId: json['artifactId'] == null
          ? null
          : _text(json['artifactId'], 'receipt.artifactId'),
      artifactVersion: _optInt(
        json['artifactVersion'],
        'receipt.artifactVersion',
        min: 1,
      ),
      attachmentId: json['attachmentId'] == null
          ? null
          : _text(json['attachmentId'], 'receipt.attachmentId'),
      name: json['name'] == null ? null : _text(json['name'], 'receipt.name'),
      mime: json['mime'] == null ? null : _text(json['mime'], 'receipt.mime'),
      size: _optInt(json['size'], 'receipt.size'),
      sha256: json['sha256'] == null
          ? null
          : _text(json['sha256'], 'receipt.sha256'),
      artifactState: json['artifactState'] == null
          ? null
          : _text(json['artifactState'], 'receipt.artifactState'),
      duplicate: json['duplicate'] == true,
    );
    if (!_isHexSha256(receipt.operationKey) &&
        !receipt.operationKey.startsWith('wb_')) {
      _bad('receipt.operationKey');
    }
    if (receipt.part == OfficialWritebackPart.artifact) {
      if (receipt.artifactId == null ||
          receipt.artifactVersion == null ||
          receipt.attachmentId == null) {
        _bad('receipt.artifact');
      }
    }
    if (part != OfficialWritebackPart.artifact &&
        (receipt.artifactId != null ||
            receipt.artifactVersion != null ||
            receipt.attachmentId != null)) {
      _bad('receipt.artifact');
    }
    return receipt;
  }
}

/// Host response for one committed turn (all parts committed atomically).
final class OfficialWritebackTurnReceipt {
  const OfficialWritebackTurnReceipt({
    required this.turnKey,
    required this.conversationId,
    required this.receipts,
    this.duplicate = false,
  });

  final String turnKey;
  final String conversationId;
  final List<OfficialWritebackReceipt> receipts;
  final bool duplicate;

  OfficialWritebackReceipt? receiptFor(OfficialWritebackPart part) {
    for (final receipt in receipts) {
      if (receipt.part == part) return receipt;
    }
    return null;
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'turnKey': turnKey,
    'conversationId': conversationId,
    'duplicate': duplicate,
    'receipts': <Object?>[for (final receipt in receipts) receipt.toJson()],
  };

  factory OfficialWritebackTurnReceipt.fromJson(Object? raw) {
    final json = _map(raw, 'turnReceipt');
    final rawReceipts = json['receipts'];
    if (rawReceipts is! List) _bad('turnReceipt.receipts');
    return OfficialWritebackTurnReceipt(
      turnKey: _text(json['turnKey'], 'turnReceipt.turnKey'),
      conversationId: _text(
        json['conversationId'],
        'turnReceipt.conversationId',
      ),
      duplicate: json['duplicate'] == true,
      receipts: List<OfficialWritebackReceipt>.unmodifiable(
        <OfficialWritebackReceipt>[
          for (final item in rawReceipts)
            OfficialWritebackReceipt.fromJson(item),
        ],
      ),
    );
  }
}

/// Local knowledge used to plan a write-back: committed receipts, current
/// artifact versions and the old-generation fence.
final class OfficialWritebackState {
  const OfficialWritebackState({
    this.receipts = const <String, OfficialWritebackReceipt>{},
    this.artifactVersions = const <String, int>{},
    this.retiredGeneration,
    this.revoked = false,
  });

  final Map<String, OfficialWritebackReceipt> receipts;
  final Map<String, int> artifactVersions;

  /// Highest retired session generation for this mapping; a request whose
  /// `sessionGeneration <= retiredGeneration` is fenced.
  final int? retiredGeneration;
  final bool revoked;
}

enum OfficialWritebackPlanAction {
  write('write'),
  duplicate('duplicate'),
  needsPreview('needs_preview'),
  noWriteback('no_writeback'),
  rejected('rejected');

  const OfficialWritebackPlanAction(this.wire);
  final String wire;
}

/// Pure plan for one write-back turn.
final class OfficialWritebackPlan {
  const OfficialWritebackPlan({
    required this.action,
    this.operations = const <OfficialWritebackOperation>[],
    this.existingReceipts = const <OfficialWritebackReceipt>[],
    this.preview,
    this.approval,
    this.code,
  });

  final OfficialWritebackPlanAction action;

  /// Operations that still need to be submitted (not already committed).
  final List<OfficialWritebackOperation> operations;

  /// Receipts reused from the ledger for already committed operations.
  final List<OfficialWritebackReceipt> existingReceipts;
  final OfficialWritebackPreview? preview;
  final OfficialPreviewApproval? approval;

  /// Machine code for [OfficialWritebackPlanAction.rejected].
  final String? code;

  bool get isRejected => action == OfficialWritebackPlanAction.rejected;
}

/// Plans one write-back turn:
///
///  * standalone target → [OfficialWritebackPlanAction.noWriteback];
///  * revoked/stale generation or unbound target → rejected (`revoked`,
///    `stale_generation`, `not_bound`);
///  * group/external/private-share without a valid owner approval →
///    [OfficialWritebackPlanAction.needsPreview];
///  * same key + same digest → reused receipt; same key + different digest →
///    rejected `conflict`;
///  * artifact v1 requires no current version; vN>1 requires
///    `baseVersion == N-1 == current`; anything else is rejected
///    `artifact_version_conflict`.
OfficialWritebackPlan planOfficialWriteback({
  required OfficialWritebackRequest request,
  required OfficialWritebackState state,
  required bool bound,
  required bool authorized,
  OfficialPreviewApproval? approval,
  required int nowMs,
}) {
  final target = request.target;
  if (target == OfficialWritebackTarget.standalone) {
    return const OfficialWritebackPlan(
      action: OfficialWritebackPlanAction.noWriteback,
      code: 'standalone',
    );
  }
  final operations = officialWritebackOperationsForTurn(
    ownerAccountId: request.ownerAccountId,
    aiProfileId: request.aiProfileId,
    conversationId: request.conversationId,
    target: target.wire,
    targetId: request.targetId,
    turn: request.turn,
  );

  // Idempotent replay of an already committed turn is always safe: no new
  // write happens, so a retired/revoked generation may still observe the
  // original receipts (but may never create a new part).
  final pending = <OfficialWritebackOperation>[];
  final reused = <OfficialWritebackReceipt>[];
  for (final operation in operations) {
    final existing = state.receipts[operation.operationKey];
    if (existing == null) {
      pending.add(operation);
      continue;
    }
    if (existing.digest != operation.digest) {
      return OfficialWritebackPlan(
        action: OfficialWritebackPlanAction.rejected,
        code: 'conflict',
      );
    }
    reused.add(existing);
  }
  if (pending.isEmpty) {
    return OfficialWritebackPlan(
      action: OfficialWritebackPlanAction.duplicate,
      existingReceipts: List<OfficialWritebackReceipt>.unmodifiable(reused),
      approval: approval,
    );
  }
  if (!authorized || state.revoked) {
    return const OfficialWritebackPlan(
      action: OfficialWritebackPlanAction.rejected,
      code: 'revoked',
    );
  }
  if (state.retiredGeneration != null &&
      request.sessionGeneration <= state.retiredGeneration!) {
    return const OfficialWritebackPlan(
      action: OfficialWritebackPlanAction.rejected,
      code: 'stale_generation',
    );
  }
  if (!bound) {
    return const OfficialWritebackPlan(
      action: OfficialWritebackPlanAction.rejected,
      code: 'not_bound',
    );
  }

  OfficialWritebackPreview? preview;
  if (target.requiresPreview) {
    preview = buildOfficialWritebackPreview(
      request: request,
      nowMs: nowMs,
    );
    final approved =
        approval != null &&
        officialPreviewApprovalValid(
          approval,
          preview: preview,
          nowMs: nowMs,
        );
    if (!approved) {
      return OfficialWritebackPlan(
        action: OfficialWritebackPlanAction.needsPreview,
        operations: operations,
        existingReceipts: List<OfficialWritebackReceipt>.unmodifiable(reused),
        preview: preview,
      );
    }
  }

  final pendingArtifacts = <String>{};
  for (final operation in pending) {
    final artifact = operation.artifact;
    if (artifact == null) continue;
    if (!pendingArtifacts.add(artifact.artifactId)) {
      return const OfficialWritebackPlan(
        action: OfficialWritebackPlanAction.rejected,
        code: 'artifact_version_conflict',
      );
    }
    final current = state.artifactVersions[artifact.artifactId];
    if (artifact.version == 1) {
      if (current != null) {
        return const OfficialWritebackPlan(
          action: OfficialWritebackPlanAction.rejected,
          code: 'artifact_version_conflict',
        );
      }
    } else if (current != artifact.version - 1 ||
        artifact.baseVersion != current) {
      return const OfficialWritebackPlan(
        action: OfficialWritebackPlanAction.rejected,
        code: 'artifact_version_conflict',
      );
    }
  }
  return OfficialWritebackPlan(
    action: OfficialWritebackPlanAction.write,
    operations: List<OfficialWritebackOperation>.unmodifiable(pending),
    existingReceipts: List<OfficialWritebackReceipt>.unmodifiable(reused),
    preview: preview,
    approval: approval,
  );
}

/// Bounded preview shown to the owner before a share to an independent chat,
/// a group or an external destination. It carries only the first
/// [officialWritebackPreviewMaxRunes] runes of each text plus artifact names.
final class OfficialWritebackPreview {
  const OfficialWritebackPreview({
    required this.previewKey,
    required this.target,
    required this.targetId,
    required this.contentDigest,
    required this.questionPreview,
    required this.questionTruncated,
    required this.answerPreview,
    required this.answerTruncated,
    required this.artifactSummaries,
    required this.createdAtMs,
    required this.expiresAtMs,
  });

  final String previewKey;
  final String target;
  final String targetId;
  final String contentDigest;
  final String questionPreview;
  final bool questionTruncated;
  final String answerPreview;
  final bool answerTruncated;
  final List<String> artifactSummaries;
  final int createdAtMs;
  final int expiresAtMs;

  Map<String, Object?> toJson() => <String, Object?>{
    'previewKey': previewKey,
    'target': target,
    'targetId': targetId,
    'contentDigest': contentDigest,
    'questionPreview': questionPreview,
    'questionTruncated': questionTruncated,
    'answerPreview': answerPreview,
    'answerTruncated': answerTruncated,
    'artifactSummaries': artifactSummaries,
    'createdAtMs': createdAtMs,
    'expiresAtMs': expiresAtMs,
  };

  factory OfficialWritebackPreview.fromJson(Object? raw) {
    final json = _map(raw, 'preview');
    final rawArtifacts = json['artifactSummaries'];
    if (rawArtifacts is! List) _bad('preview.artifactSummaries');
    final preview = OfficialWritebackPreview(
      previewKey: _text(json['previewKey'], 'preview.previewKey'),
      target: _text(json['target'], 'preview.target'),
      targetId: json['targetId'] == null
          ? ''
          : _text(json['targetId'], 'preview.targetId', allowEmpty: true),
      contentDigest: _text(json['contentDigest'], 'preview.contentDigest'),
      questionPreview: json['questionPreview'] == null
          ? ''
          : _text(
              json['questionPreview'],
              'preview.questionPreview',
              allowEmpty: true,
            ),
      questionTruncated: _bool(
        json['questionTruncated'],
        'preview.questionTruncated',
      ),
      answerPreview: json['answerPreview'] == null
          ? ''
          : _text(
              json['answerPreview'],
              'preview.answerPreview',
              allowEmpty: true,
            ),
      answerTruncated: _bool(
        json['answerTruncated'],
        'preview.answerTruncated',
      ),
      artifactSummaries: List<String>.unmodifiable(<String>[
        for (final item in rawArtifacts) _text(item, 'preview.artifact'),
      ]),
      createdAtMs: _int(json['createdAtMs'], 'preview.createdAtMs'),
      expiresAtMs: _int(json['expiresAtMs'], 'preview.expiresAtMs'),
    );
    if (preview.expiresAtMs <= preview.createdAtMs) {
      _bad('preview.expiresAtMs');
    }
    return preview;
  }
}

String _previewKey({
  required String ownerAccountId,
  required String aiProfileId,
  required String conversationId,
  required String sessionId,
  required int sessionGeneration,
  required OfficialWritebackTarget target,
  required String targetId,
  required String turnKey,
  required String contentDigest,
}) => 'pv_${_sha256(<String>[
  'v1',
  ownerAccountId,
  aiProfileId,
  conversationId,
  sessionId,
  '$sessionGeneration',
  target.wire,
  targetId,
  turnKey,
  contentDigest,
].join('|'))}';

/// Builds the preview and its binding key for one share request. The key binds
/// owner, AI, source conversation, session/generation, target, turn and content
/// digest; any change invalidates an earlier approval.
OfficialWritebackPreview buildOfficialWritebackPreview({
  required OfficialWritebackRequest request,
  required int nowMs,
  int ttlMs = officialWritebackPreviewTtlMs,
}) {
  if (!request.target.requiresPreview) {
    _bad('preview.target');
  }
  if (ttlMs < 1 || ttlMs > officialWritebackPreviewTtlMs) {
    _bad('preview.ttlMs');
  }
  final turn = request.turn;
  final question = turn.question ?? '';
  final answer = turn.answer ?? '';
  final targetId = request.targetId ?? '';
  if (request.target != OfficialWritebackTarget.privateShare &&
      targetId.trim().isEmpty) {
    _bad('preview.targetId');
  }
  final contentDigest = turn.contentDigest;
  return OfficialWritebackPreview(
    previewKey: _previewKey(
      ownerAccountId: request.ownerAccountId,
      aiProfileId: request.aiProfileId,
      conversationId: request.conversationId,
      sessionId: request.sessionId,
      sessionGeneration: request.sessionGeneration,
      target: request.target,
      targetId: targetId,
      turnKey: turn.turnKey,
      contentDigest: contentDigest,
    ),
    target: request.target.wire,
    targetId: targetId,
    contentDigest: contentDigest,
    questionPreview: _boundedPreview(question),
    questionTruncated: _previewTruncated(question),
    answerPreview: _boundedPreview(answer),
    answerTruncated: _previewTruncated(answer),
    artifactSummaries: List<String>.unmodifiable(<String>[
      for (final artifact in turn.artifacts)
        '${artifact.name} · ${artifact.artifactId} v${artifact.version}'
            '${artifact.size == null ? '' : ' · ${artifact.size} B'}',
    ]),
    createdAtMs: nowMs,
    expiresAtMs: nowMs + ttlMs,
  );
}

/// One owner decision on a preview. Only the owner may decide; a `once`
/// approval is single-use and bound to the exact preview key/content digest.
final class OfficialPreviewApproval {
  const OfficialPreviewApproval({
    required this.approvalId,
    required this.previewKey,
    required this.target,
    required this.targetId,
    required this.contentDigest,
    required this.requestedBy,
    required this.createdAtMs,
    required this.expiresAtMs,
    this.decision,
    this.decidedBy,
    this.decidedAtMs,
    this.usedAtMs,
  });

  final String approvalId;
  final String previewKey;
  final String target;
  final String targetId;
  final String contentDigest;
  final String requestedBy;
  final int createdAtMs;
  final int expiresAtMs;

  /// `once`, `deny`, or null while pending.
  final String? decision;
  final String? decidedBy;
  final int? decidedAtMs;
  final int? usedAtMs;

  bool get isPending => decision == null;
  bool get isApproved => decision == 'once';
  bool get isDenied => decision == 'deny';

  OfficialPreviewApproval copyWith({
    String? decision,
    String? decidedBy,
    int? decidedAtMs,
    int? usedAtMs,
  }) => OfficialPreviewApproval(
    approvalId: approvalId,
    previewKey: previewKey,
    target: target,
    targetId: targetId,
    contentDigest: contentDigest,
    requestedBy: requestedBy,
    createdAtMs: createdAtMs,
    expiresAtMs: expiresAtMs,
    decision: decision ?? this.decision,
    decidedBy: decidedBy ?? this.decidedBy,
    decidedAtMs: decidedAtMs ?? this.decidedAtMs,
    usedAtMs: usedAtMs ?? this.usedAtMs,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'approvalId': approvalId,
    'previewKey': previewKey,
    'target': target,
    'targetId': targetId,
    'contentDigest': contentDigest,
    'requestedBy': requestedBy,
    'createdAtMs': createdAtMs,
    'expiresAtMs': expiresAtMs,
    if (decision != null) 'decision': decision,
    if (decidedBy != null) 'decidedBy': decidedBy,
    if (decidedAtMs != null) 'decidedAtMs': decidedAtMs,
    if (usedAtMs != null) 'usedAtMs': usedAtMs,
  };

  factory OfficialPreviewApproval.fromJson(Object? raw) {
    final json = _map(raw, 'approval');
    final decision = json['decision'] == null
        ? null
        : _text(json['decision'], 'approval.decision');
    if (decision != null && decision != 'once' && decision != 'deny') {
      _bad('approval.decision');
    }
    final approval = OfficialPreviewApproval(
      approvalId: _text(json['approvalId'], 'approval.approvalId'),
      previewKey: _text(json['previewKey'], 'approval.previewKey'),
      target: _text(json['target'], 'approval.target'),
      targetId: json['targetId'] == null
          ? ''
          : _text(json['targetId'], 'approval.targetId', allowEmpty: true),
      contentDigest: _text(json['contentDigest'], 'approval.contentDigest'),
      requestedBy: _text(json['requestedBy'], 'approval.requestedBy'),
      createdAtMs: _int(json['createdAtMs'], 'approval.createdAtMs'),
      expiresAtMs: _int(json['expiresAtMs'], 'approval.expiresAtMs'),
      decision: decision,
      decidedBy: json['decidedBy'] == null
          ? null
          : _text(json['decidedBy'], 'approval.decidedBy'),
      decidedAtMs: _optInt(json['decidedAtMs'], 'approval.decidedAtMs'),
      usedAtMs: _optInt(json['usedAtMs'], 'approval.usedAtMs'),
    );
    if (approval.expiresAtMs <= approval.createdAtMs) {
      _bad('approval.expiresAtMs');
    }
    if ((approval.decision == null) != (approval.decidedBy == null)) {
      _bad('approval.decision');
    }
    return approval;
  }
}

/// Creates a pending owner approval request for [preview].
OfficialPreviewApproval requestOfficialPreviewApproval({
  required OfficialWritebackPreview preview,
  required String approvalId,
  required String ownerAccountId,
  required int nowMs,
}) {
  if (approvalId.trim().isEmpty) _bad('approval.approvalId');
  if (ownerAccountId.trim().isEmpty) _bad('approval.requestedBy');
  if (nowMs > preview.expiresAtMs) {
    throw const FormatException('preview_expired');
  }
  return OfficialPreviewApproval(
    approvalId: approvalId,
    previewKey: preview.previewKey,
    target: preview.target,
    targetId: preview.targetId,
    contentDigest: preview.contentDigest,
    requestedBy: ownerAccountId,
    createdAtMs: preview.createdAtMs,
    expiresAtMs: preview.expiresAtMs,
  );
}

/// Applies the owner's decision. Only the requesting owner may decide; an
/// expired preview cannot be approved or denied; repeating the same decision
/// is idempotent and a different decision is rejected.
OfficialPreviewApproval decideOfficialPreviewApproval(
  OfficialPreviewApproval approval, {
  required String actorId,
  required String decision,
  required int nowMs,
}) {
  if (decision != 'once' && decision != 'deny') _bad('decision');
  if (actorId != approval.requestedBy) {
    throw const FormatException('approval_forbidden');
  }
  if (nowMs > approval.expiresAtMs) {
    throw const FormatException('approval_expired');
  }
  if (approval.decision != null) {
    if (approval.decision == decision) return approval;
    throw const FormatException('approval_already_decided');
  }
  if (nowMs < approval.createdAtMs) _bad('nowMs');
  return approval.copyWith(
    decision: decision,
    decidedBy: actorId,
    decidedAtMs: nowMs,
  );
}

/// True only for an unused `once` approval bound to exactly [preview] that has
/// not expired at [nowMs].
bool officialPreviewApprovalValid(
  OfficialPreviewApproval approval, {
  required OfficialWritebackPreview preview,
  required int nowMs,
}) =>
    approval.isApproved &&
    approval.usedAtMs == null &&
    approval.decidedBy == approval.requestedBy &&
    approval.previewKey == preview.previewKey &&
    approval.target == preview.target &&
    approval.targetId == preview.targetId &&
    approval.contentDigest == preview.contentDigest &&
    approval.expiresAtMs == preview.expiresAtMs &&
    nowMs >= approval.createdAtMs &&
    nowMs <= approval.expiresAtMs;

/// Marks a valid approval as used (single-use); throws when it is not valid.
OfficialPreviewApproval consumeOfficialPreviewApproval(
  OfficialPreviewApproval approval, {
  required OfficialWritebackPreview preview,
  required int nowMs,
}) {
  if (!officialPreviewApprovalValid(approval, preview: preview, nowMs: nowMs)) {
    throw const FormatException('approval_invalid');
  }
  return approval.copyWith(usedAtMs: nowMs);
}

/// Retry decision for one failed write-back operation.
final class OfficialWritebackRetryDecision {
  const OfficialWritebackRetryDecision({
    required this.retry,
    this.delaySeconds,
    this.reconcileFirst = false,
    this.code,
  });

  final bool retry;
  final int? delaySeconds;

  /// True when the previous attempt's outcome is unknown: read back the
  /// original receipt (same stable key) before retrying.
  final bool reconcileFirst;
  final String? code;
}

/// M1 retry rule: at most five attempts with `2 × attempt²` second backoff for
/// transient failures. Unknown results reconcile first and then retry with the
/// same key. Permanent, stale and revoked failures never auto-retry.
OfficialWritebackRetryDecision planOfficialWritebackRetry({
  required int attempts,
  required OfficialWritebackFailureKind kind,
}) {
  if (attempts < 0) _bad('attempts');
  switch (kind) {
    case OfficialWritebackFailureKind.permanent:
      return const OfficialWritebackRetryDecision(
        retry: false,
        code: 'permanent_failure',
      );
    case OfficialWritebackFailureKind.stale:
      return const OfficialWritebackRetryDecision(
        retry: false,
        code: 'stale_generation',
      );
    case OfficialWritebackFailureKind.revoked:
      return const OfficialWritebackRetryDecision(
        retry: false,
        code: 'revoked',
      );
    case OfficialWritebackFailureKind.transient:
      if (attempts >= officialWritebackMaxAttempts) {
        return const OfficialWritebackRetryDecision(
          retry: false,
          code: 'retry_exhausted',
        );
      }
      return OfficialWritebackRetryDecision(
        retry: true,
        delaySeconds: 2 * attempts * attempts,
      );
    case OfficialWritebackFailureKind.unknown:
      if (attempts >= officialWritebackMaxAttempts) {
        return const OfficialWritebackRetryDecision(
          retry: false,
          reconcileFirst: true,
          code: 'reconcile_required',
        );
      }
      return OfficialWritebackRetryDecision(
        retry: true,
        delaySeconds: 2 * attempts * attempts,
        reconcileFirst: true,
      );
  }
}
