import 'package:jingyu_core/jingyu_core.dart';

/// Typed view of the native R3/G1 official runtime layer.
///
/// Wire payloads come from `jingyu/official_runtime` (see
/// `OfficialRuntimeModels.kt`). Unknown additive fields are ignored; missing or
/// wrong-typed fields fail with [FormatException] instead of being guessed.
enum OfficialRuntimePhase {
  off,
  installing,
  starting,
  running,
  stopping,
  interrupted,
  failed;

  static OfficialRuntimePhase parse(String wire) {
    for (final value in values) {
      if (value.name == wire) return value;
    }
    throw FormatException('unknown official runtime phase: $wire');
  }
}

/// Close policy passed to `setEnabled(false, ...)`. Default saves progress;
/// [cancelTasks] cancels in-flight work before the engine stops.
enum OfficialCloseMode {
  saveProgress('save_progress'),
  cancelTasks('cancel_tasks');

  const OfficialCloseMode(this.wire);
  final String wire;
}

/// R3/G5: one real pending-approval reference reported by the native DSH port
/// (run id, original session, the approval object's maximum revision).
///
/// Optional additive field: an older native build reports only a count and this
/// list stays empty, so the N1 task row never gets a fabricated run id.
class OfficialPendingApprovalRef {
  const OfficialPendingApprovalRef({
    required this.runId,
    this.sessionId = '',
    required this.revision,
  });

  final String runId;
  final String sessionId;
  final int revision;
}

class OfficialRuntimeError {
  const OfficialRuntimeError({required this.code, required this.message});

  final String code;
  final String message;

  factory OfficialRuntimeError.fromMap(Map<String, Object?> map) =>
      OfficialRuntimeError(
        code: _string(map, 'code'),
        message: _string(map, 'message'),
      );
}

/// Evidence that the previous instance actually exited. A stop request is not a
/// stop: all seven resources must be released before the switch reports closed.
class OfficialExitEvidence {
  const OfficialExitEvidence({
    required this.serviceStopped,
    required this.notificationRemoved,
    required this.processExited,
    required this.subtasksDrained,
    required this.portClosed,
    required this.launchGrantRevoked,
    required this.pageReleased,
  });

  final bool serviceStopped;
  final bool notificationRemoved;
  final bool processExited;
  final bool subtasksDrained;
  final bool portClosed;
  final bool launchGrantRevoked;
  final bool pageReleased;

  bool get complete =>
      serviceStopped &&
      notificationRemoved &&
      processExited &&
      subtasksDrained &&
      portClosed &&
      launchGrantRevoked &&
      pageReleased;

  /// Still-held resources in a stable display order.
  List<String> get pending => <String>[
    if (!serviceStopped) 'service',
    if (!notificationRemoved) 'notification',
    if (!processExited) 'process',
    if (!subtasksDrained) 'subtasks',
    if (!portClosed) 'port',
    if (!launchGrantRevoked) 'launch_grant',
    if (!pageReleased) 'page',
  ];

  factory OfficialExitEvidence.fromMap(Map<String, Object?> map) =>
      OfficialExitEvidence(
        serviceStopped: _bool(map, 'serviceStopped'),
        notificationRemoved: _bool(map, 'notificationRemoved'),
        processExited: _bool(map, 'processExited'),
        subtasksDrained: _bool(map, 'subtasksDrained'),
        portClosed: _bool(map, 'portClosed'),
        launchGrantRevoked: _bool(map, 'launchGrantRevoked'),
        pageReleased: _bool(map, 'pageReleased'),
      );
}

class OfficialRuntimeStatus {
  const OfficialRuntimeStatus({
    required this.phase,
    required this.desiredEnabled,
    required this.account,
    required this.generation,
    required this.activeGeneration,
    required this.installedVersion,
    required this.baseUrl,
    required this.launchToken,
    required this.pageOpen,
    required this.pageTarget,
    required this.error,
    required this.exitEvidence,
    required this.stopTimedOut,
    required this.installProgress,
    required this.runningTasks,
    required this.pendingApprovals,
    required this.queuedTasks,
    required this.updatedAtMs,
    this.pendingApprovalRefs = const <OfficialPendingApprovalRef>[],
    this.standaloneHomeSupported = false,
    this.standaloneHomeDataIsolated = false,
  });

  final OfficialRuntimePhase phase;
  final bool desiredEnabled;
  final String? account;

  /// Last allocated run generation.
  final int generation;

  /// Generation of the current instance (installing/starting/running/stopping).
  final int? activeGeneration;
  final String? installedVersion;

  /// In-memory launch origin of the current instance; never persisted.
  final String? baseUrl;

  /// In-memory launch grant; never persisted or logged.
  final String? launchToken;
  final bool pageOpen;
  final String? pageTarget;
  final OfficialRuntimeError? error;
  final OfficialExitEvidence? exitEvidence;
  final bool stopTimedOut;
  final double? installProgress;
  final int runningTasks;
  final int pendingApprovals;
  final int queuedTasks;
  final int updatedAtMs;

  /// R3/G5: real pending-approval references; empty when the native port does
  /// not report them (count only).
  final List<OfficialPendingApprovalRef> pendingApprovalRefs;

  /// Explicit private-driver declarations. Older/public payloads omit the
  /// additive `capabilities` object and therefore remain unsupported.
  final bool standaloneHomeSupported;
  final bool standaloneHomeDataIsolated;

  /// B1 `ServiceReceipt`: active until verified exit (`stopping` is still active).
  ServiceReceipt get receipt => ServiceReceipt(
    generation: activeGeneration ?? generation,
    enabled:
        phase == OfficialRuntimePhase.running ||
        phase == OfficialRuntimePhase.stopping,
  );

  factory OfficialRuntimeStatus.fromMap(Map<String, Object?> map) {
    final error = map['error'];
    final evidence = map['exitEvidence'];
    final rawCapabilities = map['capabilities'];
    final capabilities = rawCapabilities == null
        ? const <String, Object?>{}
        : _map(rawCapabilities, 'capabilities');
    return OfficialRuntimeStatus(
      phase: OfficialRuntimePhase.parse(_string(map, 'phase')),
      desiredEnabled: _bool(map, 'desiredEnabled'),
      account: _optionalString(map, 'account'),
      generation: _int(map, 'generation'),
      activeGeneration: _optionalInt(map, 'activeGeneration'),
      installedVersion: _optionalString(map, 'installedVersion'),
      baseUrl: _optionalString(map, 'baseUrl'),
      launchToken: _optionalString(map, 'launchToken'),
      pageOpen: _bool(map, 'pageOpen'),
      pageTarget: _optionalString(map, 'pageTarget'),
      error: error == null
          ? null
          : OfficialRuntimeError.fromMap(_map(error, 'error')),
      exitEvidence: evidence == null
          ? null
          : OfficialExitEvidence.fromMap(_map(evidence, 'exitEvidence')),
      stopTimedOut: _bool(map, 'stopTimedOut'),
      installProgress: _optionalDouble(map, 'installProgress'),
      runningTasks: _int(map, 'runningTasks'),
      pendingApprovals: _int(map, 'pendingApprovals'),
      queuedTasks: _int(map, 'queuedTasks'),
      updatedAtMs: _int(map, 'updatedAtMs'),
      pendingApprovalRefs: _approvalRefs(map['pendingApprovalRefs']),
      standaloneHomeSupported: _capabilityBool(capabilities, 'standaloneHome'),
      standaloneHomeDataIsolated:
          _capabilityBool(capabilities, 'standaloneHomeIsolation'),
    );
  }
}

bool _capabilityBool(Map<String, Object?> map, String key) {
  final value = map[key];
  if (value == null) return false;
  if (value is! bool) throw FormatException('capabilities.$key must be a boolean');
  return value;
}

/// Additive optional field: missing/null is empty, a non-list fails closed and
/// malformed entries are skipped instead of being guessed into ids.
List<OfficialPendingApprovalRef> _approvalRefs(Object? value) {
  if (value == null) return const <OfficialPendingApprovalRef>[];
  if (value is! List) {
    throw const FormatException('pendingApprovalRefs must be a list');
  }
  final refs = <OfficialPendingApprovalRef>[];
  for (final entry in value) {
    if (entry is! Map) continue;
    final runId = entry['runId'];
    final revision = entry['revision'];
    if (runId is! String || runId.isEmpty || revision is! int) continue;
    final sessionId = entry['sessionId'];
    refs.add(
      OfficialPendingApprovalRef(
        runId: runId,
        sessionId: sessionId is String ? sessionId : '',
        revision: revision,
      ),
    );
  }
  return List<OfficialPendingApprovalRef>.unmodifiable(refs);
}

/// Typed failure from the official runtime channel.
class OfficialRuntimeException implements Exception {
  const OfficialRuntimeException(this.code, this.message);

  final String code;
  final String message;

  @override
  String toString() => 'OfficialRuntimeException($code): $message';
}

Map<String, Object?> _map(Object? value, String name) {
  if (value is! Map) throw FormatException('$name must be an object');
  final out = <String, Object?>{};
  for (final entry in value.entries) {
    final key = entry.key;
    if (key is! String) throw FormatException('$name keys must be strings');
    out[key] = entry.value;
  }
  return out;
}

String _string(Map<String, Object?> map, String key) {
  final value = map[key];
  if (value is! String) throw FormatException('$key must be a string');
  return value;
}

String? _optionalString(Map<String, Object?> map, String key) {
  final value = map[key];
  if (value == null) return null;
  if (value is! String) throw FormatException('$key must be a string or null');
  return value;
}

bool _bool(Map<String, Object?> map, String key) {
  final value = map[key];
  if (value is! bool) throw FormatException('$key must be a boolean');
  return value;
}

int _int(Map<String, Object?> map, String key) {
  final value = map[key];
  if (value is! int) throw FormatException('$key must be an integer');
  return value;
}

int? _optionalInt(Map<String, Object?> map, String key) {
  final value = map[key];
  if (value == null) return null;
  if (value is! int) throw FormatException('$key must be an integer or null');
  return value;
}

double? _optionalDouble(Map<String, Object?> map, String key) {
  final value = map[key];
  if (value == null) return null;
  if (value is! num) throw FormatException('$key must be a number or null');
  return value.toDouble();
}
