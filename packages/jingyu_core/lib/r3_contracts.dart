import 'dart:convert';

typedef R3Json = Map<String, Object?>;
typedef ByteRange = ({int offset, int length});

/// Registration only. The transaction never crosses the wire. Select observers
/// by origin and acknowledge indexing separately from real-time publication.
abstract interface class MessageFollowUps<Tx> {
  Future<EnqueueReceipt> enqueueInTransaction(
    Tx tx,
    String message,
    String origin,
    int revision,
  );
}

/// Resolve against current authority. Never expose storage paths. Bound the
/// entire stream by range.length, not just each chunk.
abstract interface class VisibleContent {
  Future<VisibleRefReceipt> resolveVisibleRef(
    String principal,
    String refId,
    String purpose,
  );
  Stream<List<int>> openContent(String refId, int version, ByteRange range);
}

abstract interface class ScheduledDelivery {
  Future<SnapshotReceipt> snapshotForRequest(String scope, String requestId);
  Future<List<Lease>> claimDue(int now, int limit);
  Future<DeliveryReceipt> commitDelivery(Lease lease, String result);
}

/// Recheck visibility for each event. Cancel immediately on exit.
abstract interface class HomeAccess {
  Future<HomeReceipt> enterHome(String spaceId, String doorId);
  Stream<SubscriptionReceipt> subscribeHome(
    String spaceId,
    int epoch,
    int lastEventSeq,
  );
}

/// Submission is distinct from execution. Only an approved executor produces
/// the final receipt. Wire name: create_document.
abstract interface class Documents {
  /// Records the request and returns its approval/execution status. Approval
  /// and the final artifact receipt are separate outcomes.
  Future<DocumentSubmissionReceipt> requestDocument(
    String format,
    String name,
    R3Json ir, [
    int? baseVersion,
  ]);
  Future<DocumentReceipt> createDocument(
    String format,
    String name,
    R3Json ir, [
    int? baseVersion,
  ]);
}

/// Enabling is idempotent within a generation. Leaving changes only routing.
abstract interface class OfficialService {
  Stream<ServiceReceipt> get states;
  Future<ServiceReceipt> setEnabled(bool desired, String account);
  Future<OpenUiReceipt> openOfficialUi([String? target]);
  Future<LeaveUiReceipt> leaveOfficialUi();
}

typedef TurnSource = ({
  String source,
  String sessionId,
  int generation,
  int expectedBoundary,
});

abstract interface class TurnExchange {
  Future<SessionReceipt> prepareSession(
    String binding,
    int cutoff,
    int revision,
  );
  Future<TurnReceipt> commitTurn(TurnSource source, R3Json result);
}

sealed class R3Payload {
  const R3Payload();
  R3Json toJson();
}

final class Lease extends R3Payload {
  const Lease(this.taskId, this.generation);
  final String taskId;
  final int generation;
  @override
  R3Json toJson() => {'taskId': taskId, 'generation': generation};
}

/// Stable machine codes; retain unknown remote codes for newer peers.
final class R3Error implements Exception {
  const R3Error(this.code);
  final String code;
  static const conflict = R3Error('conflict'),
      revoked = R3Error('revoked'),
      staleGeneration = R3Error('stale_generation'),
      unsupported = R3Error('unsupported_capability'),
      needsReview = R3Error('needs_review');
}

/// V1 reads unversioned peers. Ignore additive fields, never guess a missing
/// required value or interpret an unsupported major version.
final class R3Frame {
  const R3Frame._(this.method, this.side, this.payload, this.error);
  final String method, side;
  final R3Payload? payload;
  final R3Error? error;
  R3Json toJson() => {
    'v': 1,
    'method': method,
    side: error?.code ?? payload!.toJson(),
  };
  factory R3Frame.fromJson(R3Json wire) {
    if (wire.containsKey('v') && (wire['v'] is! int || wire['v'] != 1)) {
      throw const FormatException('unsupported_version');
    }
    final method = _s(wire, 'method');
    if (!_knownMethods.contains(method)) {
      throw const FormatException('unsupported_method');
    }
    final keys = ['input', 'output', 'error'].where(wire.containsKey);
    if (keys.length != 1) throw const FormatException('invalid_envelope');
    final side = keys.single;
    if (side == 'error') {
      return R3Frame._(method, side, null, R3Error(_s(wire, side)));
    }
    final j = _j(wire, side);
    final payload = switch ((method, side)) {
      ('enqueueInTransaction', 'input') => EnqueueRequest.fromJson(j),
      ('enqueueInTransaction', 'output') => EnqueueReceipt.fromJson(j),
      ('resolveVisibleRef', 'input') => VisibleRefRequest.fromJson(j),
      ('resolveVisibleRef', 'output') => VisibleRefReceipt.fromJson(j),
      ('openContent', 'input') => ContentRequest.fromJson(j),
      ('openContent', 'output') => ContentReceipt.fromJson(j),
      ('snapshotForRequest', 'input') => SnapshotRequest.fromJson(j),
      ('snapshotForRequest', 'output') => SnapshotReceipt.fromJson(j),
      ('claimDue', 'input') => ClaimRequest.fromJson(j),
      ('claimDue', 'output') => ClaimReceipt.fromJson(j),
      ('commitDelivery', 'input') => DeliveryRequest.fromJson(j),
      ('commitDelivery', 'output') => DeliveryReceipt.fromJson(j),
      ('enterHome', 'input') => HomeRequest.fromJson(j),
      ('enterHome', 'output') => HomeReceipt.fromJson(j),
      ('subscribeHome', 'input') => SubscriptionRequest.fromJson(j),
      ('subscribeHome', 'output') => SubscriptionReceipt.fromJson(j),
      ('requestDocument', 'input') => DocumentRequest.fromJson(j),
      ('requestDocument', 'output') => DocumentSubmissionReceipt.fromJson(j),
      ('create_document', 'input') => DocumentRequest.fromJson(j),
      ('create_document', 'output') => DocumentReceipt.fromJson(j),
      ('setEnabled', 'input') => ServiceRequest.fromJson(j),
      ('setEnabled', 'output') => ServiceReceipt.fromJson(j),
      ('openOfficialUi', 'input') => OpenUiRequest.fromJson(j),
      ('openOfficialUi', 'output') => OpenUiReceipt.fromJson(j),
      ('leaveOfficialUi', 'input') => LeaveUiRequest.fromJson(j),
      ('leaveOfficialUi', 'output') => LeaveUiReceipt.fromJson(j),
      ('prepareSession', 'input') => SessionRequest.fromJson(j),
      ('prepareSession', 'output') => SessionReceipt.fromJson(j),
      ('commitTurn', 'input') => TurnRequest.fromJson(j),
      ('commitTurn', 'output') => TurnReceipt.fromJson(j),
      _ => throw const FormatException('unsupported_method'),
    };
    if (payload is DeliveryReceipt &&
        (payload.messageId == null) == (payload.terminal == null)) {
      throw const FormatException('invalid_delivery');
    }
    return R3Frame._(method, side, payload, null);
  }
}

Never _bad(String key) => throw FormatException('invalid_field: $key');
T _field<T>(R3Json j, String k) {
  final v = j[k];
  return v is T ? v : _bad(k);
}

String _s(R3Json j, String k) {
  final v = _field<String>(j, k);
  return v.trim().isEmpty ? _bad(k) : v;
}

int _i(R3Json j, String k) {
  final v = _field<int>(j, k);
  return v < 0 ? _bad(k) : v;
}

int _p(R3Json j, String k) {
  final v = _i(j, k);
  return v == 0 ? _bad(k) : v;
}

bool _b(R3Json j, String k) => _field<bool>(j, k);
R3Json _j(R3Json j, String k) {
  final v = j[k];
  // Accept the dynamic maps returned by jsonDecode and existing callers.
  return v is Map ? v.cast<String, Object?>() : _bad(k);
}

List<int> _c(R3Json j, String k) => base64Decode(_s(j, k));
Map<String, String> _m(R3Json j, String k) =>
    _j(j, k).map((id, v) => MapEntry(id, v is String ? v : _bad(k)));
List<Lease> _l(R3Json j, String k) => [
  for (final item in _field<List<Object?>>(j, k))
    if (item is Map)
      Lease(
        _s(item.cast<String, Object?>(), 'taskId'),
        _p(item.cast<String, Object?>(), 'generation'),
      )
    else
      _bad(k),
];

/// Methods accepted by the v1 envelope. Unknown methods fail closed even when
/// they carry an error frame; unknown error codes remain forward-compatible.
const Set<String> _knownMethods = {
  'enqueueInTransaction',
  'resolveVisibleRef',
  'openContent',
  'snapshotForRequest',
  'claimDue',
  'commitDelivery',
  'enterHome',
  'subscribeHome',
  'requestDocument',
  'create_document',
  'setEnabled',
  'openOfficialUi',
  'leaveOfficialUi',
  'prepareSession',
  'commitTurn',
};

final class EnqueueRequest extends R3Payload {
  const EnqueueRequest({
    required this.message,
    required this.origin,
    required this.revision,
  });
  final String message;
  final String origin;
  final int revision;
  factory EnqueueRequest.fromJson(R3Json j) => EnqueueRequest(
    message: _s(j, 'message'),
    origin: _s(j, 'origin'),
    revision: _i(j, 'revision'),
  );
  @override
  R3Json toJson() => {
    'message': message,
    'origin': origin,
    'revision': revision,
  };
}

final class EnqueueReceipt extends R3Payload {
  const EnqueueReceipt({required this.indexAck, required this.eventAck});
  final bool indexAck;
  final bool eventAck;
  factory EnqueueReceipt.fromJson(R3Json j) =>
      EnqueueReceipt(indexAck: _b(j, 'indexAck'), eventAck: _b(j, 'eventAck'));
  @override
  R3Json toJson() => {'indexAck': indexAck, 'eventAck': eventAck};
}

final class VisibleRefRequest extends R3Payload {
  const VisibleRefRequest({
    required this.principal,
    required this.refId,
    required this.purpose,
  });
  final String principal;
  final String refId;
  final String purpose;
  factory VisibleRefRequest.fromJson(R3Json j) => VisibleRefRequest(
    principal: _s(j, 'principal'),
    refId: _s(j, 'refId'),
    purpose: _s(j, 'purpose'),
  );
  @override
  R3Json toJson() => {
    'principal': principal,
    'refId': refId,
    'purpose': purpose,
  };
}

final class VisibleRefReceipt extends R3Payload {
  const VisibleRefReceipt({
    required this.version,
    required this.mime,
    required this.bytes,
  });
  final int version;
  final String mime;
  final int bytes;
  factory VisibleRefReceipt.fromJson(R3Json j) => VisibleRefReceipt(
    version: _p(j, 'version'),
    mime: _s(j, 'mime'),
    bytes: _i(j, 'bytes'),
  );
  @override
  R3Json toJson() => {'version': version, 'mime': mime, 'bytes': bytes};
}

final class ContentRequest extends R3Payload {
  const ContentRequest({
    required this.refId,
    required this.version,
    required this.offset,
    required this.length,
  });
  final String refId;
  final int version;
  final int offset;
  final int length;
  factory ContentRequest.fromJson(R3Json j) => ContentRequest(
    refId: _s(j, 'refId'),
    version: _p(j, 'version'),
    offset: _i(j, 'offset'),
    length: _p(j, 'length'),
  );
  @override
  R3Json toJson() => {
    'refId': refId,
    'version': version,
    'offset': offset,
    'length': length,
  };
}

final class ContentReceipt extends R3Payload {
  const ContentReceipt({required this.chunk});
  final List<int> chunk;
  factory ContentReceipt.fromJson(R3Json j) =>
      ContentReceipt(chunk: _c(j, 'chunk'));
  @override
  R3Json toJson() => {'chunk': base64Encode(chunk)};
}

final class SnapshotRequest extends R3Payload {
  const SnapshotRequest({required this.scope, required this.requestId});
  final String scope;
  final String requestId;
  factory SnapshotRequest.fromJson(R3Json j) =>
      SnapshotRequest(scope: _s(j, 'scope'), requestId: _s(j, 'requestId'));
  @override
  R3Json toJson() => {'scope': scope, 'requestId': requestId};
}

final class SnapshotReceipt extends R3Payload {
  const SnapshotReceipt({required this.fixedAtMs, required this.snapshotId});
  final int fixedAtMs;
  final String snapshotId;
  factory SnapshotReceipt.fromJson(R3Json j) => SnapshotReceipt(
    fixedAtMs: _i(j, 'fixedAtMs'),
    snapshotId: _s(j, 'snapshotId'),
  );
  @override
  R3Json toJson() => {'fixedAtMs': fixedAtMs, 'snapshotId': snapshotId};
}

final class ClaimRequest extends R3Payload {
  const ClaimRequest({required this.now, required this.limit});
  final int now;
  final int limit;
  factory ClaimRequest.fromJson(R3Json j) =>
      ClaimRequest(now: _i(j, 'now'), limit: _p(j, 'limit'));
  @override
  R3Json toJson() => {'now': now, 'limit': limit};
}

final class ClaimReceipt extends R3Payload {
  const ClaimReceipt({required this.leases});
  final List<Lease> leases;
  factory ClaimReceipt.fromJson(R3Json j) =>
      ClaimReceipt(leases: _l(j, 'leases'));
  @override
  R3Json toJson() => {'leases': leases.map((x) => x.toJson()).toList()};
}

final class DeliveryRequest extends R3Payload {
  const DeliveryRequest({
    required this.taskId,
    required this.generation,
    required this.result,
  });
  final String taskId;
  final int generation;
  final String result;
  factory DeliveryRequest.fromJson(R3Json j) => DeliveryRequest(
    taskId: _s(j, 'taskId'),
    generation: _i(j, 'generation'),
    result: _s(j, 'result'),
  );
  @override
  R3Json toJson() => {
    'taskId': taskId,
    'generation': generation,
    'result': result,
  };
}

final class DeliveryReceipt extends R3Payload {
  const DeliveryReceipt({this.messageId, this.terminal});
  final String? messageId;
  final String? terminal;
  factory DeliveryReceipt.fromJson(R3Json j) => DeliveryReceipt(
    messageId: j['messageId'] == null ? null : _s(j, 'messageId'),
    terminal: j['terminal'] == null ? null : _s(j, 'terminal'),
  );
  @override
  R3Json toJson() => {
    if (messageId != null) 'messageId': messageId,
    if (terminal != null) 'terminal': terminal,
  };
}

final class HomeRequest extends R3Payload {
  const HomeRequest({required this.spaceId, required this.doorId});
  final String spaceId;
  final String doorId;
  factory HomeRequest.fromJson(R3Json j) =>
      HomeRequest(spaceId: _s(j, 'spaceId'), doorId: _s(j, 'doorId'));
  @override
  R3Json toJson() => {'spaceId': spaceId, 'doorId': doorId};
}

final class HomeReceipt extends R3Payload {
  const HomeReceipt({
    required this.epoch,
    required this.lastEventSeq,
    required this.snapshot,
  });
  final int epoch;
  final int lastEventSeq;
  final R3Json snapshot;
  factory HomeReceipt.fromJson(R3Json j) => HomeReceipt(
    epoch: _i(j, 'epoch'),
    lastEventSeq: _i(j, 'lastEventSeq'),
    snapshot: _j(j, 'snapshot'),
  );
  @override
  R3Json toJson() => {
    'epoch': epoch,
    'lastEventSeq': lastEventSeq,
    'snapshot': snapshot,
  };
}

final class SubscriptionRequest extends R3Payload {
  const SubscriptionRequest({
    required this.spaceId,
    required this.epoch,
    required this.lastEventSeq,
  });
  final String spaceId;
  final int epoch;
  final int lastEventSeq;
  factory SubscriptionRequest.fromJson(R3Json j) => SubscriptionRequest(
    spaceId: _s(j, 'spaceId'),
    epoch: _i(j, 'epoch'),
    lastEventSeq: _i(j, 'lastEventSeq'),
  );
  @override
  R3Json toJson() => {
    'spaceId': spaceId,
    'epoch': epoch,
    'lastEventSeq': lastEventSeq,
  };
}

final class SubscriptionReceipt extends R3Payload {
  const SubscriptionReceipt({
    required this.epoch,
    required this.eventSeq,
    required this.event,
  });
  final int epoch;
  final int eventSeq;
  final String event;
  factory SubscriptionReceipt.fromJson(R3Json j) => SubscriptionReceipt(
    epoch: _i(j, 'epoch'),
    eventSeq: _i(j, 'eventSeq'),
    event: _s(j, 'event'),
  );
  @override
  R3Json toJson() => {'epoch': epoch, 'eventSeq': eventSeq, 'event': event};
}

final class DocumentRequest extends R3Payload {
  const DocumentRequest({
    required this.format,
    required this.name,
    required this.ir,
    this.baseVersion,
  });
  final String format;
  final String name;
  final R3Json ir;
  final int? baseVersion;
  factory DocumentRequest.fromJson(R3Json j) => DocumentRequest(
    format: _s(j, 'format'),
    name: _s(j, 'name'),
    ir: _j(j, 'ir'),
    baseVersion: j['baseVersion'] == null ? null : _i(j, 'baseVersion'),
  );
  @override
  R3Json toJson() => {
    'format': format,
    'name': name,
    'ir': ir,
    if (baseVersion != null) 'baseVersion': baseVersion,
  };
}

final class DocumentSubmissionReceipt extends R3Payload {
  const DocumentSubmissionReceipt({
    required this.requestId,
    required this.status,
  });
  final String requestId;
  final String status;
  factory DocumentSubmissionReceipt.fromJson(R3Json j) =>
      DocumentSubmissionReceipt(
        requestId: _s(j, 'requestId'),
        status: _s(j, 'status'),
      );
  @override
  R3Json toJson() => {'requestId': requestId, 'status': status};
}

/// Delivery status reported by an immutable `create_document` receipt.
///
/// A newly created document always lands in the owner's private library and
/// card ([library]). When the request named a conversation target, the
/// receipt records [pendingApproval]: sending it there is a separate owner
/// approval with its own delivery receipt, never implied by generation.
abstract final class DocumentDeliveryState {
  static const String library = 'library';
  static const String pendingApproval = 'pending_delivery_approval';
  static const String delivered = 'delivered';
}

final class DocumentReceipt extends R3Payload {
  const DocumentReceipt({
    required this.artifactId,
    required this.version,
    required this.bytes,
    required this.digest,
    required this.previewRef,
    required this.delivery,
  });
  final String artifactId;
  final int version;
  final int bytes;
  final String digest;
  final String previewRef;
  final String delivery;
  factory DocumentReceipt.fromJson(R3Json j) => DocumentReceipt(
    artifactId: _s(j, 'artifactId'),
    version: _p(j, 'version'),
    bytes: _i(j, 'bytes'),
    digest: _s(j, 'digest'),
    previewRef: _s(j, 'previewRef'),
    delivery: _s(j, 'delivery'),
  );
  @override
  R3Json toJson() => {
    'artifactId': artifactId,
    'version': version,
    'bytes': bytes,
    'digest': digest,
    'previewRef': previewRef,
    'delivery': delivery,
  };
}

final class ServiceRequest extends R3Payload {
  const ServiceRequest({required this.desired, required this.account});
  final bool desired;
  final String account;
  factory ServiceRequest.fromJson(R3Json j) =>
      ServiceRequest(desired: _b(j, 'desired'), account: _s(j, 'account'));
  @override
  R3Json toJson() => {'desired': desired, 'account': account};
}

final class ServiceReceipt extends R3Payload {
  const ServiceReceipt({required this.generation, required this.enabled});
  final int generation;
  final bool enabled;
  factory ServiceReceipt.fromJson(R3Json j) => ServiceReceipt(
    generation: _p(j, 'generation'),
    enabled: _b(j, 'enabled'),
  );
  @override
  R3Json toJson() => {'generation': generation, 'enabled': enabled};
}

final class OpenUiRequest extends R3Payload {
  const OpenUiRequest({this.target});
  final String? target;
  factory OpenUiRequest.fromJson(R3Json j) =>
      OpenUiRequest(target: j['target'] == null ? null : _s(j, 'target'));
  @override
  R3Json toJson() => {if (target != null) 'target': target};
}

final class OpenUiReceipt extends R3Payload {
  const OpenUiReceipt({required this.open});
  final bool open;
  factory OpenUiReceipt.fromJson(R3Json j) =>
      OpenUiReceipt(open: _b(j, 'open'));
  @override
  R3Json toJson() => {'open': open};
}

final class LeaveUiRequest extends R3Payload {
  const LeaveUiRequest();
  factory LeaveUiRequest.fromJson(R3Json j) => LeaveUiRequest();
  @override
  R3Json toJson() => {};
}

final class LeaveUiReceipt extends R3Payload {
  const LeaveUiReceipt({required this.open});
  final bool open;
  factory LeaveUiReceipt.fromJson(R3Json j) =>
      LeaveUiReceipt(open: _b(j, 'open'));
  @override
  R3Json toJson() => {'open': open};
}

final class SessionRequest extends R3Payload {
  const SessionRequest({
    required this.binding,
    required this.cutoff,
    required this.revision,
  });
  final String binding;
  final int cutoff;
  final int revision;
  factory SessionRequest.fromJson(R3Json j) => SessionRequest(
    binding: _s(j, 'binding'),
    cutoff: _i(j, 'cutoff'),
    revision: _i(j, 'revision'),
  );
  @override
  R3Json toJson() => {
    'binding': binding,
    'cutoff': cutoff,
    'revision': revision,
  };
}

final class SessionReceipt extends R3Payload {
  const SessionReceipt({
    required this.sessionId,
    required this.generation,
    required this.expectedBoundary,
  });
  final String sessionId;
  final int generation;
  final int expectedBoundary;
  factory SessionReceipt.fromJson(R3Json j) => SessionReceipt(
    sessionId: _s(j, 'sessionId'),
    generation: _p(j, 'generation'),
    expectedBoundary: _i(j, 'expectedBoundary'),
  );
  @override
  R3Json toJson() => {
    'sessionId': sessionId,
    'generation': generation,
    'expectedBoundary': expectedBoundary,
  };
}

final class TurnRequest extends R3Payload {
  const TurnRequest({
    required this.source,
    required this.sessionId,
    required this.generation,
    required this.expectedBoundary,
    required this.result,
  });
  final String source;
  final String sessionId;
  final int generation;
  final int expectedBoundary;
  final R3Json result;
  factory TurnRequest.fromJson(R3Json j) => TurnRequest(
    source: _s(j, 'source'),
    sessionId: _s(j, 'sessionId'),
    generation: _p(j, 'generation'),
    expectedBoundary: _i(j, 'expectedBoundary'),
    result: _j(j, 'result'),
  );
  @override
  R3Json toJson() => {
    'source': source,
    'sessionId': sessionId,
    'generation': generation,
    'expectedBoundary': expectedBoundary,
    'result': result,
  };
}

final class TurnReceipt extends R3Payload {
  const TurnReceipt({required this.messages, required this.artifacts});
  final Map<String, String> messages;
  final Map<String, String> artifacts;
  factory TurnReceipt.fromJson(R3Json j) =>
      TurnReceipt(messages: _m(j, 'messages'), artifacts: _m(j, 'artifacts'));
  @override
  R3Json toJson() => {'messages': messages, 'artifacts': artifacts};
}
