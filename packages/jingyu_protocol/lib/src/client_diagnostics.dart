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

  /// Fields retained in the device-local journal. [atMs] is deliberately
  /// excluded from the upload contract and is never sent to a host.
  static const _localKeys = {
    'atMs',
    'module',
    'code',
    'version',
    'elapsedMs',
    'location',
  };
  static const _uploadKeys = {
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

  /// The authenticated host receives only the five approved diagnostic
  /// fields. The local event time remains in the device journal for expiry and
  /// duplicate suppression and is never encoded into an upload field.
  Map<String, Object> toUploadJson() => {
    'module': module,
    'code': code,
    'version': version,
    'elapsedMs': ?elapsedMs,
    'location': ?location,
  };

  /// Reject the entire local event when a field is unknown or malformed.
  static ClientDiagnosticEvent? tryParse(Object? json) {
    return _parse(
      json,
      keys: _localKeys,
      atMs: json is Map ? json['atMs'] : null,
    );
  }

  /// Parses the five-field host upload contract and assigns the host's
  /// receipt time locally. A client-supplied [atMs] field is rejected as an
  /// unknown field, so older clients cannot smuggle a local timestamp into the
  /// host store.
  static ClientDiagnosticEvent? tryParseUpload(
    Object? json, {
    required int atMs,
  }) {
    return _parse(json, keys: _uploadKeys, atMs: atMs);
  }

  static ClientDiagnosticEvent? _parse(
    Object? json, {
    required Set<String> keys,
    required Object? atMs,
  }) {
    if (json is! Map || json.keys.any((key) => !keys.contains(key))) {
      return null;
    }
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
