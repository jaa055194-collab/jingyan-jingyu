/// R3/G3b generation rules for one logical official session mapping.
///
/// Pure Dart: compares the previously imported history snapshot (mapping +
/// source map) with the current authorized selection and decides one of:
///
/// * `reuse`   — nothing that affects the imported history changed;
/// * `append`  — only new complete turns were added after an unchanged prefix
///               and the driver supports a verified in-place append;
/// * `rebuild` — the history must be imported into a new session generation
///               (old source removed/edited/recalled, floor moved, artifacts
///               changed, append unsupported, initial import, ...);
/// * `blocked` — the old generation must not be used at all (binding/auth/
///               persona/owner/AI changed or authorization is gone).
///
/// The rules never compare message text for identity: source message IDs are
/// the only identity, so two different IDs with identical text are both kept
/// and a repeated sync of the same ID is idempotent. Text/artifact digests are
/// used only for change detection, and only SHA-256 hex leaves this layer.
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'official_history_seed.dart';

/// The binding/authorization stamp a mapping was imported under.
///
/// [bindingDigest] is the local G3a evidence digest (stable across DSH runtime
/// restarts and session IDs); it is not the core `AgentPresetBinding` digest,
/// which also covers `sessionId`/`runtimeGeneration`.
final class OfficialSessionBindingStamp {
  const OfficialSessionBindingStamp({
    required this.ownerAccountId,
    required this.aiProfileId,
    required this.aiAccountId,
    required this.conversationId,
    required this.personaVersion,
    required this.authGeneration,
    required this.bindingDigest,
  });

  final String ownerAccountId;
  final String aiProfileId;
  final String aiAccountId;
  final String conversationId;
  final int personaVersion;
  final int authGeneration;
  final String bindingDigest;

  Map<String, Object?> toJson() => <String, Object?>{
    'ownerAccountId': ownerAccountId,
    'aiProfileId': aiProfileId,
    'aiAccountId': aiAccountId,
    'conversationId': conversationId,
    'personaVersion': personaVersion,
    'authGeneration': authGeneration,
    'bindingDigest': bindingDigest,
  };

  factory OfficialSessionBindingStamp.fromJson(Object? raw) {
    final json = _map(raw, 'bindingStamp');
    final personaVersion = _int(json['personaVersion'], 'personaVersion', min: 1);
    final authGeneration = _int(json['authGeneration'], 'authGeneration');
    return OfficialSessionBindingStamp(
      ownerAccountId: _text(json['ownerAccountId'], 'ownerAccountId'),
      aiProfileId: _text(json['aiProfileId'], 'aiProfileId'),
      aiAccountId: _text(json['aiAccountId'], 'aiAccountId'),
      conversationId: _text(json['conversationId'], 'conversationId'),
      personaVersion: personaVersion,
      authGeneration: authGeneration,
      bindingDigest: _text(json['bindingDigest'], 'bindingDigest'),
    );
  }

  @override
  bool operator ==(Object other) =>
      other is OfficialSessionBindingStamp &&
      other.ownerAccountId == ownerAccountId &&
      other.aiProfileId == aiProfileId &&
      other.aiAccountId == aiAccountId &&
      other.conversationId == conversationId &&
      other.personaVersion == personaVersion &&
      other.authGeneration == authGeneration &&
      other.bindingDigest == bindingDigest;

  @override
  int get hashCode => Object.hash(
    ownerAccountId,
    aiProfileId,
    aiAccountId,
    conversationId,
    personaVersion,
    authGeneration,
    bindingDigest,
  );

  @override
  String toString() =>
      'OfficialSessionBindingStamp(owner: $ownerAccountId, ai: $aiProfileId/$aiAccountId, '
      'conversation: $conversationId, persona: $personaVersion, authGen: $authGeneration)';
}

/// One imported source message recorded in the mapping source map.
///
/// [digest] is SHA-256 over role, text, sender, time and artifact references
/// (accessibility and version included; read refs excluded). It is only used
/// to detect edits that the source selection might not express as a revision
/// change; message text never enters the mapping.
final class OfficialSessionSourceRecord {
  const OfficialSessionSourceRecord({
    required this.messageId,
    required this.seq,
    required this.revision,
    required this.role,
    required this.digest,
    this.eventStart,
    this.eventEnd,
  });

  final String messageId;
  final int seq;
  final int revision;
  final OfficialHistoryRole role;
  final String digest;

  /// DSH event offsets of this message's events, when known.
  final int? eventStart;
  final int? eventEnd;

  Map<String, Object?> toJson() => <String, Object?>{
    'messageId': messageId,
    'seq': seq,
    'revision': revision,
    'role': role.wire,
    'digest': digest,
    if (eventStart != null) 'eventStart': eventStart,
    if (eventEnd != null) 'eventEnd': eventEnd,
  };

  factory OfficialSessionSourceRecord.fromJson(Object? raw) {
    final json = _map(raw, 'sourceRecord');
    final start = _optInt(json['eventStart'], 'eventStart');
    final end = _optInt(json['eventEnd'], 'eventEnd');
    if (start != null && end != null && end < start) {
      throw const FormatException('invalid_field: eventEnd');
    }
    return OfficialSessionSourceRecord(
      messageId: _text(json['messageId'], 'messageId'),
      seq: _int(json['seq'], 'seq'),
      revision: _int(json['revision'], 'revision'),
      role: OfficialHistoryRole.parse(json['role']),
      digest: _text(json['digest'], 'digest'),
      eventStart: start,
      eventEnd: end,
    );
  }
}

/// Durable history state of one mapping generation: the DSH session and the
/// exact source snapshot it was imported from.
final class OfficialSessionHistoryState {
  const OfficialSessionHistoryState({
    required this.sessionId,
    required this.sessionGeneration,
    required this.expectedBoundary,
    required this.sourceCutoffSeq,
    required this.sourceRevision,
    this.firstVisibleSeq,
    required this.seedDigest,
    required this.sources,
  });

  final String sessionId;
  final int sessionGeneration;

  /// Exclusive end offset of the verified imported DSH log.
  final int expectedBoundary;

  /// Exclusive source upper bound of the imported snapshot.
  final int sourceCutoffSeq;
  final int sourceRevision;
  final int? firstVisibleSeq;

  /// Digest of the validated seed that produced this generation.
  final String seedDigest;

  /// Imported source records in source order.
  final List<OfficialSessionSourceRecord> sources;

  int get turnCount => sources.length ~/ 2;

  Map<String, Object?> toJson() => <String, Object?>{
    'sessionId': sessionId,
    'sessionGeneration': sessionGeneration,
    'expectedBoundary': expectedBoundary,
    'sourceCutoffSeq': sourceCutoffSeq,
    'sourceRevision': sourceRevision,
    if (firstVisibleSeq != null) 'firstVisibleSeq': firstVisibleSeq,
    'seedDigest': seedDigest,
    'sources': <Object?>[for (final source in sources) source.toJson()],
  };

  factory OfficialSessionHistoryState.fromJson(Object? raw) {
    final json = _map(raw, 'historyState');
    final rawSources = json['sources'];
    if (rawSources is! List) {
      throw const FormatException('invalid_field: sources');
    }
    return OfficialSessionHistoryState(
      sessionId: _text(json['sessionId'], 'sessionId'),
      sessionGeneration: _int(
        json['sessionGeneration'],
        'sessionGeneration',
        min: 1,
      ),
      expectedBoundary: _int(json['expectedBoundary'], 'expectedBoundary'),
      sourceCutoffSeq: _int(json['sourceCutoffSeq'], 'sourceCutoffSeq'),
      sourceRevision: _int(json['sourceRevision'], 'sourceRevision'),
      firstVisibleSeq: _optInt(json['firstVisibleSeq'], 'firstVisibleSeq'),
      seedDigest: _text(json['seedDigest'], 'seedDigest'),
      sources: List<OfficialSessionSourceRecord>.unmodifiable(
        <OfficialSessionSourceRecord>[
          for (final item in rawSources)
            OfficialSessionSourceRecord.fromJson(item),
        ],
      ),
    );
  }
}

/// What the mapping layer should do with the old generation.
enum OfficialSessionChangeAction {
  reuse,
  append,
  rebuild,
  blocked,
}

/// Stable reason code; never contains history text or IDs.
enum OfficialSessionChangeReason {
  unchanged,
  initial,
  sourceAdded,
  appendUnsupported,
  appendRejected,
  sourceRemoved,
  sourceRevisionChanged,
  sourceContentChanged,
  sourceSeqChanged,
  sourceReordered,
  floorChanged,
  cutoffRewound,
  mappingInvalid,
  authChanged,
  personaChanged,
  bindingChanged,
  accountChanged,
  aiChanged,
  conversationChanged,
  revoked,
}

/// Decision for one mapping against the current authorized selection.
final class OfficialSessionChangePlan {
  const OfficialSessionChangePlan({
    required this.action,
    required this.reason,
    required this.sourceCount,
    this.addedTurnCount = 0,
  });

  final OfficialSessionChangeAction action;
  final OfficialSessionChangeReason reason;

  /// Number of source messages in the current selection.
  final int sourceCount;

  /// New complete turns after the unchanged prefix (append/rebuild on add).
  final int addedTurnCount;

  bool get isReuse => action == OfficialSessionChangeAction.reuse;
  bool get isAppend => action == OfficialSessionChangeAction.append;
  bool get isRebuild => action == OfficialSessionChangeAction.rebuild;
  bool get isBlocked => action == OfficialSessionChangeAction.blocked;

  /// The old generation must be fenced/retired before anything else.
  bool get retiresOldGeneration =>
      action == OfficialSessionChangeAction.rebuild ||
      action == OfficialSessionChangeAction.blocked;

  @override
  String toString() =>
      'OfficialSessionChangePlan(${action.name}, ${reason.name}, '
      'sources: $sourceCount, addedTurns: $addedTurnCount)';
}

/// Builds the deterministic source records (and per-source digests) for one
/// selection. Identity is the source message ID only; equal text under
/// different IDs produces two records and therefore two turns.
List<OfficialSessionSourceRecord> officialSessionSourceRecords(
  OfficialHistorySelection selection,
) {
  final records = <OfficialSessionSourceRecord>[];
  for (final turn in selection.turns) {
    records.add(
      OfficialSessionSourceRecord(
        messageId: turn.userMessageId,
        seq: turn.userSeq,
        revision: turn.userRevision,
        role: OfficialHistoryRole.user,
        digest: _digest(<String, Object?>{
          'role': OfficialHistoryRole.user.wire,
          'text': turn.userText,
          'senderId': turn.userSenderId,
          'senderName': turn.userSenderName,
          'atUtcMs': turn.userAtUtcMs,
        }),
      ),
    );
    records.add(
      OfficialSessionSourceRecord(
        messageId: turn.assistantMessageId,
        seq: turn.assistantSeq,
        revision: turn.assistantRevision,
        role: OfficialHistoryRole.assistant,
        digest: _digest(<String, Object?>{
          'role': OfficialHistoryRole.assistant.wire,
          'text': turn.assistantText,
          'senderId': turn.assistantSenderId,
          'atUtcMs': turn.assistantAtUtcMs,
          'artifacts': _artifactSignature(turn.artifacts),
        }),
      ),
    );
  }
  return List<OfficialSessionSourceRecord>.unmodifiable(records);
}

/// Builds the source records for one written-back turn using the exact digest
/// payload of [officialSessionSourceRecords]. A G4b write-back coordinator
/// appends these records to the mapping's source map after the host committed
/// the turn, so the next `planOfficialSessionChange` recognizes the turn as
/// already imported (`reuse`) instead of appending or rebuilding it.
///
/// Revisions are 0 (a freshly appended message has never been edited) and
/// event offsets are left null (the DSH event span is association evidence
/// only and does not affect the generation plan).
List<OfficialSessionSourceRecord> officialWritebackSourceRecords({
  required String userMessageId,
  required int userSeq,
  required String userText,
  required String userSenderId,
  String? userSenderName,
  required int? userAtUtcMs,
  required String assistantMessageId,
  required int assistantSeq,
  required String assistantText,
  required String assistantSenderId,
  required int? assistantAtUtcMs,
  required List<OfficialHistoryArtifact> artifacts,
}) {
  if (userMessageId.trim().isEmpty ||
      assistantMessageId.trim().isEmpty ||
      userMessageId == assistantMessageId) {
    throw const FormatException('invalid_field: writebackSourceIds');
  }
  if (userSeq < 1 || assistantSeq < 1 || userSeq == assistantSeq) {
    throw const FormatException('invalid_field: writebackSourceSeq');
  }
  return List<OfficialSessionSourceRecord>.unmodifiable(
    <OfficialSessionSourceRecord>[
      OfficialSessionSourceRecord(
        messageId: userMessageId,
        seq: userSeq,
        revision: 0,
        role: OfficialHistoryRole.user,
        digest: _digest(<String, Object?>{
          'role': OfficialHistoryRole.user.wire,
          'text': userText,
          'senderId': userSenderId,
          'senderName': userSenderName,
          'atUtcMs': userAtUtcMs,
        }),
      ),
      OfficialSessionSourceRecord(
        messageId: assistantMessageId,
        seq: assistantSeq,
        revision: 0,
        role: OfficialHistoryRole.assistant,
        digest: _digest(<String, Object?>{
          'role': OfficialHistoryRole.assistant.wire,
          'text': assistantText,
          'senderId': assistantSenderId,
          'atUtcMs': assistantAtUtcMs,
          'artifacts': _artifactSignature(artifacts),
        }),
      ),
    ],
  );
}

/// The artifact fields that affect history semantics: identity, version,
/// name/mime and accessibility. The authorized read ref is deliberately
/// excluded so a renewed read token does not force a rebuild.
List<Map<String, Object?>> _artifactSignature(
  List<OfficialHistoryArtifact> artifacts,
) {
  final rows = <Map<String, Object?>>[
    for (final artifact in artifacts)
      <String, Object?>{
        'attachmentId': artifact.attachmentId,
        'artifactId': artifact.artifactId,
        'version': artifact.version,
        'name': artifact.name,
        'mime': artifact.mime,
        'accessible': artifact.accessible,
      },
  ];
  rows.sort((a, b) {
    final left = jsonEncode(a);
    final right = jsonEncode(b);
    return left.compareTo(right);
  });
  return rows;
}

String _digest(Map<String, Object?> payload) =>
    sha256.convert(utf8.encode(jsonEncode(payload))).toString();

/// Decides `reuse / append / rebuild / blocked` for one logical mapping.
///
/// [mappingUsable] is false when the stored mapping is corrupt, retired or in
/// a state that must be rebuilt; [bindingAuthorized] is false once the G3a
/// ledger no longer holds the mapping's active authorization (revoked/account
/// switch). Both cases force the old generation out.
///
/// [appendSupported] must only be true when the driver can perform a verified
/// in-place append (`appendSeededEvents`); when false, added turns rebuild.
OfficialSessionChangePlan planOfficialSessionChange({
  required OfficialSessionBindingStamp? mappedBinding,
  required OfficialSessionHistoryState? mappedHistory,
  required OfficialHistorySelection current,
  required OfficialSessionBindingStamp currentBinding,
  bool appendSupported = false,
  bool bindingAuthorized = true,
  bool mappingUsable = true,
}) {
  final records = officialSessionSourceRecords(current);
  if (!bindingAuthorized) {
    return OfficialSessionChangePlan(
      action: OfficialSessionChangeAction.blocked,
      reason: OfficialSessionChangeReason.revoked,
      sourceCount: records.length,
    );
  }
  if (current.ownerAccountId != currentBinding.ownerAccountId) {
    return OfficialSessionChangePlan(
      action: OfficialSessionChangeAction.blocked,
      reason: OfficialSessionChangeReason.accountChanged,
      sourceCount: records.length,
    );
  }
  if (current.aiProfileId != currentBinding.aiProfileId ||
      current.aiAccountId != currentBinding.aiAccountId) {
    return OfficialSessionChangePlan(
      action: OfficialSessionChangeAction.blocked,
      reason: OfficialSessionChangeReason.aiChanged,
      sourceCount: records.length,
    );
  }
  if (current.conversationId != currentBinding.conversationId) {
    return OfficialSessionChangePlan(
      action: OfficialSessionChangeAction.blocked,
      reason: OfficialSessionChangeReason.conversationChanged,
      sourceCount: records.length,
    );
  }
  if (mappedBinding == null || mappedHistory == null) {
    return OfficialSessionChangePlan(
      action: OfficialSessionChangeAction.rebuild,
      reason: OfficialSessionChangeReason.initial,
      sourceCount: records.length,
      addedTurnCount: current.turnCount,
    );
  }
  if (!mappingUsable) {
    return OfficialSessionChangePlan(
      action: OfficialSessionChangeAction.rebuild,
      reason: OfficialSessionChangeReason.mappingInvalid,
      sourceCount: records.length,
      addedTurnCount: current.turnCount,
    );
  }
  if (mappedBinding.ownerAccountId != currentBinding.ownerAccountId) {
    return OfficialSessionChangePlan(
      action: OfficialSessionChangeAction.blocked,
      reason: OfficialSessionChangeReason.accountChanged,
      sourceCount: records.length,
    );
  }
  if (mappedBinding.aiProfileId != currentBinding.aiProfileId ||
      mappedBinding.aiAccountId != currentBinding.aiAccountId) {
    return OfficialSessionChangePlan(
      action: OfficialSessionChangeAction.blocked,
      reason: OfficialSessionChangeReason.aiChanged,
      sourceCount: records.length,
    );
  }
  if (mappedBinding.conversationId != currentBinding.conversationId) {
    return OfficialSessionChangePlan(
      action: OfficialSessionChangeAction.blocked,
      reason: OfficialSessionChangeReason.conversationChanged,
      sourceCount: records.length,
    );
  }
  if (mappedBinding.authGeneration != currentBinding.authGeneration) {
    return OfficialSessionChangePlan(
      action: OfficialSessionChangeAction.blocked,
      reason: OfficialSessionChangeReason.authChanged,
      sourceCount: records.length,
    );
  }
  if (mappedBinding.personaVersion != currentBinding.personaVersion) {
    return OfficialSessionChangePlan(
      action: OfficialSessionChangeAction.blocked,
      reason: OfficialSessionChangeReason.personaChanged,
      sourceCount: records.length,
    );
  }
  if (mappedBinding.bindingDigest != currentBinding.bindingDigest) {
    return OfficialSessionChangePlan(
      action: OfficialSessionChangeAction.blocked,
      reason: OfficialSessionChangeReason.bindingChanged,
      sourceCount: records.length,
    );
  }
  // A changed visibility floor is never a silent append: older imported turns
  // may have become invisible or a new lower bound may expose different rows.
  if (mappedHistory.firstVisibleSeq != current.firstVisibleSeq) {
    return OfficialSessionChangePlan(
      action: OfficialSessionChangeAction.rebuild,
      reason: OfficialSessionChangeReason.floorChanged,
      sourceCount: records.length,
      addedTurnCount: current.turnCount,
    );
  }
  if (current.sourceCutoffSeq < mappedHistory.sourceCutoffSeq) {
    return OfficialSessionChangePlan(
      action: OfficialSessionChangeAction.rebuild,
      reason: OfficialSessionChangeReason.cutoffRewound,
      sourceCount: records.length,
      addedTurnCount: current.turnCount,
    );
  }

  final previous = mappedHistory.sources;
  final currentById = <String, OfficialSessionSourceRecord>{
    for (final record in records) record.messageId: record,
  };
  for (final record in previous) {
    if (!currentById.containsKey(record.messageId)) {
      // Edited, recalled, deleted or below the floor: PR1 selection omits such
      // turns, so a previously imported source ID disappearing is a rebuild.
      return OfficialSessionChangePlan(
        action: OfficialSessionChangeAction.rebuild,
        reason: OfficialSessionChangeReason.sourceRemoved,
        sourceCount: records.length,
        addedTurnCount: current.turnCount,
      );
    }
  }
  // The old source list must remain an exact prefix of the new one.
  for (var i = 0; i < previous.length && i < records.length; i++) {
    final old = previous[i];
    final now = records[i];
    if (old.messageId != now.messageId) {
      return OfficialSessionChangePlan(
        action: OfficialSessionChangeAction.rebuild,
        reason: OfficialSessionChangeReason.sourceReordered,
        sourceCount: records.length,
        addedTurnCount: current.turnCount,
      );
    }
    if (old.seq != now.seq) {
      return OfficialSessionChangePlan(
        action: OfficialSessionChangeAction.rebuild,
        reason: OfficialSessionChangeReason.sourceSeqChanged,
        sourceCount: records.length,
        addedTurnCount: current.turnCount,
      );
    }
    if (old.revision != now.revision) {
      return OfficialSessionChangePlan(
        action: OfficialSessionChangeAction.rebuild,
        reason: OfficialSessionChangeReason.sourceRevisionChanged,
        sourceCount: records.length,
        addedTurnCount: current.turnCount,
      );
    }
    if (old.digest != now.digest) {
      return OfficialSessionChangePlan(
        action: OfficialSessionChangeAction.rebuild,
        reason: OfficialSessionChangeReason.sourceContentChanged,
        sourceCount: records.length,
        addedTurnCount: current.turnCount,
      );
    }
  }
  if (records.length > previous.length) {
    final added = records.length - previous.length;
    final addedTurns = added ~/ 2;
    if (added % 2 != 0 || addedTurns < 1) {
      // A half turn can never be appended to a complete-turn history.
      return OfficialSessionChangePlan(
        action: OfficialSessionChangeAction.rebuild,
        reason: OfficialSessionChangeReason.sourceContentChanged,
        sourceCount: records.length,
        addedTurnCount: current.turnCount,
      );
    }
    if (!appendSupported) {
      return OfficialSessionChangePlan(
        action: OfficialSessionChangeAction.rebuild,
        reason: OfficialSessionChangeReason.appendUnsupported,
        sourceCount: records.length,
        addedTurnCount: addedTurns,
      );
    }
    return OfficialSessionChangePlan(
      action: OfficialSessionChangeAction.append,
      reason: OfficialSessionChangeReason.sourceAdded,
      sourceCount: records.length,
      addedTurnCount: addedTurns,
    );
  }
  if (records.length < previous.length) {
    // Defensive: a removed record would already have been caught above.
    return OfficialSessionChangePlan(
      action: OfficialSessionChangeAction.rebuild,
      reason: OfficialSessionChangeReason.sourceRemoved,
      sourceCount: records.length,
      addedTurnCount: current.turnCount,
    );
  }
  return OfficialSessionChangePlan(
    action: OfficialSessionChangeAction.reuse,
    reason: OfficialSessionChangeReason.unchanged,
    sourceCount: records.length,
  );
}

/// Builds the append plan after the driver explicitly rejected a supported
/// append (`supported: false` or a rejected receipt): the same selection must
/// be rebuilt as a new generation, never reported as appended.
OfficialSessionChangePlan rebuildAfterAppendRejected(
  OfficialHistorySelection current,
) => OfficialSessionChangePlan(
  action: OfficialSessionChangeAction.rebuild,
  reason: OfficialSessionChangeReason.appendRejected,
  sourceCount: current.sourceMessageIds.length,
  addedTurnCount: current.turnCount,
);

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

Map<String, Object?> _map(Object? value, String key) {
  if (value is! Map) _bad(key);
  final out = <String, Object?>{};
  for (final entry in value.entries) {
    if (entry.key is! String) _bad(key);
    out[entry.key as String] = entry.value;
  }
  return out;
}
