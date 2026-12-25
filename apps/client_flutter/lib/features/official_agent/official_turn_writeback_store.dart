/// R3/G4b durable, account-scoped write-back ledger.
///
/// Stored in the phone-local encrypted [ClientPersistence] section
/// `officialAgentTurnWriteback` (Android: Keystore vault), keyed by the same
/// logical key as the G3b session journal/mapping (`owner + aiProfile +
/// conversation`). It never stores persona text; it keeps:
///
///  * committed write-back receipts (`operationKey -> receipt`);
///  * the current artifact version per `artifactId` (for baseVersion checks);
///  * the durable outbox of not-yet-confirmed operations (turn JSON + source
///    info + state pending/unknown + attempts/backoff + last error code);
///  * consumed one-time preview approvals (single-use across restarts);
///  * acknowledged turn keys and pending driver acknowledgements;
///  * pending mapping/source-map updates for committed bound turns, so a crash
///    between the ledger and the G3b mapping checkpoint is reconciled.
///
/// Writes are single-checkpoint: one section write replaces the whole
/// document. The store fails closed on a wrong/higher schema version, a
/// malformed section or any malformed record; unknown additive JSON fields are
/// ignored. A failed write leaves memory unchanged.
library;

import 'dart:convert';

import 'package:jingyu_client_kit/jingyu_client_kit.dart'
    show ClientPersistence, writeClientSection;
import 'package:jingyu_core/official_session.dart';

import 'official_runtime_mode.dart';
import 'official_session_mapping.dart' show officialSessionLogicalKey;

/// Section name used inside the account-scoped encrypted persistence.
const String officialTurnWritebackSection = 'officialAgentTurnWriteback';

/// Current schema version of the write-back ledger section.
const int officialTurnWritebackSchemaVersion = 1;

/// Outbox state of one unconfirmed operation.
enum OfficialTurnOutboxState {
  pending('pending'),
  unknown('unknown');

  const OfficialTurnOutboxState(this.wire);
  final String wire;

  static OfficialTurnOutboxState parse(Object? value) {
    for (final state in values) {
      if (state.wire == value) return state;
    }
    throw const FormatException('invalid_field: outbox.state');
  }
}

Never _bad(String key) => throw FormatException('invalid_field: $key');

String _text(Object? value, String key) {
  if (value is! String || value.trim().isEmpty) _bad(key);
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

List<Object?> _list(Object? value, String key) {
  if (value is! List) _bad(key);
  return value;
}

Map<String, Object?> _requestToJson(OfficialWritebackRequest request) =>
    <String, Object?>{
      'ownerAccountId': request.ownerAccountId,
      'aiProfileId': request.aiProfileId,
      'aiAccountId': request.aiAccountId,
      'target': request.target.wire,
      if (request.targetId != null) 'targetId': request.targetId,
      'wire': request.toWireJson(),
    };

OfficialWritebackRequest _requestFromJson(Object? raw, String key) {
  final json = _map(raw, key);
  final ownerAccountId = _text(json['ownerAccountId'], '$key.ownerAccountId');
  final aiProfileId = _text(json['aiProfileId'], '$key.aiProfileId');
  final aiAccountId = _text(json['aiAccountId'], '$key.aiAccountId');
  final target = OfficialWritebackTarget.parse(json['target']);
  final targetId = json['targetId'] == null
      ? null
      : _text(json['targetId'], '$key.targetId');
  final wire = _map(json['wire'], '$key.wire');
  return OfficialWritebackRequest.fromWireJson(
    wire,
    ownerAccountId: ownerAccountId,
    aiProfileId: aiProfileId,
    aiAccountId: aiAccountId,
    target: target,
    targetId: targetId,
  );
}

/// One unconfirmed operation in the durable outbox.
///
/// Every entry carries the whole turn request (a retry needs the same content
/// and the same stable operation keys) plus the resolved DSH boundary used for
/// the mapping checkpoint after success.
final class OfficialTurnOutboxEntry {
  const OfficialTurnOutboxEntry({
    required this.operationKey,
    required this.turnKey,
    required this.part,
    required this.digest,
    required this.request,
    required this.boundary,
    required this.state,
    required this.attempts,
    this.nextAttemptAtMs,
    this.lastErrorCode,
    this.approvalId,
    required this.createdAtMs,
  });

  final String operationKey;
  final String turnKey;
  final OfficialWritebackPart part;
  final String digest;
  final OfficialWritebackRequest request;

  /// Resolved DSH boundary after the turn (>= 0).
  final int boundary;
  final OfficialTurnOutboxState state;
  final int attempts;
  final int? nextAttemptAtMs;
  final String? lastErrorCode;

  /// Consumed preview approval that authorized an explicit share delivery
  /// (only for `privateShare` / `group` / `external`); used when a share is
  /// retried after a crash.
  final String? approvalId;
  final int createdAtMs;

  OfficialTurnOutboxEntry copyWith({
    OfficialTurnOutboxState? state,
    int? attempts,
    int? nextAttemptAtMs,
    bool clearNextAttempt = false,
    String? lastErrorCode,
    bool clearError = false,
    String? approvalId,
    int? boundary,
  }) => OfficialTurnOutboxEntry(
    operationKey: operationKey,
    turnKey: turnKey,
    part: part,
    digest: digest,
    request: request,
    boundary: boundary ?? this.boundary,
    state: state ?? this.state,
    attempts: attempts ?? this.attempts,
    nextAttemptAtMs: clearNextAttempt
        ? null
        : (nextAttemptAtMs ?? this.nextAttemptAtMs),
    lastErrorCode: clearError ? null : (lastErrorCode ?? this.lastErrorCode),
    approvalId: approvalId ?? this.approvalId,
    createdAtMs: createdAtMs,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'operationKey': operationKey,
    'turnKey': turnKey,
    'part': part.wire,
    'digest': digest,
    'request': _requestToJson(request),
    'boundary': boundary,
    'state': state.wire,
    'attempts': attempts,
    if (nextAttemptAtMs != null) 'nextAttemptAtMs': nextAttemptAtMs,
    if (lastErrorCode != null) 'lastErrorCode': lastErrorCode,
    if (approvalId != null) 'approvalId': approvalId,
    'createdAtMs': createdAtMs,
  };

  factory OfficialTurnOutboxEntry.fromJson(Object? raw) {
    final json = _map(raw, 'outboxEntry');
    final request = _requestFromJson(json['request'], 'outboxEntry.request');
    final entry = OfficialTurnOutboxEntry(
      operationKey: _text(json['operationKey'], 'outboxEntry.operationKey'),
      turnKey: _text(json['turnKey'], 'outboxEntry.turnKey'),
      part: OfficialWritebackPart.parse(json['part']),
      digest: _text(json['digest'], 'outboxEntry.digest'),
      request: request,
      boundary: _int(json['boundary'], 'outboxEntry.boundary'),
      state: OfficialTurnOutboxState.parse(json['state']),
      attempts: _int(json['attempts'], 'outboxEntry.attempts'),
      nextAttemptAtMs: _optInt(
        json['nextAttemptAtMs'],
        'outboxEntry.nextAttemptAtMs',
      ),
      lastErrorCode: json['lastErrorCode'] == null
          ? null
          : _text(json['lastErrorCode'], 'outboxEntry.lastErrorCode'),
      approvalId: json['approvalId'] == null
          ? null
          : _text(json['approvalId'], 'outboxEntry.approvalId'),
      createdAtMs: _int(json['createdAtMs'], 'outboxEntry.createdAtMs'),
    );
    if (entry.turnKey != request.turn.turnKey) _bad('outboxEntry.turnKey');
    return entry;
  }
}

/// A committed bound turn whose G3b mapping/source-map checkpoint still has to
/// be applied (crash recovery). It is removed once the mapping carries the
/// turn's source records and boundary, or when the mapping was fenced/rebuilt
/// under a different session/generation (the new generation re-imports the
/// host history itself).
final class OfficialTurnMappingUpdate {
  const OfficialTurnMappingUpdate({
    required this.turnKey,
    required this.request,
    required this.boundary,
    required this.operationKeys,
    required this.createdAtMs,
  });

  final String turnKey;
  final OfficialWritebackRequest request;
  final int boundary;
  final List<String> operationKeys;
  final int createdAtMs;

  Map<String, Object?> toJson() => <String, Object?>{
    'turnKey': turnKey,
    'request': _requestToJson(request),
    'boundary': boundary,
    'operationKeys': <Object?>[for (final key in operationKeys) key],
    'createdAtMs': createdAtMs,
  };

  factory OfficialTurnMappingUpdate.fromJson(Object? raw) {
    final json = _map(raw, 'mappingUpdate');
    final request = _requestFromJson(
      json['request'],
      'mappingUpdate.request',
    );
    final update = OfficialTurnMappingUpdate(
      turnKey: _text(json['turnKey'], 'mappingUpdate.turnKey'),
      request: request,
      boundary: _int(json['boundary'], 'mappingUpdate.boundary'),
      operationKeys: List<String>.unmodifiable(<String>[
        for (final item in _list(
          json['operationKeys'],
          'mappingUpdate.operationKeys',
        ))
          _text(item, 'mappingUpdate.operationKeys'),
      ]),
      createdAtMs: _int(json['createdAtMs'], 'mappingUpdate.createdAtMs'),
    );
    if (update.turnKey != request.turn.turnKey) _bad('mappingUpdate.turnKey');
    return update;
  }
}

/// A driver acknowledgement still owed for a committed bound turn.
final class OfficialTurnAckTicket {
  const OfficialTurnAckTicket({
    required this.turnKey,
    required this.ownerAccountId,
    required this.sessionId,
    required this.authGeneration,
    required this.sessionGeneration,
  });

  final String turnKey;
  final String ownerAccountId;
  final String sessionId;
  final int authGeneration;
  final int sessionGeneration;

  Map<String, Object?> toJson() => <String, Object?>{
    'turnKey': turnKey,
    'ownerAccountId': ownerAccountId,
    'sessionId': sessionId,
    'authGeneration': authGeneration,
    'sessionGeneration': sessionGeneration,
  };

  factory OfficialTurnAckTicket.fromJson(Object? raw) {
    final json = _map(raw, 'ackTicket');
    return OfficialTurnAckTicket(
      turnKey: _text(json['turnKey'], 'ackTicket.turnKey'),
      ownerAccountId: _text(
        json['ownerAccountId'],
        'ackTicket.ownerAccountId',
      ),
      sessionId: _text(json['sessionId'], 'ackTicket.sessionId'),
      authGeneration: _int(
        json['authGeneration'],
        'ackTicket.authGeneration',
      ),
      sessionGeneration: _int(
        json['sessionGeneration'],
        'ackTicket.sessionGeneration',
        min: 1,
      ),
    );
  }
}

/// Complete durable ledger of one logical mapping (`owner`, `aiProfile`,
/// `conversation`).
final class OfficialTurnWritebackLedger {
  OfficialTurnWritebackLedger({
    required this.ownerAccountId,
    required this.aiProfileId,
    required this.aiAccountId,
    required this.conversationId,
    Map<String, OfficialWritebackReceipt> receipts =
        const <String, OfficialWritebackReceipt>{},
    Map<String, int> artifactVersions = const <String, int>{},
    Map<String, OfficialTurnOutboxEntry> outbox =
        const <String, OfficialTurnOutboxEntry>{},
    Map<String, OfficialPreviewApproval> consumedApprovals =
        const <String, OfficialPreviewApproval>{},
    Set<String> ackedTurnKeys = const <String>{},
    Map<String, OfficialTurnAckTicket> pendingAcks =
        const <String, OfficialTurnAckTicket>{},
    Map<String, OfficialTurnMappingUpdate> mappingUpdates =
        const <String, OfficialTurnMappingUpdate>{},
    this.updatedAtMs = 0,
  }) : receipts = Map<String, OfficialWritebackReceipt>.unmodifiable(receipts),
       artifactVersions = Map<String, int>.unmodifiable(artifactVersions),
       outbox = Map<String, OfficialTurnOutboxEntry>.unmodifiable(outbox),
       consumedApprovals =
           Map<String, OfficialPreviewApproval>.unmodifiable(consumedApprovals),
       ackedTurnKeys = Set<String>.unmodifiable(ackedTurnKeys),
       pendingAcks = Map<String, OfficialTurnAckTicket>.unmodifiable(pendingAcks),
       mappingUpdates =
           Map<String, OfficialTurnMappingUpdate>.unmodifiable(mappingUpdates);

  final String ownerAccountId;
  final String aiProfileId;
  final String aiAccountId;
  final String conversationId;
  final Map<String, OfficialWritebackReceipt> receipts;
  final Map<String, int> artifactVersions;
  final Map<String, OfficialTurnOutboxEntry> outbox;
  final Map<String, OfficialPreviewApproval> consumedApprovals;
  final Set<String> ackedTurnKeys;
  final Map<String, OfficialTurnAckTicket> pendingAcks;
  final Map<String, OfficialTurnMappingUpdate> mappingUpdates;
  final int updatedAtMs;

  String get logicalKey =>
      officialSessionLogicalKey(ownerAccountId, aiProfileId, conversationId);

  bool get isEmpty =>
      receipts.isEmpty &&
      artifactVersions.isEmpty &&
      outbox.isEmpty &&
      consumedApprovals.isEmpty &&
      ackedTurnKeys.isEmpty &&
      pendingAcks.isEmpty &&
      mappingUpdates.isEmpty;

  /// Empty ledger for a logical identity.
  factory OfficialTurnWritebackLedger.empty({
    required String ownerAccountId,
    required String aiProfileId,
    required String aiAccountId,
    required String conversationId,
  }) => OfficialTurnWritebackLedger(
    ownerAccountId: ownerAccountId,
    aiProfileId: aiProfileId,
    aiAccountId: aiAccountId,
    conversationId: conversationId,
  );

  OfficialTurnWritebackLedger copyWith({
    Map<String, OfficialWritebackReceipt>? receipts,
    Map<String, int>? artifactVersions,
    Map<String, OfficialTurnOutboxEntry>? outbox,
    Map<String, OfficialPreviewApproval>? consumedApprovals,
    Set<String>? ackedTurnKeys,
    Map<String, OfficialTurnAckTicket>? pendingAcks,
    Map<String, OfficialTurnMappingUpdate>? mappingUpdates,
    int? updatedAtMs,
  }) => OfficialTurnWritebackLedger(
    ownerAccountId: ownerAccountId,
    aiProfileId: aiProfileId,
    aiAccountId: aiAccountId,
    conversationId: conversationId,
    receipts: receipts ?? this.receipts,
    artifactVersions: artifactVersions ?? this.artifactVersions,
    outbox: outbox ?? this.outbox,
    consumedApprovals: consumedApprovals ?? this.consumedApprovals,
    ackedTurnKeys: ackedTurnKeys ?? this.ackedTurnKeys,
    pendingAcks: pendingAcks ?? this.pendingAcks,
    mappingUpdates: mappingUpdates ?? this.mappingUpdates,
    updatedAtMs: updatedAtMs ?? this.updatedAtMs,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'ownerAccountId': ownerAccountId,
    'aiProfileId': aiProfileId,
    'aiAccountId': aiAccountId,
    'conversationId': conversationId,
    'receipts': <String, Object?>{
      for (final entry in receipts.entries) entry.key: entry.value.toJson(),
    },
    'artifactVersions': <String, Object?>{
      for (final entry in artifactVersions.entries) entry.key: entry.value,
    },
    'outbox': <String, Object?>{
      for (final entry in outbox.entries) entry.key: entry.value.toJson(),
    },
    'consumedApprovals': <String, Object?>{
      for (final entry in consumedApprovals.entries)
        entry.key: entry.value.toJson(),
    },
    'ackedTurnKeys': <Object?>[
      for (final key in ackedTurnKeys.toList()..sort()) key,
    ],
    'pendingAcks': <String, Object?>{
      for (final entry in pendingAcks.entries) entry.key: entry.value.toJson(),
    },
    'mappingUpdates': <String, Object?>{
      for (final entry in mappingUpdates.entries)
        entry.key: entry.value.toJson(),
    },
    'updatedAtMs': updatedAtMs,
  };

  factory OfficialTurnWritebackLedger.fromJson(Object? raw) {
    final json = _map(raw, 'ledger');
    final ownerAccountId = _text(json['ownerAccountId'], 'ledger.owner');
    final aiProfileId = _text(json['aiProfileId'], 'ledger.aiProfile');
    final aiAccountId = _text(json['aiAccountId'], 'ledger.aiAccount');
    final conversationId = _text(json['conversationId'], 'ledger.conversation');

    final receipts = <String, OfficialWritebackReceipt>{};
    final rawReceipts = _map(json['receipts'], 'ledger.receipts');
    for (final entry in rawReceipts.entries) {
      final receipt = OfficialWritebackReceipt.fromJson(entry.value);
      if (receipt.operationKey != entry.key) _bad('ledger.receiptKey');
      if (receipt.conversationId != conversationId) {
        _bad('ledger.receiptConversation');
      }
      receipts[entry.key] = receipt;
    }

    final artifactVersions = <String, int>{};
    for (final entry in _map(
      json['artifactVersions'],
      'ledger.artifactVersions',
    ).entries) {
      if (entry.key.trim().isEmpty) _bad('ledger.artifactVersions');
      artifactVersions[entry.key] = _int(
        entry.value,
        'ledger.artifactVersions',
        min: 1,
      );
    }

    OfficialWritebackRequest checkIdentity(OfficialWritebackRequest request) {
      if (request.ownerAccountId != ownerAccountId ||
          request.aiProfileId != aiProfileId ||
          request.aiAccountId != aiAccountId ||
          request.conversationId != conversationId) {
        _bad('ledger.identity');
      }
      return request;
    }

    final outbox = <String, OfficialTurnOutboxEntry>{};
    for (final entry in _map(json['outbox'], 'ledger.outbox').entries) {
      final item = OfficialTurnOutboxEntry.fromJson(entry.value);
      if (item.operationKey != entry.key) _bad('ledger.outboxKey');
      checkIdentity(item.request);
      outbox[entry.key] = item;
    }

    final consumedApprovals = <String, OfficialPreviewApproval>{};
    for (final entry in _map(
      json['consumedApprovals'],
      'ledger.consumedApprovals',
    ).entries) {
      final approval = OfficialPreviewApproval.fromJson(entry.value);
      if (approval.approvalId != entry.key) _bad('ledger.approvalKey');
      if (approval.requestedBy != ownerAccountId) {
        _bad('ledger.approvalOwner');
      }
      if (approval.usedAtMs == null || approval.decision != 'once') {
        _bad('ledger.approvalState');
      }
      final target = OfficialWritebackTarget.parse(approval.target);
      if (!target.requiresPreview) _bad('ledger.approvalTarget');
      consumedApprovals[entry.key] = approval;
    }

    final ackedTurnKeys = <String>{};
    for (final item in _list(json['ackedTurnKeys'], 'ledger.ackedTurnKeys')) {
      ackedTurnKeys.add(_text(item, 'ledger.ackedTurnKeys'));
    }

    final pendingAcks = <String, OfficialTurnAckTicket>{};
    for (final entry in _map(json['pendingAcks'], 'ledger.pendingAcks').entries) {
      final ticket = OfficialTurnAckTicket.fromJson(entry.value);
      if (ticket.turnKey != entry.key) _bad('ledger.ackKey');
      if (ticket.ownerAccountId != ownerAccountId) _bad('ledger.ackOwner');
      pendingAcks[entry.key] = ticket;
    }

    final mappingUpdates = <String, OfficialTurnMappingUpdate>{};
    for (final entry in _map(
      json['mappingUpdates'],
      'ledger.mappingUpdates',
    ).entries) {
      final update = OfficialTurnMappingUpdate.fromJson(entry.value);
      if (update.turnKey != entry.key) _bad('ledger.mappingUpdateKey');
      checkIdentity(update.request);
      mappingUpdates[entry.key] = update;
    }

    // A turn cannot be both acked and still waiting for its driver ack.
    for (final key in pendingAcks.keys) {
      if (ackedTurnKeys.contains(key)) _bad('ledger.ackState');
    }

    return OfficialTurnWritebackLedger(
      ownerAccountId: ownerAccountId,
      aiProfileId: aiProfileId,
      aiAccountId: aiAccountId,
      conversationId: conversationId,
      receipts: receipts,
      artifactVersions: artifactVersions,
      outbox: outbox,
      consumedApprovals: consumedApprovals,
      ackedTurnKeys: ackedTurnKeys,
      pendingAcks: pendingAcks,
      mappingUpdates: mappingUpdates,
      updatedAtMs: _int(json['updatedAtMs'], 'ledger.updatedAtMs'),
    );
  }
}

/// Persistence seam for the write-back ledger section.
abstract interface class OfficialTurnWritebackPersistence {
  Future<Map<String, Object?>?> read();
  Future<void> write(Map<String, Object?> data);
}

Map<String, Object?> _cloneSection(Map<String, Object?> data) =>
    (jsonDecode(jsonEncode(data)) as Map).cast<String, Object?>();

/// Durable test/offline double.
final class InMemoryOfficialTurnWritebackPersistence
    implements OfficialTurnWritebackPersistence {
  InMemoryOfficialTurnWritebackPersistence([Map<String, Object?>? initial])
    : _data = initial == null ? null : _cloneSection(initial);

  Map<String, Object?>? _data;
  int writeAttempts = 0;

  @override
  Future<Map<String, Object?>?> read() async =>
      _data == null ? null : _cloneSection(_data!);

  @override
  Future<void> write(Map<String, Object?> data) async {
    writeAttempts++;
    _data = _cloneSection(data);
  }
}

/// Stores the write-back ledger in the existing account-scoped encrypted
/// [ClientPersistence] (Android: Keystore vault).
final class ClientPersistenceOfficialTurnWritebackPersistence
    implements OfficialTurnWritebackPersistence {
  ClientPersistenceOfficialTurnWritebackPersistence(
    this._persistence, {
    this.section = officialTurnWritebackSection,
  });

  static const String defaultSection = officialTurnWritebackSection;

  final ClientPersistence _persistence;
  final String section;

  @override
  Future<Map<String, Object?>?> read() async {
    final snapshot = await _persistence.read();
    final raw = snapshot?[section];
    if (raw == null) return null;
    if (raw is! Map) _bad('turnWritebackSection');
    final out = <String, Object?>{};
    for (final entry in raw.entries) {
      if (entry.key is! String) _bad('turnWritebackSection');
      out[entry.key as String] = entry.value;
    }
    return out;
  }

  @override
  Future<void> write(Map<String, Object?> data) =>
      writeClientSection(_persistence, section, data);
}

/// R3/G7: a ledger mutation was attempted in local-only mode. Nothing is
/// written (the store's memory and persistence stay unchanged); reads are
/// still allowed. The coordinator short-circuits before calling the store, so
/// this is a defence-in-depth refusal for any direct writer.
final class OfficialTurnWritebackLocalOnlyException implements Exception {
  const OfficialTurnWritebackLocalOnlyException();

  String get code => 'local_only';

  @override
  String toString() => 'OfficialTurnWritebackLocalOnlyException(local_only)';
}

/// Account-scoped durable write-back ledger store.
final class OfficialTurnWritebackStore {
  OfficialTurnWritebackStore._(
    this._persistence,
    this._ledgers,
    this._isLocalOnly,
  );

  static const int schemaVersion = officialTurnWritebackSchemaVersion;

  /// Loads and validates the section. A missing section is an empty store; a
  /// malformed section, a wrong/missing/higher schema version or an invalid
  /// ledger/record throws [FormatException] so the caller fails closed.
  ///
  /// R3/G7: [isLocalOnly] (null/false = host-bound, unchanged) makes every
  /// mutation refuse with [OfficialTurnWritebackLocalOnlyException] while
  /// existing ledgers remain readable. No host request is involved either way.
  static Future<OfficialTurnWritebackStore> load(
    OfficialTurnWritebackPersistence persistence, {
    bool Function()? isLocalOnly,
  }) async {
    final raw = await persistence.read();
    if (raw == null) {
      return OfficialTurnWritebackStore._(
        persistence,
        <String, OfficialTurnWritebackLedger>{},
        isLocalOnly,
      );
    }
    final json = _map(raw, 'turnWriteback');
    final version = json['schemaVersion'];
    if (version is! int || version != schemaVersion) {
      throw const FormatException('unsupported_turn_writeback_schema');
    }
    final ledgers = <String, OfficialTurnWritebackLedger>{};
    for (final entry in _map(json['ledgers'], 'ledgers').entries) {
      final ledger = OfficialTurnWritebackLedger.fromJson(entry.value);
      if (ledger.logicalKey != entry.key) _bad('ledgerKey');
      ledgers[entry.key] = ledger;
    }
    return OfficialTurnWritebackStore._(persistence, ledgers, isLocalOnly);
  }

  final OfficialTurnWritebackPersistence _persistence;
  final Map<String, OfficialTurnWritebackLedger> _ledgers;
  final bool Function()? _isLocalOnly;

  /// Whether mutations are currently refused (local-only mode).
  bool get isLocalOnly => officialIsLocalOnly(_isLocalOnly);

  void _ensureWritable() {
    if (officialIsLocalOnly(_isLocalOnly)) {
      throw const OfficialTurnWritebackLocalOnlyException();
    }
  }

  /// Every ledger row (one per logical mapping that has state).
  List<OfficialTurnWritebackLedger> get ledgers =>
      List<OfficialTurnWritebackLedger>.unmodifiable(_ledgers.values);

  OfficialTurnWritebackLedger? ledgerFor(String logicalKey) =>
      _ledgers[logicalKey];

  Map<String, OfficialWritebackReceipt> receiptsFor(String logicalKey) =>
      Map<String, OfficialWritebackReceipt>.unmodifiable(
        _ledgers[logicalKey]?.receipts ??
            const <String, OfficialWritebackReceipt>{},
      );

  Map<String, int> artifactVersionsFor(String logicalKey) =>
      Map<String, int>.unmodifiable(
        _ledgers[logicalKey]?.artifactVersions ?? const <String, int>{},
      );

  OfficialTurnWritebackLedger ledgerOrEmpty({
    required String ownerAccountId,
    required String aiProfileId,
    required String aiAccountId,
    required String conversationId,
  }) {
    final key = officialSessionLogicalKey(
      ownerAccountId,
      aiProfileId,
      conversationId,
    );
    return _ledgers[key] ??
        OfficialTurnWritebackLedger.empty(
          ownerAccountId: ownerAccountId,
          aiProfileId: aiProfileId,
          aiAccountId: aiAccountId,
          conversationId: conversationId,
        );
  }

  Map<String, Object?> _document(
    Map<String, OfficialTurnWritebackLedger> ledgers,
  ) => <String, Object?>{
    'schemaVersion': schemaVersion,
    'ledgers': <String, Object?>{
      for (final entry in ledgers.entries) entry.key: entry.value.toJson(),
    },
  };

  /// R3/G7 PR1: clears writeback state on logout / revoke / delete.
  ///
  /// Removes outbox/ledger rows in ONE checkpoint write. With no argument the
  /// whole store is cleared (the caller is already handling an identity
  /// invalidation, so there is no host-bound delivery left to perform). With
  /// [ownerAccountId] only that owner's rows are dropped; with [aiProfileId]
  /// too, only that AI's rows are dropped.
  ///
  /// Idempotent (an already-empty selection makes no write) and always allowed
  /// in local-only mode: clearing is a revocation, not a host writeback.
  Future<int> clear({
    String? ownerAccountId,
    String? aiProfileId,
  }) async {
    final next = <String, OfficialTurnWritebackLedger>{
      for (final entry in _ledgers.entries)
        if (!_matchesWritebackScope(
          entry.value,
          ownerAccountId,
          aiProfileId,
        ))
          entry.key: entry.value,
    };
    final removed = _ledgers.length - next.length;
    if (removed == 0) return 0;
    await _persistence.write(_document(next));
    _ledgers
      ..clear()
      ..addAll(next);
    return removed;
  }

  static bool _matchesWritebackScope(
    OfficialTurnWritebackLedger ledger,
    String? ownerAccountId,
    String? aiProfileId,
  ) {
    if (ownerAccountId == null) return true;
    if (ledger.ownerAccountId != ownerAccountId) return false;
    return aiProfileId == null || ledger.aiProfileId == aiProfileId;
  }

  /// Persists exactly one ledger in one section checkpoint; memory changes
  /// only after the write succeeded.
  Future<OfficialTurnWritebackLedger> save(
    OfficialTurnWritebackLedger ledger,
  ) async {
    _ensureWritable();
    final key = ledger.logicalKey;
    final next = <String, OfficialTurnWritebackLedger>{
      ..._ledgers,
      key: ledger,
    };
    await _persistence.write(_document(next));
    _ledgers[key] = ledger;
    return ledger;
  }

  /// Adds/replaces pending outbox entries and persists once.
  Future<OfficialTurnWritebackLedger> addPending(
    OfficialTurnWritebackLedger ledger,
    Iterable<OfficialTurnOutboxEntry> entries, {
    int? nowMs,
  }) {
    _ensureWritable();
    final outbox = <String, OfficialTurnOutboxEntry>{...ledger.outbox};
    for (final entry in entries) {
      final request = entry.request;
      if (request.ownerAccountId != ledger.ownerAccountId ||
          request.aiProfileId != ledger.aiProfileId ||
          request.aiAccountId != ledger.aiAccountId ||
          request.conversationId != ledger.conversationId ||
          request.turn.turnKey != entry.turnKey) {
        throw const FormatException('invalid_field: outboxEntry.identity');
      }
      outbox[entry.operationKey] = entry;
    }
    return save(
      ledger.copyWith(
        outbox: outbox,
        updatedAtMs: nowMs ?? ledger.updatedAtMs,
      ),
    );
  }

  /// Records committed receipts and (optionally) advances artifact versions.
  Future<OfficialTurnWritebackLedger> recordReceipts(
    OfficialTurnWritebackLedger ledger,
    Iterable<OfficialWritebackReceipt> receipts, {
    Map<String, int>? artifactVersions,
    int? nowMs,
  }) {
    _ensureWritable();
    final nextReceipts = <String, OfficialWritebackReceipt>{
      ...ledger.receipts,
    };
    for (final receipt in receipts) {
      nextReceipts[receipt.operationKey] = receipt;
    }
    final nextVersions = <String, int>{...ledger.artifactVersions};
    if (artifactVersions != null) {
      for (final entry in artifactVersions.entries) {
        final current = nextVersions[entry.key];
        if (current == null || entry.value > current) {
          nextVersions[entry.key] = entry.value;
        }
      }
    }
    return save(
      ledger.copyWith(
        receipts: nextReceipts,
        artifactVersions: nextVersions,
        updatedAtMs: nowMs ?? ledger.updatedAtMs,
      ),
    );
  }

  /// Records one failed attempt for [operationKeys].
  ///
  /// With [remove] the entries are dropped (permanent/stale/revoked failures
  /// stop automatic retries); otherwise they stay in the outbox in [state] with
  /// the new attempt count, backoff and last error code.
  Future<OfficialTurnWritebackLedger> recordFailure(
    OfficialTurnWritebackLedger ledger,
    Iterable<String> operationKeys, {
    required OfficialTurnOutboxState state,
    required int attempts,
    int? nextAttemptAtMs,
    String? lastErrorCode,
    bool remove = false,
    int? nowMs,
  }) {
    _ensureWritable();
    final outbox = <String, OfficialTurnOutboxEntry>{...ledger.outbox};
    for (final key in operationKeys) {
      final existing = outbox[key];
      if (existing == null) continue;
      if (remove) {
        outbox.remove(key);
        continue;
      }
      outbox[key] = existing.copyWith(
        state: state,
        attempts: attempts,
        nextAttemptAtMs: nextAttemptAtMs,
        clearNextAttempt: nextAttemptAtMs == null,
        lastErrorCode: lastErrorCode,
        clearError: lastErrorCode == null,
      );
    }
    return save(
      ledger.copyWith(
        outbox: outbox,
        updatedAtMs: nowMs ?? ledger.updatedAtMs,
      ),
    );
  }

  /// Marks [turnKey] acknowledged by the driver and clears any pending ticket.
  Future<OfficialTurnWritebackLedger> ackTurn(
    OfficialTurnWritebackLedger ledger,
    String turnKey, {
    int? nowMs,
  }) {
    _ensureWritable();
    final pendingAcks = <String, OfficialTurnAckTicket>{...ledger.pendingAcks}
      ..remove(turnKey);
    return save(
      ledger.copyWith(
        ackedTurnKeys: <String>{...ledger.ackedTurnKeys, turnKey},
        pendingAcks: pendingAcks,
        updatedAtMs: nowMs ?? ledger.updatedAtMs,
      ),
    );
  }
}
