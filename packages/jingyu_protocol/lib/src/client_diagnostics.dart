/// Closed vocabulary shared by local collection and host ingestion. No free
/// text, stack traces, identifiers, arbitrary metadata or file names.
final class ClientDiagnosticEvent {
  const ClientDiagnosticEvent({
    required this.atMs,
    required this.module,
    required this.code,
    required this.version,
    this.elapsedMs,
    this.location,
  });

  static const maxEvents = 50;
  static const maxBodyBytes = 16 * 1024;
  static const maxElapsedMs = 86400000;
  static const modules = {'app', 'network', 'flutter'};
  static const codes = {
    'startup',
    'ready',
    'init_failed',
    'framework_error',
    'unhandled_error',
    'timeout',
    'transport_error',
    'server_error',
  };
  static const locations = {
    'bootstrap',
    'framework',
    'dispatcher',
    'chat',
    'settings',
    'world',
    'official_agent',
    'network',
    'runtime',
    'other',
  };
  static const _keys = {
    'atMs',
    'module',
    'code',
    'version',
    'elapsedMs',
    'location',
  };
  static final _version = RegExp(
    r'^[0-9]{1,5}\.[0-9]{1,5}\.[0-9]{1,5}\+[0-9]{1,10}$',
  );

  final int atMs;
  final String module;
  final String code;
  final String version;
  final int? elapsedMs;
  final String? location;

  Map<String, Object> toJson() => {
    'atMs': atMs,
    'module': module,
    'code': code,
    'version': version,
    'elapsedMs': ?elapsedMs,
    'location': ?location,
  };

  /// Reject the entire event when a field is unknown or malformed. Host
  /// clock-skew and retention checks are applied at the ingestion boundary.
  static ClientDiagnosticEvent? tryParse(Object? json) {
    if (json is! Map || json.keys.any((key) => !_keys.contains(key))) {
      return null;
    }
    final atMs = json['atMs'];
    final module = json['module'];
    final code = json['code'];
    final version = json['version'];
    final elapsed = json['elapsedMs'];
    final location = json['location'];
    if (atMs is! int ||
        atMs < 0 ||
        module is! String ||
        !modules.contains(module) ||
        code is! String ||
        !codes.contains(code) ||
        version is! String ||
        !_version.hasMatch(version) ||
        (json.containsKey('elapsedMs') &&
            (elapsed is! int || elapsed < 0 || elapsed > maxElapsedMs)) ||
        (json.containsKey('location') &&
            (location is! String || !locations.contains(location)))) {
      return null;
    }
    return ClientDiagnosticEvent(
      atMs: atMs,
      module: module,
      code: code,
      version: version,
      elapsedMs: elapsed as int?,
      location: location as String?,
    );
  }
}
