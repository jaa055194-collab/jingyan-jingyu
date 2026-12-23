/// O4 isolated event-normalization and per-source replay prototype.
///
/// The adapters are synthetic and every normalized event keeps
/// [OrganismEvent.dependenciesVerified] false. This module does not implement a
/// cross-domain total order, O5/O7 reducers, M2 caches, or HomeSync caches.
library;

typedef OrganismInstance = ({String ownerId, String aiProfileId});

enum MessageOriginClass {
  human,
  ruleGreeting,
  modelProactive,
  scheduled,
  groupAi,
  agent,
  ownerAiReply,
  revision,
  unknown,
}

enum MessageOperationClass { append, edit, recall, delete, unknown }

enum EventAudience { instancePrivate, group, visitor }

enum InvalidationKind { none, recall, delete, revoke, supersede }

enum EventChannel { lifeGoal, proactive, delivery, render, audit }

enum ReplayOutcome {
  applied,
  duplicate,
  conflict,
  filtered,
  invalidated,
  stale,
  needsSnapshot,
  reset,
  correctionOnly,
}

enum ReceiptOutcome { delivered, failed, modelOutput }

enum OperationPhase { active, cancelled, replaced, completed }

enum ViewerRole { owner, group, visitor }

enum DeliveryState { none, sentPending }

typedef ReceiptRef = ({
  String goalId,
  String operationId,
  String receiptId,
  ReceiptOutcome outcome,
  int? authEpoch,
  int? execGen,
  int? intentRev,
});

/// Candidate O1 envelope. Missing provenance and versions remain nullable and
/// are listed in [unknownFields]; callers must not fill them by inference.
final class OrganismEvent {
  const OrganismEvent({
    required this.eventId,
    required this.kind,
    required this.digest,
    this.source,
    this.instance,
    this.sourceId,
    this.sourceRevision,
    this.seq,
    this.epoch,
    this.occurredAt,
    this.recordedAt,
    this.causeId,
    this.audience,
    this.audienceRefs = const {},
    this.invalidation = InvalidationKind.none,
    this.dedupeRefs = const {},
    this.origin = MessageOriginClass.unknown,
    this.operation = MessageOperationClass.unknown,
    this.channels = const {EventChannel.audit},
    this.unknownFields = const {},
    this.adapterLimitations = const {},
    this.dependenciesVerified = false,
    this.occupantId,
    this.deliveryState = DeliveryState.none,
    this.receipt,
  });

  final String eventId;
  final String kind;
  final String? source;
  final OrganismInstance? instance;
  final String? sourceId;
  final int? sourceRevision;
  final int? seq;
  final int? epoch;
  final DateTime? occurredAt;
  final DateTime? recordedAt;
  final String? causeId;
  final EventAudience? audience;
  final Set<String> audienceRefs;
  final InvalidationKind invalidation;
  final Map<String, String> dedupeRefs;
  final String digest;
  final MessageOriginClass origin;
  final MessageOperationClass operation;
  final Set<EventChannel> channels;
  final Set<String> unknownFields;
  final Set<String> adapterLimitations;
  final bool dependenciesVerified;
  final String? occupantId;
  final DeliveryState deliveryState;
  final ReceiptRef? receipt;
}

typedef ViewerContext = ({
  OrganismInstance instance,
  ViewerRole role,
  Set<String> refs,
});

/// Read-only authority snapshot supplied by a consumer. O4 uses it only to
/// classify a receipt as current or correction-only; it stores no goal state.
typedef OperationContext = ({
  OrganismInstance instance,
  String goalId,
  String operationId,
  int authEpoch,
  int execGen,
  int intentRev,
  OperationPhase phase,
});

typedef SourceSnapshot = ({
  String source,
  int epoch,
  int lastSeq,
  bool evictedHistory,
});

typedef SourceCursor = ({
  int epoch,
  int lastSeq,
  bool historyComplete,
  int retained,
});

typedef ReplayResult = ({
  ReplayOutcome outcome,
  List<OrganismEvent> applied,
  bool historyComplete,
});

/// Assertion-only consumer. `modelCalls` counts synthetic proactive handoffs;
/// O4 never invokes a real model. `sendAttempts` counts explicit send events
/// only; acceptance events never create one.
final class SpyConsumer {
  final events = <OrganismEvent>[];
  final corrections = <OrganismEvent>[];

  List<OrganismEvent> _by(EventChannel channel) => [
    for (final event in events)
      if (event.channels.contains(channel)) event,
  ];
  List<OrganismEvent> get lifeGoalEvents => _by(EventChannel.lifeGoal);
  List<OrganismEvent> get proactiveEvents => _by(EventChannel.proactive);
  List<OrganismEvent> get deliveryEvents => _by(EventChannel.delivery);
  List<OrganismEvent> get renderEvents => _by(EventChannel.render);
  List<OrganismEvent> get auditEvents => _by(EventChannel.audit);
  List<OrganismEvent> get reads => [
    for (final event in events)
      if (event.kind == 'message.read') event,
  ];
  List<OrganismEvent> get completedDeliveries => [
    for (final event in events)
      if (event.receipt?.outcome == ReceiptOutcome.delivered) event,
  ];
  List<String> get pendingMessageIds {
    final delivered = completedDeliveries
        .map((event) => event.sourceId)
        .toSet();
    return [
      for (final event in events)
        if (event.kind == 'message.accepted' &&
            event.deliveryState == DeliveryState.sentPending &&
            event.sourceId != null &&
            !delivered.contains(event.sourceId))
          event.sourceId!,
    ];
  }

  int get modelCalls => proactiveEvents.length;
  int get sendAttempts =>
      events.where((event) => event.kind == 'life.proactive.send').length;

  void consume(OrganismEvent event) {
    events.add(event);
  }

  void correct(OrganismEvent event) {
    corrections.add(event);
  }
}

enum _DigestStatus { fresh, duplicate, conflict }

enum _Decision { apply, retain, discard }

enum _Settlement { delivered, filtered, invalidated }

final class _SourceState {
  _SourceState(this.epoch, this.lastSeq, this.historyComplete);

  final int epoch;
  int lastSeq;
  bool historyComplete;
  bool evicted = false;
  final revisions = <String, int>{};
}

const _unknownSource = '<unknown-source>';
const _messageRevisionKinds = {
  'message.accepted',
  'message.edited',
  'message.recalled',
  'message.removed',
};

/// Per-source ordered replay. Sources have independent cursors; no ordering is
/// defined between two different sources.
final class OrganismReplay {
  OrganismReplay({required this.consumer});

  final SpyConsumer consumer;
  final _states = <String, _SourceState>{};
  final _retained = <String, List<OrganismEvent>>{};
  final _digests = <Object, String>{};
  final _tombstones = <String>{};
  final _invalidatedRefs = <String>{};

  ReplayResult ingest(
    OrganismEvent event, {
    required ViewerContext viewer,
    OperationContext? operation,
  }) {
    final digest = _digestStatus(event);
    if (digest != _DigestStatus.fresh) {
      return _result(
        digest == _DigestStatus.duplicate
            ? ReplayOutcome.duplicate
            : ReplayOutcome.conflict,
        const [],
        _sourceKey(event),
      );
    }
    _remember(event);
    if (event.receipt != null) {
      return _ingestReceipt(event, viewer, operation);
    }
    return _ingestBusiness(event, viewer);
  }

  /// Replaces one source cursor with an authoritative snapshot and replays only
  /// retained events after it. An evicted-history snapshot never reports
  /// [ReplayResult.historyComplete] as true.
  ReplayResult rebase(
    SourceSnapshot snapshot, {
    required ViewerContext viewer,
    Iterable<OrganismEvent> retained = const [],
  }) {
    final source = snapshot.source;
    final fresh = <OrganismEvent>[];
    for (final event in retained.where(
      (event) => _sourceKey(event) == source,
    )) {
      final status = _digestStatus(event);
      if (status == _DigestStatus.conflict) {
        return _result(ReplayOutcome.conflict, const [], source);
      }
      if (status == _DigestStatus.fresh) fresh.add(event);
    }
    for (final event in fresh) {
      _remember(event);
    }
    final state = _SourceState(
      snapshot.epoch,
      snapshot.lastSeq,
      !snapshot.evictedHistory,
    )..evicted = snapshot.evictedHistory;
    _states[source] = state;
    _retained[source] = [...?_retained[source], ...fresh].where((event) {
      return event.epoch == snapshot.epoch &&
          event.seq != null &&
          event.seq! > snapshot.lastSeq;
    }).toList();
    return _drain(source, state, viewer);
  }

  SourceCursor? cursor(String source) {
    final state = _states[source];
    if (state == null) return null;
    return (
      epoch: state.epoch,
      lastSeq: state.lastSeq,
      historyComplete: state.historyComplete,
      retained: _retained[source]?.length ?? 0,
    );
  }

  ReplayResult _ingestBusiness(OrganismEvent event, ViewerContext viewer) {
    final source = _sourceKey(event);
    if (event.seq == null) {
      final state = event.epoch == null
          ? null
          : _states.putIfAbsent(
              source,
              () => _SourceState(event.epoch!, 0, true),
            );
      return _result(_outcome(_commit(event, state, viewer)), const [], source);
    }
    if (event.epoch == null) {
      _retain(source, event);
      return _result(ReplayOutcome.needsSnapshot, const [], source);
    }
    final state = _states.putIfAbsent(
      source,
      () => _SourceState(event.epoch!, 0, true),
    );
    final reset = event.epoch != state.epoch;
    if (reset) state.historyComplete = false;
    _retain(source, event);
    return _drain(source, state, viewer, reset: reset);
  }

  ReplayResult _ingestReceipt(
    OrganismEvent event,
    ViewerContext viewer,
    OperationContext? operation,
  ) {
    final source = _sourceKey(event);
    if (!_visible(event, viewer)) {
      return _result(ReplayOutcome.filtered, const [], source);
    }
    final receipt = event.receipt!;
    final current =
        operation != null &&
        operation.phase == OperationPhase.active &&
        operation.instance == event.instance &&
        operation.goalId == receipt.goalId &&
        operation.operationId == receipt.operationId &&
        operation.authEpoch == receipt.authEpoch &&
        operation.execGen == receipt.execGen &&
        operation.intentRev == receipt.intentRev;
    if (!current) {
      consumer.correct(event);
      return _result(ReplayOutcome.correctionOnly, const [], source);
    }
    consumer.consume(event);
    return _result(ReplayOutcome.applied, [event], source);
  }

  _Decision _decide(OrganismEvent event, _SourceState state) {
    final seq = event.seq!;
    final terminal = _isTerminal(event.invalidation);
    final blocked = !terminal && _isInvalidated(event);
    if (seq > state.lastSeq + 1) return _Decision.retain;
    if (seq < state.lastSeq) {
      return blocked ? _Decision.apply : _Decision.discard;
    }
    final object = event.sourceId;
    final revision = event.sourceRevision;
    final current = object == null ? null : state.revisions[object];
    if (blocked) return _Decision.apply;
    if (seq == state.lastSeq) {
      if (object == null ||
          current == null ||
          revision == null ||
          revision <= current) {
        return _Decision.discard;
      }
      if (_usesRevisionChain(event.kind) && revision > current + 1) {
        return _Decision.retain;
      }
      return _Decision.apply;
    }
    if (_usesRevisionChain(event.kind)) {
      if (current == null) {
        if (revision != null && revision > 0 && !terminal) {
          return _Decision.retain;
        }
      } else if (revision != null) {
        if (revision <= current) return _Decision.discard;
        if (revision > current + 1) return _Decision.retain;
      }
    }
    return _Decision.apply;
  }

  _Settlement _commit(
    OrganismEvent event,
    _SourceState? state,
    ViewerContext viewer,
  ) {
    final terminal = _isTerminal(event.invalidation);
    final blocked = !terminal && _isInvalidated(event);
    final object = event.sourceId;
    final revision = event.sourceRevision;
    if (state != null) {
      final seq = event.seq;
      if (seq != null && seq > state.lastSeq) state.lastSeq = seq;
      if (object != null && revision != null) {
        final current = state.revisions[object];
        if (current == null || revision > current) {
          state.revisions[object] = revision;
        }
      }
    }
    if (terminal && object != null) {
      _tombstones.add(_objectKey(event, object));
      _invalidatedRefs.add(object);
    }
    if (blocked) return _Settlement.invalidated;
    if (!_visible(event, viewer)) return _Settlement.filtered;
    consumer.consume(event);
    return _Settlement.delivered;
  }

  ReplayResult _drain(
    String source,
    _SourceState state,
    ViewerContext viewer, {
    bool reset = false,
  }) {
    final retained = _retained[source];
    final applied = <OrganismEvent>[];
    ReplayOutcome? fallback;
    var progressed = retained != null;
    while (progressed) {
      progressed = false;
      retained!.sort(_compareEvents);
      for (var index = 0; index < retained.length; index++) {
        final event = retained[index];
        if (event.epoch != state.epoch) continue;
        final decision = _decide(event, state);
        if (decision == _Decision.retain) continue;
        retained.removeAt(index);
        if (decision == _Decision.discard) {
          fallback ??= ReplayOutcome.stale;
          progressed = true;
          break;
        }
        final settlement = _commit(event, state, viewer);
        if (settlement == _Settlement.delivered) {
          applied.add(event);
        } else {
          fallback ??= _outcome(settlement);
        }
        progressed = true;
        break;
      }
    }
    final pending = _currentRetained(source, state);
    state.historyComplete = !reset && !state.evicted && pending.isEmpty;
    final outcome = reset
        ? ReplayOutcome.reset
        : pending.isNotEmpty
        ? ReplayOutcome.needsSnapshot
        : applied.isNotEmpty
        ? ReplayOutcome.applied
        : fallback ?? ReplayOutcome.applied;
    return (
      outcome: outcome,
      applied: List.unmodifiable(applied),
      historyComplete: state.historyComplete,
    );
  }

  bool _isInvalidated(OrganismEvent event) {
    final object = event.sourceId;
    if (object != null && _tombstones.contains(_objectKey(event, object))) {
      return true;
    }
    final cause = event.causeId;
    if (cause != null && _invalidatedRefs.contains(cause)) return true;
    for (final entry in event.dedupeRefs.entries) {
      if (entry.key.contains('source') &&
          _invalidatedRefs.contains(entry.value)) {
        return true;
      }
    }
    return false;
  }

  _DigestStatus _digestStatus(OrganismEvent event) {
    final known = _digests[_dedupeKey(event)];
    if (known == null) return _DigestStatus.fresh;
    return known == event.digest
        ? _DigestStatus.duplicate
        : _DigestStatus.conflict;
  }

  void _remember(OrganismEvent event) {
    _digests[_dedupeKey(event)] = event.digest;
  }

  void _retain(String source, OrganismEvent event) {
    _retained.putIfAbsent(source, () => <OrganismEvent>[]).add(event);
  }

  List<OrganismEvent> _currentRetained(String source, _SourceState state) {
    return [
      ...?_retained[source]?.where((event) => event.epoch == state.epoch),
    ];
  }

  ReplayResult _result(
    ReplayOutcome outcome,
    List<OrganismEvent> applied,
    String source,
  ) => (
    outcome: outcome,
    applied: List.unmodifiable(applied),
    historyComplete: _states[source]?.historyComplete ?? true,
  );
}

ReplayOutcome _outcome(_Settlement settlement) => switch (settlement) {
  _Settlement.delivered => ReplayOutcome.applied,
  _Settlement.filtered => ReplayOutcome.filtered,
  _Settlement.invalidated => ReplayOutcome.invalidated,
};

String _sourceKey(OrganismEvent event) => event.source ?? _unknownSource;

String _objectKey(OrganismEvent event, String object) =>
    '${_sourceKey(event)}\u0000$object';

Object _dedupeKey(OrganismEvent event) {
  final receipt = event.receipt;
  return receipt == null
      ? (source: event.source, eventId: event.eventId)
      : (
          instance: event.instance,
          goalId: receipt.goalId,
          operationId: receipt.operationId,
          source: event.source,
          receiptId: receipt.receiptId,
        );
}

bool _usesRevisionChain(String kind) => _messageRevisionKinds.contains(kind);

bool _isTerminal(InvalidationKind invalidation) =>
    invalidation == InvalidationKind.recall ||
    invalidation == InvalidationKind.delete ||
    invalidation == InvalidationKind.revoke;

int _compareEvents(OrganismEvent left, OrganismEvent right) {
  final bySeq = (left.seq ?? 1 << 62).compareTo(right.seq ?? 1 << 62);
  if (bySeq != 0) return bySeq;
  return (left.sourceRevision ?? 1 << 62).compareTo(
    right.sourceRevision ?? 1 << 62,
  );
}

bool _visible(OrganismEvent event, ViewerContext viewer) {
  final intersects = event.audienceRefs.any(viewer.refs.contains);
  return switch (event.audience) {
    EventAudience.instancePrivate =>
      viewer.role == ViewerRole.owner && event.instance == viewer.instance,
    EventAudience.group =>
      viewer.role == ViewerRole.group &&
          event.instance == viewer.instance &&
          intersects,
    EventAudience.visitor =>
      viewer.role == ViewerRole.visitor &&
          event.instance == viewer.instance &&
          intersects,
    null => false,
  };
}

const _originClasses = <String, MessageOriginClass>{
  'human': MessageOriginClass.human,
  'rule_greeting': MessageOriginClass.ruleGreeting,
  'model_proactive': MessageOriginClass.modelProactive,
  'scheduled': MessageOriginClass.scheduled,
  'group_ai': MessageOriginClass.groupAi,
  'agent': MessageOriginClass.agent,
  'owner_ai_reply': MessageOriginClass.ownerAiReply,
  'revision': MessageOriginClass.revision,
};

const _operationClasses = <String, MessageOperationClass>{
  'append': MessageOperationClass.append,
  'edit': MessageOperationClass.edit,
  'recall': MessageOperationClass.recall,
  'delete': MessageOperationClass.delete,
};

/// Synthetic M1 adapter. It reads only the documented origin/operation values
/// and never substitutes `human` for a missing or unknown origin.
final class SyntheticMessageAdapter {
  const SyntheticMessageAdapter();

  OrganismEvent adapt(Map<String, Object?> raw) => _message(raw, read: false);

  /// Read is a separate post fact. Its cursor is retained as source revision;
  /// it is not a delivery receipt and does not enter message ordering.
  OrganismEvent read(Map<String, Object?> raw) => _message(raw, read: true);

  OrganismEvent _message(Map<String, Object?> raw, {required bool read}) {
    final unknown = <String>{};
    final source = _string(raw, 'source');
    if (source == null) unknown.add('source');
    final originRaw = _string(raw, 'origin');
    final origin = _originClasses[originRaw] ?? MessageOriginClass.unknown;
    if (originRaw == null || !_originClasses.containsKey(originRaw)) {
      unknown.add('origin');
    }
    final operationRaw = _string(raw, 'operation');
    final parsedOperation =
        _operationClasses[operationRaw] ?? MessageOperationClass.unknown;
    final validPair =
        !read &&
        origin != MessageOriginClass.unknown &&
        ((parsedOperation == MessageOperationClass.append &&
                origin != MessageOriginClass.revision) ||
            (parsedOperation != MessageOperationClass.append &&
                parsedOperation != MessageOperationClass.unknown &&
                origin == MessageOriginClass.revision));
    if (!read && !validPair) unknown.add('operation');
    final messageId = _string(raw, 'messageId');
    final conversationId = _string(raw, 'conversationId');
    final revision = _integer(raw, 'revision');
    final seq = _integer(raw, 'seq');
    final epoch = _integer(raw, 'epoch');
    final audience = _audience(raw['audience']);
    final digest = _string(raw, 'digest');
    final occurredAt = _date(raw, 'occurredAt');
    final recordedAt = _date(raw, 'recordedAt');
    if (messageId == null) unknown.add('sourceId');
    if (!read && revision == null) unknown.add('sourceRevision');
    if (!read && seq == null) unknown.add('seq');
    if (epoch == null) unknown.add('epoch');
    if (audience == null) unknown.add('audience');
    if (digest == null) unknown.add('digest');
    if (occurredAt == null) unknown.add('occurredAt');
    if (recordedAt == null) unknown.add('recordedAt');
    final eventId = _string(raw, 'eventId');
    if (eventId == null) unknown.add('eventId');
    final operation = read || !validPair
        ? MessageOperationClass.unknown
        : parsedOperation;
    final kind = read
        ? 'message.read'
        : !validPair
        ? 'message.unknown'
        : switch (operation) {
            MessageOperationClass.append => 'message.accepted',
            MessageOperationClass.edit => 'message.edited',
            MessageOperationClass.recall => 'message.recalled',
            MessageOperationClass.delete => 'message.removed',
            MessageOperationClass.unknown => 'message.unknown',
          };
    final invalidation = switch (operation) {
      MessageOperationClass.edit => InvalidationKind.supersede,
      MessageOperationClass.recall => InvalidationKind.recall,
      MessageOperationClass.delete => InvalidationKind.delete,
      _ => InvalidationKind.none,
    };
    final channels = !validPair
        ? const {EventChannel.audit}
        : read
        ? const {EventChannel.audit}
        : switch (origin) {
            MessageOriginClass.human => const {
              EventChannel.lifeGoal,
              EventChannel.proactive,
            },
            MessageOriginClass.agent => const {EventChannel.audit},
            MessageOriginClass.modelProactive ||
            MessageOriginClass.ruleGreeting ||
            MessageOriginClass.ownerAiReply => const {EventChannel.delivery},
            _ => const {EventChannel.audit},
          };
    final refs = _strings(raw, 'audienceRefs');
    final dedupe = <String, String>{};
    for (final key in ['clientMsgId', 'requestId', 'operationId']) {
      final value = _string(raw, key);
      if (value != null) dedupe[key] = value;
    }
    return OrganismEvent(
      eventId: eventId ?? messageId ?? 'unknown-message-event',
      kind: kind,
      source: source,
      instance: _instance(raw, unknown),
      sourceId: read ? conversationId : messageId,
      sourceRevision: read ? seq : revision,
      seq: read ? null : seq,
      epoch: epoch,
      occurredAt: occurredAt,
      recordedAt: recordedAt,
      causeId: _string(raw, 'causeId'),
      audience: audience,
      audienceRefs: Set.unmodifiable(refs),
      invalidation: invalidation,
      dedupeRefs: Map.unmodifiable(dedupe),
      digest: digest ?? '<unknown-digest>',
      origin: origin,
      operation: operation,
      channels: channels,
      unknownFields: Set.unmodifiable(unknown),
      deliveryState: validPair && operation == MessageOperationClass.append
          ? DeliveryState.sentPending
          : DeliveryState.none,
    );
  }
}

/// Synthetic W2 adapter. B1 models epoch as `int`, while current W2 HTTP wire
/// uses `String`; a String is deliberately not coerced and stays an explicit
/// [epochWireMismatch] limitation.
final class SyntheticWorldAdapter {
  const SyntheticWorldAdapter();

  static const epochWireMismatch = 'w2_string_epoch_requires_wire_adapter';

  OrganismEvent adapt(Map<String, Object?> raw) {
    final unknown = <String>{};
    final limitations = <String>{};
    final source = _string(raw, 'source');
    final sourceId = _string(raw, 'sourceId');
    final kind = _string(raw, 'kind');
    final revision = _integer(raw, 'revision');
    final seq = _integer(raw, 'seq');
    final audience = _audience(raw['audience']);
    final digest = _string(raw, 'digest');
    final occurredAt = _date(raw, 'occurredAt');
    final recordedAt = _date(raw, 'recordedAt');
    final eventId = _string(raw, 'eventId');
    int? epoch;
    final epochRaw = raw['epoch'];
    if (epochRaw is int) {
      epoch = epochRaw;
    } else {
      unknown.add('epoch');
      if (epochRaw is String) limitations.add(epochWireMismatch);
    }
    if (source == null) unknown.add('source');
    if (sourceId == null) unknown.add('sourceId');
    if (kind == null) unknown.add('kind');
    if (revision == null) unknown.add('sourceRevision');
    if (seq == null) unknown.add('seq');
    if (audience == null) unknown.add('audience');
    if (digest == null) unknown.add('digest');
    if (occurredAt == null) unknown.add('occurredAt');
    if (recordedAt == null) unknown.add('recordedAt');
    if (eventId == null) unknown.add('eventId');
    final normalizedKind = kind ?? 'world.unknown';
    final channels = normalizedKind == 'world.presence.updated'
        ? const {EventChannel.render}
        : normalizedKind.startsWith('world.') &&
              normalizedKind != 'world.unknown'
        ? const {EventChannel.lifeGoal}
        : const {EventChannel.audit};
    final mayExposeOccupant = audience == EventAudience.instancePrivate;
    final commandId = _string(raw, 'commandId');
    final dedupe = <String, String>{'commandId': ?commandId};
    return OrganismEvent(
      eventId: eventId ?? sourceId ?? 'unknown-world-event',
      kind: normalizedKind,
      source: source,
      instance: _instance(raw, unknown),
      sourceId: sourceId,
      sourceRevision: revision,
      seq: seq,
      epoch: epoch,
      occurredAt: occurredAt,
      recordedAt: recordedAt,
      causeId: _string(raw, 'causeId'),
      audience: audience,
      audienceRefs: Set.unmodifiable(_strings(raw, 'audienceRefs')),
      invalidation: _invalidation(raw['invalidation']),
      dedupeRefs: Map.unmodifiable(dedupe),
      digest: digest ?? '<unknown-digest>',
      channels: channels,
      unknownFields: Set.unmodifiable(unknown),
      adapterLimitations: Set.unmodifiable(limitations),
      occupantId: mayExposeOccupant ? _string(raw, 'occupantId') : null,
    );
  }
}

String? _string(Map<String, Object?> raw, String key) {
  final value = raw[key];
  if (value is! String || value.trim().isEmpty) return null;
  return value;
}

int? _integer(Map<String, Object?> raw, String key) {
  final value = raw[key];
  return value is int ? value : null;
}

DateTime? _date(Map<String, Object?> raw, String key) {
  final value = raw[key];
  return value is DateTime ? value : null;
}

List<String> _strings(Map<String, Object?> raw, String key) {
  final value = raw[key];
  if (value is! Iterable) return <String>[];
  return [
    for (final item in value)
      if (item is String && item.trim().isNotEmpty) item,
  ];
}

EventAudience? _audience(Object? value) => switch (value) {
  'instance' => EventAudience.instancePrivate,
  'group' => EventAudience.group,
  'visitor' => EventAudience.visitor,
  _ => null,
};

InvalidationKind _invalidation(Object? value) => switch (value) {
  'recall' => InvalidationKind.recall,
  'delete' => InvalidationKind.delete,
  'revoke' => InvalidationKind.revoke,
  'supersede' => InvalidationKind.supersede,
  _ => InvalidationKind.none,
};

OrganismInstance? _instance(Map<String, Object?> raw, Set<String> unknown) {
  final ownerId = _string(raw, 'ownerId');
  final aiProfileId = _string(raw, 'aiProfileId');
  if (ownerId == null || aiProfileId == null) {
    unknown.add('instance');
    return null;
  }
  return (ownerId: ownerId, aiProfileId: aiProfileId);
}
