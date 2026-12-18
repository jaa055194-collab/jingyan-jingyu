/// R3/G3b history seed contract: authorized history selection, complete-turn
/// pairing, DSH-shaped seed events, boundary calculation and the reference
/// session-log validator.
///
/// The public repository has no private DSH runtime. This library owns the
/// pure, deterministic part of "Host 桥历史准备":
///
///   source rows -> `selectOfficialHistoryTurns` -> `OfficialHistoryTurn`s
///   -> `buildOfficialHistorySeed` -> continuous, validated seed events
///   -> private driver turns it into a real DSH session
///
/// Invariants (all fail closed with stable codes, never echoing history text):
///  * A turn exists only when a user row and its explicitly linked AI reply
///    (`replyToMessageId`) are both present, visible and non-empty.
///  * Same text with different source IDs is kept as two turns; the same
///    source ID is deduplicated by keeping its latest revision.
///  * Recalled, deleted, hidden, foreign-speaker, unpaired, empty and
///    out-of-cutoff rows never enter a seed.
///  * Seed events are numbered continuously from 0 and always form complete
///    `turn/start` -> `step/start` -> messages/surface ops -> `step/end` ->
///    `turn/end` groups. The protected system header is empty: the real
///    persona is injected by G3a at bind time, never duplicated into the seed.
///  * Tool calls, when present, must be paired with their result and are only
///    data in the log: building or validating a seed never executes a tool and
///    never delivers current input.
///  * `expectedBoundary` is the exclusive end offset of the imported DSH log
///    (`events.length`); an empty session has boundary 0.
library;

import 'dart:convert';

import 'package:crypto/crypto.dart' show sha256;

import 'official_request_projector.dart';

/// Stable identifiers of the G3b seed wire contract.
abstract final class OfficialHistorySeedContract {
  static const int schemaVersion = 1;
  static const String kind = 'jingyu.official.history-seed';

  /// Hard safety bounds; a complete history is paginated by the official page,
  /// the seed itself carries complete turns only.
  static const int maxEvents = 20000;
  static const int maxTurns = 2000;

  static const String turnStart = 'turn/start';
  static const String stepStart = 'step/start';
  static const String message = 'message';
  static const String surfaceOp = 'surface/op';
  static const String toolCall = 'tool/call';
  static const String toolResult = 'tool/result';
  static const String stepEnd = 'step/end';
  static const String turnEnd = 'turn/end';

  static const Set<String> eventTypes = <String>{
    turnStart,
    stepStart,
    message,
    surfaceOp,
    toolCall,
    toolResult,
    stepEnd,
    turnEnd,
  };
}

enum OfficialHistoryRole {
  user('user'),
  assistant('assistant');

  const OfficialHistoryRole(this.wire);
  final String wire;

  static OfficialHistoryRole parse(Object? value) {
    for (final role in values) {
      if (role.wire == value) return role;
    }
    throw const FormatException('invalid_field: role');
  }
}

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

/// One referenced artifact/attachment shown with a historical message.
///
/// Only a reference is carried. `accessible == false` means the source is no
/// longer readable (revoked/deleted/expired/out of floor); the seed and page
/// must show it as unavailable and never include its bytes.
final class OfficialHistoryArtifact {
  const OfficialHistoryArtifact({
    required this.attachmentId,
    this.artifactId,
    this.version,
    required this.name,
    required this.mime,
    required this.accessible,
    this.refId,
  });

  final String attachmentId;
  final String? artifactId;
  final int? version;
  final String name;
  final String mime;
  final bool accessible;

  /// Authorized read reference (A1 `refId`) when the caller received one.
  final String? refId;

  Map<String, Object?> toJson() => <String, Object?>{
    'attachmentId': attachmentId,
    if (artifactId != null) 'artifactId': artifactId,
    if (version != null) 'version': version,
    'name': name,
    'mime': mime,
    'accessible': accessible,
    if (refId != null) 'refId': refId,
  };

  factory OfficialHistoryArtifact.fromJson(Object? raw) {
    final json = _map(raw, 'artifact');
    return OfficialHistoryArtifact(
      attachmentId: _text(json['attachmentId'], 'artifact.attachmentId'),
      artifactId: json['artifactId'] == null
          ? null
          : _text(json['artifactId'], 'artifact.artifactId'),
      version: _optInt(json['version'], 'artifact.version'),
      name: _text(json['name'], 'artifact.name'),
      mime: _text(json['mime'], 'artifact.mime'),
      accessible: _bool(json['accessible'], 'artifact.accessible'),
      refId: json['refId'] == null
          ? null
          : _text(json['refId'], 'artifact.refId'),
    );
  }

  @override
  bool operator ==(Object other) =>
      other is OfficialHistoryArtifact &&
      other.attachmentId == attachmentId &&
      other.artifactId == artifactId &&
      other.version == version &&
      other.name == name &&
      other.mime == mime &&
      other.accessible == accessible &&
      other.refId == refId;

  @override
  int get hashCode => Object.hash(
    attachmentId,
    artifactId,
    version,
    name,
    mime,
    accessible,
    refId,
  );

  @override
  String toString() =>
      'OfficialHistoryArtifact(attachment: $attachmentId, accessible: $accessible)';
}

/// One raw source row read from the authorized host history.
///
/// `replyToMessageId` is the explicit pairing link for an assistant reply.
/// Adjacent-message guessing is never used. `recalled`/`deleted`/`hidden` rows
/// are retained so selection can drop them and generation rules can detect a
/// change; they never enter a seed.
final class OfficialHistorySourceMessage {
  const OfficialHistorySourceMessage({
    required this.messageId,
    required this.seq,
    required this.revision,
    required this.role,
    required this.senderId,
    this.senderName,
    required this.text,
    this.atUtcMs,
    this.replyToMessageId,
    this.artifacts = const <OfficialHistoryArtifact>[],
    this.recalled = false,
    this.deleted = false,
    this.hidden = false,
  });

  final String messageId;
  final int seq;
  final int revision;
  final OfficialHistoryRole role;
  final String senderId;
  final String? senderName;
  final String text;
  final int? atUtcMs;
  final String? replyToMessageId;
  final List<OfficialHistoryArtifact> artifacts;
  final bool recalled;
  final bool deleted;
  final bool hidden;

  bool get isUsable => !recalled && !deleted && !hidden;

  Map<String, Object?> toJson() => <String, Object?>{
    'messageId': messageId,
    'seq': seq,
    'revision': revision,
    'role': role.wire,
    'senderId': senderId,
    if (senderName != null) 'senderName': senderName,
    'text': text,
    if (atUtcMs != null) 'atUtcMs': atUtcMs,
    if (replyToMessageId != null) 'replyToMessageId': replyToMessageId,
    if (artifacts.isNotEmpty)
      'artifacts': [for (final artifact in artifacts) artifact.toJson()],
    if (recalled) 'recalled': true,
    if (deleted) 'deleted': true,
    if (hidden) 'hidden': true,
  };

  factory OfficialHistorySourceMessage.fromJson(Object? raw) {
    final json = _map(raw, 'sourceMessage');
    final rawArtifacts = json['artifacts'];
    if (rawArtifacts != null && rawArtifacts is! List) _bad('artifacts');
    return OfficialHistorySourceMessage(
      messageId: _text(json['messageId'], 'messageId'),
      seq: _int(json['seq'], 'seq'),
      revision: _int(json['revision'], 'revision'),
      role: OfficialHistoryRole.parse(json['role']),
      senderId: _text(json['senderId'], 'senderId'),
      senderName: json['senderName'] == null
          ? null
          : _text(json['senderName'], 'senderName'),
      text: _text(json['text'], 'text', allowEmpty: true),
      atUtcMs: _optInt(json['atUtcMs'], 'atUtcMs'),
      replyToMessageId: json['replyToMessageId'] == null
          ? null
          : _text(json['replyToMessageId'], 'replyToMessageId'),
      artifacts: rawArtifacts == null
          ? const <OfficialHistoryArtifact>[]
          : <OfficialHistoryArtifact>[
              for (final item in rawArtifacts as List)
                OfficialHistoryArtifact.fromJson(item),
            ],
      recalled: json['recalled'] == true,
      deleted: json['deleted'] == true,
      hidden: json['hidden'] == true,
    );
  }
}

/// One complete user+AI turn selected for the seed.
final class OfficialHistoryTurn {
  const OfficialHistoryTurn({
    required this.userMessageId,
    required this.assistantMessageId,
    required this.userSeq,
    required this.assistantSeq,
    this.userRevision = 0,
    this.assistantRevision = 0,
    required this.userText,
    required this.assistantText,
    this.userAtUtcMs,
    this.assistantAtUtcMs,
    this.userSenderId,
    this.userSenderName,
    this.assistantSenderId,
    this.artifacts = const <OfficialHistoryArtifact>[],
    this.userArtifacts = const <OfficialHistoryArtifact>[],
    this.assistantArtifacts = const <OfficialHistoryArtifact>[],
  });

  final String userMessageId;
  final String assistantMessageId;
  final int userSeq;
  final int assistantSeq;
  final int userRevision;
  final int assistantRevision;
  final String userText;
  final String assistantText;
  final int? userAtUtcMs;
  final int? assistantAtUtcMs;
  final String? userSenderId;
  final String? userSenderName;
  final String? assistantSenderId;

  /// Combined artifact references (user artifacts first, then assistant).
  final List<OfficialHistoryArtifact> artifacts;

  /// Artifact references attached to the user message (own sourceId/surface).
  final List<OfficialHistoryArtifact> userArtifacts;

  /// Artifact references attached to the assistant reply (own sourceId/surface).
  final List<OfficialHistoryArtifact> assistantArtifacts;

  Map<String, Object?> toJson() => <String, Object?>{
    'userMessageId': userMessageId,
    'assistantMessageId': assistantMessageId,
    'userSeq': userSeq,
    'assistantSeq': assistantSeq,
    if (userRevision > 0) 'userRevision': userRevision,
    if (assistantRevision > 0) 'assistantRevision': assistantRevision,
    'userText': userText,
    'assistantText': assistantText,
    if (userAtUtcMs != null) 'userAtUtcMs': userAtUtcMs,
    if (assistantAtUtcMs != null) 'assistantAtUtcMs': assistantAtUtcMs,
    if (userSenderId != null) 'userSenderId': userSenderId,
    if (userSenderName != null) 'userSenderName': userSenderName,
    if (assistantSenderId != null) 'assistantSenderId': assistantSenderId,
    if (artifacts.isNotEmpty)
      'artifacts': [for (final artifact in artifacts) artifact.toJson()],
    if (userArtifacts.isNotEmpty)
      'userArtifacts': [for (final artifact in userArtifacts) artifact.toJson()],
    if (assistantArtifacts.isNotEmpty)
      'assistantArtifacts': [
        for (final artifact in assistantArtifacts) artifact.toJson(),
      ],
  };

  factory OfficialHistoryTurn.fromJson(Object? raw) {
    final json = _map(raw, 'turn');
    final rawArtifacts = json['artifacts'];
    if (rawArtifacts != null && rawArtifacts is! List) _bad('artifacts');
    final rawUser = json['userArtifacts'];
    final rawAssistant = json['assistantArtifacts'];
    if (rawUser != null && rawUser is! List) _bad('userArtifacts');
    if (rawAssistant != null && rawAssistant is! List) _bad('assistantArtifacts');
    List<OfficialHistoryArtifact> parseList(Object? list, String key) =>
        list == null
        ? const <OfficialHistoryArtifact>[]
        : <OfficialHistoryArtifact>[
            for (final item in list as List)
              OfficialHistoryArtifact.fromJson(item),
          ];
    final combined = parseList(rawArtifacts, 'artifacts');
    final hasSplit = rawUser != null || rawAssistant != null;
    final userArtifacts = parseList(rawUser, 'userArtifacts');
    final assistantArtifacts = hasSplit
        ? parseList(rawAssistant, 'assistantArtifacts')
        : combined;
    return OfficialHistoryTurn(
      userMessageId: _text(json['userMessageId'], 'userMessageId'),
      assistantMessageId: _text(
        json['assistantMessageId'],
        'assistantMessageId',
      ),
      userSeq: _int(json['userSeq'], 'userSeq'),
      assistantSeq: _int(json['assistantSeq'], 'assistantSeq'),
      userRevision: json['userRevision'] == null
          ? 0
          : _int(json['userRevision'], 'userRevision'),
      assistantRevision: json['assistantRevision'] == null
          ? 0
          : _int(json['assistantRevision'], 'assistantRevision'),
      userText: _text(json['userText'], 'userText'),
      assistantText: _text(json['assistantText'], 'assistantText'),
      userAtUtcMs: _optInt(json['userAtUtcMs'], 'userAtUtcMs'),
      assistantAtUtcMs: _optInt(json['assistantAtUtcMs'], 'assistantAtUtcMs'),
      userSenderId: json['userSenderId'] == null
          ? null
          : _text(json['userSenderId'], 'userSenderId'),
      userSenderName: json['userSenderName'] == null
          ? null
          : _text(json['userSenderName'], 'userSenderName'),
      assistantSenderId: json['assistantSenderId'] == null
          ? null
          : _text(json['assistantSenderId'], 'assistantSenderId'),
      artifacts: hasSplit
          ? List<OfficialHistoryArtifact>.unmodifiable(<OfficialHistoryArtifact>[
              ...userArtifacts,
              ...assistantArtifacts,
            ])
          : combined,
      userArtifacts: List<OfficialHistoryArtifact>.unmodifiable(userArtifacts),
      assistantArtifacts: List<OfficialHistoryArtifact>.unmodifiable(
        assistantArtifacts,
      ),
    );
  }
}

/// Selection result: complete turns in ascending source order plus the source
/// watermark this selection was computed at. Diagnostics are counts only and
/// never contain message text or IDs.
final class OfficialHistorySelection {
  const OfficialHistorySelection({
    required this.ownerAccountId,
    required this.aiProfileId,
    required this.aiAccountId,
    required this.conversationId,
    required this.sourceCutoffSeq,
    required this.sourceRevision,
    this.firstVisibleSeq,
    required this.turns,
    required this.skippedIncomplete,
    required this.skippedUnpaired,
    required this.skippedInvisible,
    required this.skippedForeignSpeaker,
    required this.skippedEmpty,
    required this.skippedDuplicates,
  });

  final String ownerAccountId;
  final String aiProfileId;
  final String aiAccountId;
  final String conversationId;

  /// Exclusive source upper bound (host `headSeq + 1`; 0 for an empty scope).
  final int sourceCutoffSeq;

  /// Highest source revision observed when this selection was computed.
  final int sourceRevision;

  /// Host-confirmed visibility floor (M2 `firstVisibleSeq`), or null when the
  /// host did not provide one / no floor applies. A changed floor is a new
  /// generation, never a silent incremental append.
  final int? firstVisibleSeq;

  final List<OfficialHistoryTurn> turns;
  final int skippedIncomplete;
  final int skippedUnpaired;
  final int skippedInvisible;
  final int skippedForeignSpeaker;
  final int skippedEmpty;
  final int skippedDuplicates;

  int get turnCount => turns.length;

  List<String> get sourceMessageIds => <String>[
    for (final turn in turns) ...<String>[
      turn.userMessageId,
      turn.assistantMessageId,
    ],
  ];

  Map<String, Object?> toJson() => <String, Object?>{
    'ownerAccountId': ownerAccountId,
    'aiProfileId': aiProfileId,
    'aiAccountId': aiAccountId,
    'conversationId': conversationId,
    'sourceCutoffSeq': sourceCutoffSeq,
    'sourceRevision': sourceRevision,
    if (firstVisibleSeq != null) 'firstVisibleSeq': firstVisibleSeq,
    'turns': [for (final turn in turns) turn.toJson()],
    'diagnostics': <String, Object?>{
      'turns': turns.length,
      'skippedIncomplete': skippedIncomplete,
      'skippedUnpaired': skippedUnpaired,
      'skippedInvisible': skippedInvisible,
      'skippedForeignSpeaker': skippedForeignSpeaker,
      'skippedEmpty': skippedEmpty,
      'skippedDuplicates': skippedDuplicates,
    },
  };

  factory OfficialHistorySelection.fromJson(Object? raw) {
    final json = _map(raw, 'selection');
    final rawTurns = json['turns'];
    if (rawTurns is! List) _bad('turns');
    final diag = json['diagnostics'] == null
        ? const <String, Object?>{}
        : _map(json['diagnostics'], 'diagnostics');
    int d(String key) => diag[key] == null ? 0 : _int(diag[key], key);
    return OfficialHistorySelection(
      ownerAccountId: _text(json['ownerAccountId'], 'ownerAccountId'),
      aiProfileId: _text(json['aiProfileId'], 'aiProfileId'),
      aiAccountId: _text(json['aiAccountId'], 'aiAccountId'),
      conversationId: _text(json['conversationId'], 'conversationId'),
      sourceCutoffSeq: _int(json['sourceCutoffSeq'], 'sourceCutoffSeq'),
      sourceRevision: _int(json['sourceRevision'], 'sourceRevision'),
      firstVisibleSeq: json['firstVisibleSeq'] == null
          ? null
          : _int(json['firstVisibleSeq'], 'firstVisibleSeq', min: 1),
      turns: List<OfficialHistoryTurn>.unmodifiable(<OfficialHistoryTurn>[
        for (final item in rawTurns) OfficialHistoryTurn.fromJson(item),
      ]),
      skippedIncomplete: d('skippedIncomplete'),
      skippedUnpaired: d('skippedUnpaired'),
      skippedInvisible: d('skippedInvisible'),
      skippedForeignSpeaker: d('skippedForeignSpeaker'),
      skippedEmpty: d('skippedEmpty'),
      skippedDuplicates: d('skippedDuplicates'),
    );
  }
}

/// Selects complete, authorized turns from raw source rows.
///
/// Direct owner-AI scope (`group == false`): user rows must come from
/// [ownerAccountId] and AI replies from [aiAccountId]. Group scope
/// (`group == true`): user rows may also come from [allowedOtherSpeakerIds];
/// any other speaker is dropped (isolation), and speaker identity is preserved
/// on the turn. Group sending is not part of G3b.
///
/// `cutoffSeq` is exclusive: rows with `seq >= cutoffSeq` are outside the
/// snapshot. `excludedMessageIds` removes already-consumed rows. `maxTurns`
/// keeps only the newest N complete turns (model-context windows); history
/// display should leave it null and paginate the seed.
OfficialHistorySelection selectOfficialHistoryTurns({
  required List<OfficialHistorySourceMessage> messages,
  required String ownerAccountId,
  required String aiProfileId,
  required String aiAccountId,
  required String conversationId,
  int? cutoffSeq,
  int? sourceRevision,
  int? firstVisibleSeq,
  bool group = false,
  Set<String> allowedOtherSpeakerIds = const <String>{},
  Set<String> excludedMessageIds = const <String>{},
  int? maxTurns,
}) {
  final owner = _text(ownerAccountId, 'ownerAccountId');
  final profile = _text(aiProfileId, 'aiProfileId');
  final ai = _text(aiAccountId, 'aiAccountId');
  final conv = _text(conversationId, 'conversationId');
  if (cutoffSeq != null && cutoffSeq < 0) _bad('cutoffSeq');
  if (sourceRevision != null && sourceRevision < 0) _bad('sourceRevision');
  if (firstVisibleSeq != null && firstVisibleSeq < 1) {
    _bad('firstVisibleSeq');
  }
  if (maxTurns != null && maxTurns < 0) _bad('maxTurns');

  var maxSeq = 0;
  var maxRevision = 0;
  var skippedInvisible = 0;
  var skippedForeignSpeaker = 0;
  var skippedIncomplete = 0;
  var skippedUnpaired = 0;
  var skippedEmpty = 0;
  var skippedDuplicates = 0;

  // Deduplicate by stable source ID: the latest effective revision wins. Equal
  // revision duplicates are idempotently ignored (first wins), so a repeated
  // sync of the same row never creates a second turn.
  final byId = <String, OfficialHistorySourceMessage>{};
  for (final row in messages) {
    if (row.seq > maxSeq) maxSeq = row.seq;
    if (row.revision > maxRevision) maxRevision = row.revision;
    final existing = byId[row.messageId];
    if (existing == null) {
      byId[row.messageId] = row;
      continue;
    }
    skippedDuplicates++;
    if (row.revision > existing.revision) byId[row.messageId] = row;
  }

  bool speakerAllowed(OfficialHistorySourceMessage row) {
    if (row.role == OfficialHistoryRole.assistant) {
      return row.senderId == ai;
    }
    if (row.senderId == owner) return true;
    return group && allowedOtherSpeakerIds.contains(row.senderId);
  }

  final usable = <OfficialHistorySourceMessage>[];
  for (final row in byId.values) {
    if (excludedMessageIds.contains(row.messageId)) {
      skippedUnpaired++;
      continue;
    }
    if (cutoffSeq != null && row.seq >= cutoffSeq) {
      skippedIncomplete++;
      continue;
    }
    // M2 visibility floor: rows below the host-confirmed first visible seq are
    // not visible history, even if a caller forgot to mark them hidden.
    if (firstVisibleSeq != null && row.seq < firstVisibleSeq) {
      skippedInvisible++;
      continue;
    }
    if (!row.isUsable) {
      skippedInvisible++;
      continue;
    }
    if (!speakerAllowed(row)) {
      skippedForeignSpeaker++;
      continue;
    }
    usable.add(row);
  }

  final usersById = <String, OfficialHistorySourceMessage>{
    for (final row in usable)
      if (row.role == OfficialHistoryRole.user) row.messageId: row,
  };

  // Explicit pairing only: an assistant row names its user row through
  // `replyToMessageId`. An assistant without a valid user reply target is
  // unpaired; a user without a linked assistant is incomplete.
  final repliesByUser = <String, OfficialHistorySourceMessage>{};
  for (final row in usable) {
    if (row.role != OfficialHistoryRole.assistant) continue;
    final targetId = row.replyToMessageId;
    if (targetId == null || !usersById.containsKey(targetId)) {
      skippedUnpaired++;
      continue;
    }
    final existing = repliesByUser[targetId];
    if (existing == null) {
      repliesByUser[targetId] = row;
      continue;
    }
    // Multiple replies to the same user row: keep the first by source seq.
    skippedUnpaired++;
    if (row.seq < existing.seq) repliesByUser[targetId] = row;
  }

  final turns = <OfficialHistoryTurn>[];
  for (final user in usersById.values) {
    final reply = repliesByUser[user.messageId];
    if (reply == null) {
      skippedIncomplete++;
      continue;
    }
    if (user.text.trim().isEmpty || reply.text.trim().isEmpty) {
      skippedEmpty++;
      continue;
    }
    if (user.seq >= reply.seq) {
      // A reply that precedes or equals its source row cannot be a valid
      // historical turn; never fabricate ordering.
      skippedIncomplete++;
      continue;
    }
    List<OfficialHistoryArtifact> dedupe(
      List<OfficialHistoryArtifact> source,
    ) {
      final out = <OfficialHistoryArtifact>[];
      final seen = <String>{};
      for (final artifact in source) {
        final key =
            '${artifact.attachmentId}\u0000${artifact.artifactId ?? ''}\u0000${artifact.version ?? ''}';
        if (seen.add(key)) out.add(artifact);
      }
      return out;
    }

    // Keep user and assistant artifacts attributed to their owning message:
    // the seed emits user surface ops with the user source ID and assistant
    // surface ops with the assistant source ID.
    final userArtifacts = List<OfficialHistoryArtifact>.unmodifiable(
      dedupe(user.artifacts),
    );
    final assistantArtifacts = List<OfficialHistoryArtifact>.unmodifiable(
      dedupe(reply.artifacts),
    );
    final artifacts = List<OfficialHistoryArtifact>.unmodifiable(
      <OfficialHistoryArtifact>[...userArtifacts, ...assistantArtifacts],
    );
    turns.add(
      OfficialHistoryTurn(
        userMessageId: user.messageId,
        assistantMessageId: reply.messageId,
        userSeq: user.seq,
        assistantSeq: reply.seq,
        userRevision: user.revision,
        assistantRevision: reply.revision,
        userText: user.text,
        assistantText: reply.text,
        userAtUtcMs: user.atUtcMs,
        assistantAtUtcMs: reply.atUtcMs,
        userSenderId: user.senderId,
        userSenderName: user.senderName,
        assistantSenderId: reply.senderId,
        artifacts: artifacts,
        userArtifacts: userArtifacts,
        assistantArtifacts: assistantArtifacts,
      ),
    );
  }
  turns.sort((a, b) {
    final byUser = a.userSeq.compareTo(b.userSeq);
    return byUser != 0 ? byUser : a.assistantSeq.compareTo(b.assistantSeq);
  });
  var kept = turns;
  if (maxTurns != null && kept.length > maxTurns) {
    kept = kept.sublist(kept.length - maxTurns);
  }
  final effectiveCutoff = cutoffSeq ?? (maxSeq == 0 ? 0 : maxSeq + 1);
  return OfficialHistorySelection(
    ownerAccountId: owner,
    aiProfileId: profile,
    aiAccountId: ai,
    conversationId: conv,
    sourceCutoffSeq: effectiveCutoff,
    sourceRevision: sourceRevision ?? maxRevision,
    firstVisibleSeq: firstVisibleSeq,
    turns: List<OfficialHistoryTurn>.unmodifiable(kept),
    skippedIncomplete: skippedIncomplete,
    skippedUnpaired: skippedUnpaired,
    skippedInvisible: skippedInvisible,
    skippedForeignSpeaker: skippedForeignSpeaker,
    skippedEmpty: skippedEmpty,
    skippedDuplicates: skippedDuplicates,
  );
}

/// Binding metadata embedded in the seed header. It never carries persona text
/// or system prompt content; `headerSystem` must stay empty.
final class OfficialHistorySeedMetadata {
  const OfficialHistorySeedMetadata({
    required this.ownerAccountId,
    required this.aiProfileId,
    required this.aiAccountId,
    required this.aiDisplayName,
    required this.conversationId,
    this.workspaceId,
    required this.personaVersion,
    required this.authGeneration,
    required this.sessionGeneration,
    required this.importBatchId,
    required this.sourceCutoffSeq,
    required this.sourceRevision,
    required this.bindingDigest,
    this.headerSystem = '',
    this.schemaVersion = OfficialHistorySeedContract.schemaVersion,
    this.kind = OfficialHistorySeedContract.kind,
  });

  final int schemaVersion;
  final String kind;
  final String ownerAccountId;
  final String aiProfileId;
  final String aiAccountId;
  final String aiDisplayName;
  final String conversationId;
  final String? workspaceId;
  final int personaVersion;
  final int authGeneration;
  final int sessionGeneration;
  final String importBatchId;
  final int sourceCutoffSeq;
  final int sourceRevision;
  final String bindingDigest;

  /// Protected seed system header. Always empty in G3b: the `jingyu-persona`
  /// persona is injected once by the G3a binding, never copied into history.
  final String headerSystem;

  Map<String, Object?> toJson() => <String, Object?>{
    'schemaVersion': schemaVersion,
    'kind': kind,
    'ownerAccountId': ownerAccountId,
    'aiProfileId': aiProfileId,
    'aiAccountId': aiAccountId,
    'aiDisplayName': aiDisplayName,
    'conversationId': conversationId,
    if (workspaceId != null) 'workspaceId': workspaceId,
    'personaVersion': personaVersion,
    'authGeneration': authGeneration,
    'sessionGeneration': sessionGeneration,
    'importBatchId': importBatchId,
    'sourceCutoffSeq': sourceCutoffSeq,
    'sourceRevision': sourceRevision,
    'bindingDigest': bindingDigest,
    'header': <String, Object?>{'system': headerSystem},
  };

  factory OfficialHistorySeedMetadata.fromJson(Object? raw) {
    final json = _map(raw, 'metadata');
    final header = json['header'] == null
        ? const <String, Object?>{}
        : _map(json['header'], 'header');
    return OfficialHistorySeedMetadata(
      schemaVersion: json['schemaVersion'] == null
          ? OfficialHistorySeedContract.schemaVersion
          : _int(json['schemaVersion'], 'schemaVersion'),
      kind: _text(json['kind'], 'kind'),
      ownerAccountId: _text(json['ownerAccountId'], 'ownerAccountId'),
      aiProfileId: _text(json['aiProfileId'], 'aiProfileId'),
      aiAccountId: _text(json['aiAccountId'], 'aiAccountId'),
      aiDisplayName: _text(json['aiDisplayName'], 'aiDisplayName'),
      conversationId: _text(json['conversationId'], 'conversationId'),
      workspaceId: json['workspaceId'] == null
          ? null
          : _text(json['workspaceId'], 'workspaceId'),
      personaVersion: _int(json['personaVersion'], 'personaVersion', min: 1),
      authGeneration: _int(json['authGeneration'], 'authGeneration'),
      sessionGeneration: _int(
        json['sessionGeneration'],
        'sessionGeneration',
        min: 1,
      ),
      importBatchId: _text(json['importBatchId'], 'importBatchId'),
      sourceCutoffSeq: _int(json['sourceCutoffSeq'], 'sourceCutoffSeq'),
      sourceRevision: _int(json['sourceRevision'], 'sourceRevision'),
      bindingDigest: _text(json['bindingDigest'], 'bindingDigest'),
      headerSystem: header['system'] == null
          ? ''
          : _text(header['system'], 'header.system', allowEmpty: true),
    );
  }

  OfficialHistorySeedMetadata copyWith({
    String? workspaceId,
    String? headerSystem,
    int? sessionGeneration,
  }) => OfficialHistorySeedMetadata(
    ownerAccountId: ownerAccountId,
    aiProfileId: aiProfileId,
    aiAccountId: aiAccountId,
    aiDisplayName: aiDisplayName,
    conversationId: conversationId,
    workspaceId: workspaceId ?? this.workspaceId,
    personaVersion: personaVersion,
    authGeneration: authGeneration,
    sessionGeneration: sessionGeneration ?? this.sessionGeneration,
    importBatchId: importBatchId,
    sourceCutoffSeq: sourceCutoffSeq,
    sourceRevision: sourceRevision,
    bindingDigest: bindingDigest,
    headerSystem: headerSystem ?? this.headerSystem,
  );
}

/// One seed event. Only the fields relevant to its [type] are serialized; the
/// validator rejects missing or unknown-shape fields (unknown additive JSON
/// fields on decode are ignored, as with the other R3 contracts).
final class OfficialSeedEvent {
  const OfficialSeedEvent({
    required this.seq,
    required this.type,
    this.turn,
    this.step,
    this.role,
    this.content,
    this.sourceId,
    this.atUtcMs,
    this.senderId,
    this.senderName,
    this.artifacts = const <OfficialHistoryArtifact>[],
    this.op,
    this.artifact,
    this.toolCallId,
    this.toolName,
    this.toolArguments,
  });

  final int seq;
  final String type;
  final int? turn;
  final int? step;
  final String? role;
  final String? content;
  final String? sourceId;
  final int? atUtcMs;
  final String? senderId;
  final String? senderName;
  final List<OfficialHistoryArtifact> artifacts;
  final String? op;
  final OfficialHistoryArtifact? artifact;
  final String? toolCallId;
  final String? toolName;
  final String? toolArguments;

  Map<String, Object?> toJson() => <String, Object?>{
    'seq': seq,
    'type': type,
    if (turn != null) 'turn': turn,
    if (step != null) 'step': step,
    if (role != null) 'role': role,
    if (content != null) 'content': content,
    if (sourceId != null) 'sourceId': sourceId,
    if (atUtcMs != null) 'atUtcMs': atUtcMs,
    if (senderId != null) 'senderId': senderId,
    if (senderName != null) 'senderName': senderName,
    if (artifacts.isNotEmpty)
      'artifacts': [for (final artifact in artifacts) artifact.toJson()],
    if (op != null) 'op': op,
    if (artifact != null) 'artifact': artifact!.toJson(),
    if (toolCallId != null) 'toolCallId': toolCallId,
    if (toolName != null) 'toolName': toolName,
    if (toolArguments != null) 'toolArguments': toolArguments,
  };

  factory OfficialSeedEvent.fromJson(Object? raw) {
    final json = _map(raw, 'event');
    final rawArtifacts = json['artifacts'];
    if (rawArtifacts != null && rawArtifacts is! List) _bad('artifacts');
    return OfficialSeedEvent(
      seq: _int(json['seq'], 'seq'),
      type: _text(json['type'], 'type'),
      turn: _optInt(json['turn'], 'turn'),
      step: _optInt(json['step'], 'step'),
      role: json['role'] == null ? null : _text(json['role'], 'role'),
      content: json['content'] == null
          ? null
          : _text(json['content'], 'content', allowEmpty: true),
      sourceId: json['sourceId'] == null
          ? null
          : _text(json['sourceId'], 'sourceId'),
      atUtcMs: _optInt(json['atUtcMs'], 'atUtcMs'),
      senderId: json['senderId'] == null
          ? null
          : _text(json['senderId'], 'senderId'),
      senderName: json['senderName'] == null
          ? null
          : _text(json['senderName'], 'senderName'),
      artifacts: rawArtifacts == null
          ? const <OfficialHistoryArtifact>[]
          : <OfficialHistoryArtifact>[
              for (final item in rawArtifacts as List)
                OfficialHistoryArtifact.fromJson(item),
            ],
      op: json['op'] == null ? null : _text(json['op'], 'op'),
      artifact: json['artifact'] == null
          ? null
          : OfficialHistoryArtifact.fromJson(json['artifact']),
      toolCallId: json['toolCallId'] == null
          ? null
          : _text(json['toolCallId'], 'toolCallId'),
      toolName: json['toolName'] == null
          ? null
          : _text(json['toolName'], 'toolName'),
      toolArguments: json['toolArguments'] == null
          ? null
          : _text(json['toolArguments'], 'toolArguments', allowEmpty: true),
    );
  }
}

/// Complete validated seed: metadata + continuously numbered events. The
/// exclusive log end offset is [boundary] (`events.length`; 0 when empty).
final class OfficialHistorySeed {
  OfficialHistorySeed({
    required this.metadata,
    required List<OfficialSeedEvent> events,
  }) : events = List<OfficialSeedEvent>.unmodifiable(events),
       boundary = events.length;

  final OfficialHistorySeedMetadata metadata;
  final List<OfficialSeedEvent> events;

  /// Exclusive end offset of the DSH log this seed produces.
  final int boundary;

  late final String digest = sha256
      .convert(utf8.encode(jsonEncode(toJson())))
      .toString();

  Map<String, Object?> toJson() => <String, Object?>{
    'metadata': metadata.toJson(),
    'boundary': boundary,
    'events': [for (final event in events) event.toJson()],
  };

  factory OfficialHistorySeed.fromJson(Object? raw) {
    final json = _map(raw, 'seed');
    final rawEvents = json['events'];
    if (rawEvents is! List) _bad('events');
    return OfficialHistorySeed(
      metadata: OfficialHistorySeedMetadata.fromJson(json['metadata']),
      events: <OfficialSeedEvent>[
        for (final item in rawEvents) OfficialSeedEvent.fromJson(item),
      ],
    );
  }

  /// Canonical validated form, or throws [FormatException] with a stable code.
  Map<String, Object?> toVerifiedJson() {
    final result = validateOfficialHistorySeed(this);
    if (!result.ok) throw FormatException('invalid_seed: ${result.error}');
    return toJson();
  }
}

/// Builds a DSH-shaped seed from selected complete turns.
///
/// The event list is deterministic: `seq` starts at 0 and increments by 1;
/// each turn is `turn/start`, `step/start`, optional user/assistant messages
/// with paired tool data, artifact `surface/op`s, `step/end`, `turn/end`.
/// Artifacts carry references only; nothing here calls a tool or emits input.
OfficialHistorySeed buildOfficialHistorySeed({
  required OfficialHistorySeedMetadata metadata,
  required List<OfficialHistoryTurn> turns,
}) {
  if (metadata.headerSystem.isNotEmpty) {
    throw const FormatException('non_empty_system_header');
  }
  if (turns.length > OfficialHistorySeedContract.maxTurns) {
    throw const FormatException('too_many_turns');
  }
  final events = <OfficialSeedEvent>[];
  var seq = 0;
  void add(OfficialSeedEvent Function(int seq) build) {
    if (seq >= OfficialHistorySeedContract.maxEvents) {
      throw const FormatException('too_many_events');
    }
    events.add(build(seq));
    seq++;
  }

  for (var i = 0; i < turns.length; i++) {
    final turn = turns[i];
    if (turn.userText.trim().isEmpty || turn.assistantText.trim().isEmpty) {
      throw const FormatException('empty_message');
    }
    add(
      (s) => OfficialSeedEvent(
        seq: s,
        type: OfficialHistorySeedContract.turnStart,
        turn: i,
      ),
    );
    add(
      (s) => OfficialSeedEvent(
        seq: s,
        type: OfficialHistorySeedContract.stepStart,
        turn: i,
        step: 0,
      ),
    );
    // Legacy turns built with only `artifacts` keep that list on the assistant
    // message; selection-built turns carry explicit per-message attribution.
    final legacyArtifacts = turn.userArtifacts.isEmpty &&
        turn.assistantArtifacts.isEmpty;
    final userArtifacts = legacyArtifacts
        ? const <OfficialHistoryArtifact>[]
        : turn.userArtifacts;
    final assistantArtifacts = legacyArtifacts
        ? turn.artifacts
        : turn.assistantArtifacts;
    add(
      (s) => OfficialSeedEvent(
        seq: s,
        type: OfficialHistorySeedContract.message,
        turn: i,
        step: 0,
        role: OfficialHistoryRole.user.wire,
        content: turn.userText,
        sourceId: turn.userMessageId,
        atUtcMs: turn.userAtUtcMs,
        senderId: turn.userSenderId,
        senderName: turn.userSenderName,
        artifacts: userArtifacts,
      ),
    );
    for (final artifact in userArtifacts) {
      add(
        (s) => OfficialSeedEvent(
          seq: s,
          type: OfficialHistorySeedContract.surfaceOp,
          turn: i,
          step: 0,
          op: 'artifact',
          sourceId: turn.userMessageId,
          artifact: artifact,
        ),
      );
    }
    add(
      (s) => OfficialSeedEvent(
        seq: s,
        type: OfficialHistorySeedContract.message,
        turn: i,
        step: 0,
        role: OfficialHistoryRole.assistant.wire,
        content: turn.assistantText,
        sourceId: turn.assistantMessageId,
        atUtcMs: turn.assistantAtUtcMs,
        senderId: turn.assistantSenderId,
        senderName: null,
        artifacts: assistantArtifacts,
      ),
    );
    for (final artifact in assistantArtifacts) {
      add(
        (s) => OfficialSeedEvent(
          seq: s,
          type: OfficialHistorySeedContract.surfaceOp,
          turn: i,
          step: 0,
          op: 'artifact',
          sourceId: turn.assistantMessageId,
          artifact: artifact,
        ),
      );
    }
    add(
      (s) => OfficialSeedEvent(
        seq: s,
        type: OfficialHistorySeedContract.stepEnd,
        turn: i,
        step: 0,
      ),
    );
    add(
      (s) => OfficialSeedEvent(
        seq: s,
        type: OfficialHistorySeedContract.turnEnd,
        turn: i,
      ),
    );
  }
  final seed = OfficialHistorySeed(metadata: metadata, events: events);
  final validation = validateOfficialHistorySeed(seed);
  if (!validation.ok) {
    throw FormatException('invalid_seed: ${validation.error}');
  }
  return seed;
}

/// Validation outcome; [error] is a stable code, never history content.
final class OfficialSeedValidationResult {
  const OfficialSeedValidationResult._({
    required this.ok,
    required this.error,
    required this.eventCount,
    required this.turnCount,
    required this.boundary,
  });

  final bool ok;
  final String? error;
  final int eventCount;
  final int turnCount;
  final int boundary;

  Map<String, Object?> toJson() => <String, Object?>{
    'ok': ok,
    if (error != null) 'error': error,
    'eventCount': eventCount,
    'turnCount': turnCount,
    'boundary': boundary,
  };
}

/// Reference implementation of `validateSessionLog(header, events)` for the
/// public seed shape. It checks structure, continuous sequence numbers,
/// complete turns/messages, paired tool data and artifact surface ops.
OfficialSeedValidationResult validateOfficialHistorySeed(
  OfficialHistorySeed seed,
) {
  OfficialSeedValidationResult fail(String code) =>
      OfficialSeedValidationResult._(
        ok: false,
        error: code,
        eventCount: seed.events.length,
        turnCount: 0,
        boundary: seed.boundary,
      );

  final meta = seed.metadata;
  if (meta.schemaVersion != OfficialHistorySeedContract.schemaVersion ||
      meta.kind != OfficialHistorySeedContract.kind) {
    return fail('unsupported_seed_schema');
  }
  if (meta.headerSystem.isNotEmpty) return fail('non_empty_system_header');
  for (final value in <String>[
    meta.ownerAccountId,
    meta.aiProfileId,
    meta.aiAccountId,
    meta.aiDisplayName,
    meta.conversationId,
    meta.importBatchId,
    meta.bindingDigest,
  ]) {
    if (value.trim().isEmpty) return fail('invalid_metadata');
  }
  if (meta.personaVersion < 1 ||
      meta.authGeneration < 0 ||
      meta.sessionGeneration < 1 ||
      meta.sourceCutoffSeq < 0 ||
      meta.sourceRevision < 0) {
    return fail('invalid_metadata');
  }
  if (seed.boundary != seed.events.length) return fail('boundary_mismatch');
  if (seed.events.length > OfficialHistorySeedContract.maxEvents) {
    return fail('too_many_events');
  }
  if (seed.events.isEmpty) {
    return OfficialSeedValidationResult._(
      ok: true,
      error: null,
      eventCount: 0,
      turnCount: 0,
      boundary: 0,
    );
  }

  var index = 0;
  var turns = 0;
  while (index < seed.events.length) {
    final turnIndex = turns;
    final turnStart = seed.events[index];
    if (turnStart.seq != index ||
        turnStart.type != OfficialHistorySeedContract.turnStart ||
        turnStart.turn != turnIndex ||
        turnStart.step != null) {
      return fail('turn_structure');
    }
    index++;
    if (index >= seed.events.length) return fail('turn_structure');
    final stepStart = seed.events[index];
    if (stepStart.seq != index ||
        stepStart.type != OfficialHistorySeedContract.stepStart ||
        stepStart.turn != turnIndex ||
        stepStart.step != 0) {
      return fail('turn_structure');
    }
    index++;

    var userMessages = 0;
    var assistantMessages = 0;
    String? userSourceId;
    String? assistantSourceId;
    final userArtifacts = <String>[];
    final assistantArtifacts = <String>[];
    final userSurfaceArtifacts = <String>[];
    final assistantSurfaceArtifacts = <String>[];
    final pendingToolCalls = <String>{};
    final seenToolCalls = <String>{};
    var closed = false;
    var stepEnded = false;
    while (index < seed.events.length) {
      final event = seed.events[index];
      if (event.seq != index) return fail('seq_not_continuous');
      if (event.type == OfficialHistorySeedContract.stepEnd) {
        if (stepEnded || event.turn != turnIndex || event.step != 0) {
          return fail('turn_structure');
        }
        if (pendingToolCalls.isNotEmpty) return fail('unpaired_tool_call');
        stepEnded = true;
        index++;
        continue;
      }
      if (event.type == OfficialHistorySeedContract.turnEnd) {
        if (!stepEnded || event.turn != turnIndex || event.step != null) {
          return fail('turn_structure');
        }
        if (userMessages != 1 || assistantMessages != 1) {
          return fail('incomplete_turn');
        }
        if (pendingToolCalls.isNotEmpty) return fail('unpaired_tool_call');
        if (userArtifacts.length != userSurfaceArtifacts.length ||
            !_sameMultiset(userArtifacts, userSurfaceArtifacts) ||
            assistantArtifacts.length != assistantSurfaceArtifacts.length ||
            !_sameMultiset(assistantArtifacts, assistantSurfaceArtifacts)) {
          return fail('artifact_mismatch');
        }
        closed = true;
        index++;
        break;
      }
      if (stepEnded) return fail('turn_structure');
      if (event.turn != turnIndex || event.step != 0) {
        return fail('turn_structure');
      }
      switch (event.type) {
        case OfficialHistorySeedContract.message:
          final role = event.role;
          if (role == OfficialHistoryRole.user.wire) {
            userMessages++;
            if (userMessages > 1) return fail('duplicate_message');
            if (event.sourceId == null ||
                event.content == null ||
                event.content!.trim().isEmpty) {
              return fail('empty_message');
            }
            userSourceId = event.sourceId;
            for (final artifact in event.artifacts) {
              userArtifacts.add(_artifactKey(artifact));
            }
          } else if (role == OfficialHistoryRole.assistant.wire) {
            assistantMessages++;
            if (assistantMessages > 1) return fail('duplicate_message');
            if (event.sourceId == null ||
                event.content == null ||
                event.content!.trim().isEmpty) {
              return fail('empty_message');
            }
            assistantSourceId = event.sourceId;
            for (final artifact in event.artifacts) {
              assistantArtifacts.add(_artifactKey(artifact));
            }
          } else {
            return fail('invalid_message_role');
          }
        case OfficialHistorySeedContract.surfaceOp:
          if (event.op != 'artifact' || event.artifact == null) {
            return fail('artifact_mismatch');
          }
          if (event.sourceId != null &&
              event.sourceId == userSourceId &&
              event.sourceId != assistantSourceId) {
            userSurfaceArtifacts.add(_artifactKey(event.artifact!));
          } else if (event.sourceId != null &&
              event.sourceId == assistantSourceId &&
              assistantMessages == 1) {
            assistantSurfaceArtifacts.add(_artifactKey(event.artifact!));
          } else {
            return fail('artifact_mismatch');
          }
        case OfficialHistorySeedContract.toolCall:
          final id = event.toolCallId;
          if (id == null || event.toolName == null || !seenToolCalls.add(id)) {
            return fail('invalid_tool_pair');
          }
          pendingToolCalls.add(id);
        case OfficialHistorySeedContract.toolResult:
          final id = event.toolCallId;
          if (id == null || !pendingToolCalls.remove(id)) {
            return fail('unpaired_tool_call');
          }
        default:
          return fail('invalid_event_type');
      }
      index++;
    }
    if (!closed) return fail('turn_structure');
    turns++;
  }
  return OfficialSeedValidationResult._(
    ok: true,
    error: null,
    eventCount: seed.events.length,
    turnCount: turns,
    boundary: seed.boundary,
  );
}

String _artifactKey(OfficialHistoryArtifact artifact) =>
    '${artifact.attachmentId}\u0000${artifact.artifactId ?? ''}\u0000${artifact.version ?? ''}\u0000${artifact.accessible}';

bool _sameMultiset(List<String> a, List<String> b) {
  if (a.length != b.length) return false;
  final counts = <String, int>{};
  for (final item in a) {
    counts[item] = (counts[item] ?? 0) + 1;
  }
  for (final item in b) {
    final count = counts[item];
    if (count == null || count == 0) return false;
    counts[item] = count - 1;
  }
  return true;
}

/// Source IDs already present in a seed. Used by the model-request guard to
/// ensure history imported into the DSH log is never injected a second time as
/// a plain prompt segment (G3a dedup key is the same source message ID).
Set<String> officialSeedSourceIds(OfficialHistorySeed seed) => <String>{
  for (final event in seed.events)
    if (event.type == OfficialHistorySeedContract.message &&
        (event.role == OfficialHistoryRole.user.wire ||
            event.role == OfficialHistoryRole.assistant.wire) &&
        event.sourceId != null)
      event.sourceId!,
};

/// Converts a selection to prompt-projector history turns with the same source
/// IDs as the seed. G3b uses this only for the explicit no-double-injection
/// check; seeded history is already in the DSH log and must be filtered out
/// before calling `OfficialRequestProjector.project` (see PR2 integration).
List<ProjectedHistoryTurn> officialHistoryProjectedTurns(
  OfficialHistorySelection selection, {
  required String aiProfileId,
  required String aiAccountId,
  Set<String> excludeSourceIds = const <String>{},
}) => <ProjectedHistoryTurn>[
  for (final turn in selection.turns) ...<ProjectedHistoryTurn>[
    if (!excludeSourceIds.contains(turn.userMessageId))
      ProjectedHistoryTurn(
        sourceId: turn.userMessageId,
        role: OfficialHistoryRole.user.wire,
        content: turn.userText,
        aiProfileId: aiProfileId,
        aiAccountId: aiAccountId,
        atUtc: turn.userAtUtcMs == null
            ? null
            : DateTime.fromMillisecondsSinceEpoch(turn.userAtUtcMs!, isUtc: true),
      ),
    if (!excludeSourceIds.contains(turn.assistantMessageId))
      ProjectedHistoryTurn(
        sourceId: turn.assistantMessageId,
        role: OfficialHistoryRole.assistant.wire,
        content: turn.assistantText,
        aiProfileId: aiProfileId,
        aiAccountId: aiAccountId,
        atUtc: turn.assistantAtUtcMs == null
            ? null
            : DateTime.fromMillisecondsSinceEpoch(
                turn.assistantAtUtcMs!,
                isUtc: true,
              ),
      ),
  ],
];
