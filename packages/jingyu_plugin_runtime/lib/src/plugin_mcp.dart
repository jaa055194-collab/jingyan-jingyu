/// Pure-Dart Model Context Protocol client and plugin tool registry.
///
/// This module performs no platform IO. Callers inject an [McpTransport]. The
/// separate `plugin_mcp_io.dart` entry point provides bounded process and HTTP
/// adapters. Server metadata and tool schemas are untrusted data, never policy.
library;

import 'dart:async';
import 'dart:convert';

import 'package:jingyu_client_kit/jingyu_client_kit.dart';

import 'plugin_loader.dart';

const String mcpProtocolVersion = '2025-06-18';
const int _maxConfigBytes = 64 * 1024;
const int _maxJsonDepth = 32;
const int _maxJsonStringLength = 64 * 1024;

final RegExp _serverNamePattern = RegExp(r'^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$');
final RegExp _toolNamePattern = RegExp(r'^[A-Za-z0-9][A-Za-z0-9_-]{0,127}$');
final RegExp _environmentNamePattern = RegExp(r'^[A-Za-z_][A-Za-z0-9_]*$');

enum McpTransportKind { stdio, streamableHttp }

enum McpIssueCode {
  invalidConfig,
  invalidParams,
  permissionDenied,
  networkDenied,
  processDenied,
  unsupportedPlatform,
  malformedResponse,
  remoteError,
  timeout,
  tooLarge,
  limitExceeded,
  conflict,
  unknownTool,
  closed,
  httpFailure,
  transport,
}

/// A content-free diagnostic. Neither server-supplied text nor configuration
/// values are included in [message] or [toString].
final class McpException implements Exception {
  const McpException(this.code, this.message);

  final McpIssueCode code;
  final String message;

  @override
  String toString() => 'MCP ${code.name}: $message';
}

const McpException _invalidConfig = McpException(
  McpIssueCode.invalidConfig,
  'MCP declarative config is invalid',
);
const McpException _malformedResponse = McpException(
  McpIssueCode.malformedResponse,
  'MCP server returned an invalid response',
);
const McpException _closedError = McpException(
  McpIssueCode.closed,
  'MCP client or registry is closed',
);

sealed class McpServerConfig {
  const McpServerConfig._(this.name, this.kind);

  factory McpServerConfig.fromJson(String name, Map<String, Object?> json) {
    _validateServerName(name);
    final type = json['type'];
    if (type == 'stdio') {
      _checkKeys(json, const <String>{
        'type',
        'command',
        'args',
        'env',
        'workingDirectory',
      });
      final executable = json['command'];
      if (executable is! String ||
          !_isAbsoluteProcessPath(executable) ||
          _isBatchExecutable(executable) ||
          executable.length > 4096 ||
          executable.contains('\u0000')) {
        throw _invalidConfig;
      }
      final workingDirectory = json['workingDirectory'];
      if (workingDirectory is! String ||
          !_isAbsoluteProcessPath(workingDirectory) ||
          workingDirectory.length > 4096 ||
          workingDirectory.contains('\u0000')) {
        throw _invalidConfig;
      }
      final arguments = _stringList(
        json['args'] ?? const <Object?>[],
        maxCount: 64,
        maxLength: 4096,
      );
      final environment = _stringMap(
        json['env'] ?? const <String, String>{},
        maxCount: 64,
        environmentNames: true,
      );
      return McpStdioConfig._(
        name: name,
        executable: executable,
        arguments: arguments,
        environment: environment,
        workingDirectory: workingDirectory,
      );
    }
    if (type == 'streamable-http') {
      _checkKeys(json, const <String>{'type', 'url'});
      final rawUri = json['url'];
      if (rawUri is! String || rawUri.isEmpty || rawUri.length > 4096) {
        throw _invalidConfig;
      }
      final Uri uri;
      try {
        uri = Uri.parse(rawUri);
      } on Object {
        throw _invalidConfig;
      }
      if ((uri.scheme != 'http' && uri.scheme != 'https') ||
          uri.host.isEmpty ||
          uri.userInfo.isNotEmpty ||
          uri.hasFragment) {
        throw _invalidConfig;
      }
      return McpHttpConfig._(name: name, uri: uri);
    }
    throw _invalidConfig;
  }

  final String name;
  final McpTransportKind kind;
}

final class McpStdioConfig extends McpServerConfig {
  const McpStdioConfig._({
    required String name,
    required this.executable,
    required this.arguments,
    required this.environment,
    required this.workingDirectory,
  }) : super._(name, McpTransportKind.stdio);

  final String executable;
  final List<String> arguments;
  final Map<String, String> environment;
  final String workingDirectory;
}

final class McpHttpConfig extends McpServerConfig {
  const McpHttpConfig._({required String name, required this.uri})
    : super._(name, McpTransportKind.streamableHttp);

  final Uri uri;
}

/// Strictly loads the single JSON entry of a declarative plugin.
///
/// The top-level shape is `{ "mcpServers": { name: serverConfig } }`. Unknown
/// fields, implicit transports, oversized values and unsafe names are rejected.
List<McpServerConfig> parseDeclarativeMcpConfig({
  required LoadedPluginEntry entry,
  required Map<String, List<int>> files,
}) {
  final path = entry.entry;
  if (entry.runtime != PluginRuntime.declarative ||
      path == null ||
      path.isEmpty) {
    throw _invalidConfig;
  }
  final bytes = files[path];
  if (bytes == null || bytes.isEmpty || bytes.length > _maxConfigBytes) {
    throw _invalidConfig;
  }
  final String source;
  try {
    source = utf8.decode(bytes);
  } on Object {
    throw _invalidConfig;
  }
  _checkConfigNesting(source);
  final Object? decoded;
  try {
    decoded = jsonDecode(source);
  } on Object {
    throw _invalidConfig;
  }
  final root = _object(decoded, _invalidConfig);
  _checkKeys(root, const <String>{'mcpServers'});
  final rawServers = root['mcpServers'];
  if (rawServers is! Map<Object?, Object?>) throw _invalidConfig;
  final servers = _object(rawServers, _invalidConfig);
  if (servers.isEmpty || servers.length > 16) throw _invalidConfig;
  final result = <McpServerConfig>[];
  final normalizedNames = <String>{};
  for (final raw in servers.entries) {
    if (!normalizedNames.add(raw.key.toLowerCase())) throw _invalidConfig;
    result.add(
      McpServerConfig.fromJson(raw.key, _object(raw.value, _invalidConfig)),
    );
  }
  return List<McpServerConfig>.unmodifiable(result);
}

/// One exact, high-risk host-approved process launch.
///
/// [executable], the complete [arguments] vector, explicit [environment], and
/// host-approved absolute [workingDirectory] must all match. In particular,
/// approving an interpreter does not approve arbitrary scripts or arguments.
/// No parent environment or shell is implied. This is not a cryptographic file
/// identity or symlink guarantee.
final class McpAllowedProcess {
  const McpAllowedProcess({
    required this.executable,
    required this.workingDirectory,
    this.arguments = const <String>[],
    this.environment = const <String, String>{},
  });

  final String executable;
  final String workingDirectory;
  final List<String> arguments;
  final Map<String, String> environment;
}

/// Host authorization for MCP, separate from the plugin's declared scopes.
///
/// `mcp` is required for every config. Stdio additionally requires the
/// high-risk `process.spawn` scope in both the entry and this grant set, plus
/// an exact [allowedProcesses] match. HTTP requires `network: host-gateway`;
/// the IO adapter separately requires a URL guard on every request.
final class McpSecurityPolicy {
  const McpSecurityPolicy({
    this.grantedPermissions = const <String>{},
    this.allowedProcesses = const <McpAllowedProcess>[],
  });

  final Set<String> grantedPermissions;
  final List<McpAllowedProcess> allowedProcesses;

  void authorize(LoadedPluginEntry entry, McpServerConfig config) {
    if (entry.runtime != PluginRuntime.declarative ||
        !entry.permissions.contains('mcp') ||
        !grantedPermissions.contains('mcp')) {
      throw const McpException(
        McpIssueCode.permissionDenied,
        'MCP permission is not declared and granted',
      );
    }
    switch (config) {
      case McpHttpConfig():
        if (entry.network != 'host-gateway') {
          throw const McpException(
            McpIssueCode.networkDenied,
            'MCP HTTP requires host-gateway network policy',
          );
        }
      case McpStdioConfig(
        executable: final executable,
        arguments: final arguments,
        environment: final environment,
        workingDirectory: final workingDirectory,
      ):
        if (!entry.permissions.contains('process.spawn') ||
            !grantedPermissions.contains('process.spawn')) {
          throw const McpException(
            McpIssueCode.permissionDenied,
            'MCP process permission is not declared and granted',
          );
        }
        final allowed = allowedProcesses.any(
          (candidate) =>
              candidate.executable == executable &&
              candidate.workingDirectory == workingDirectory &&
              _listEquals(candidate.arguments, arguments) &&
              _mapEquals(candidate.environment, environment),
        );
        if (!allowed) {
          throw const McpException(
            McpIssueCode.processDenied,
            'MCP process launch is not exactly allowlisted',
          );
        }
    }
  }
}

abstract interface class McpTransport {
  Future<Map<String, Object?>> request(
    String method,
    Map<String, Object?> params, {
    required Duration timeout,
  });

  Future<void> notify(
    String method,
    Map<String, Object?> params, {
    required Duration timeout,
  });

  Future<void> close();
}

typedef McpTransportFactory =
    Future<McpTransport> Function(McpServerConfig config);

final class McpClientLimits {
  const McpClientLimits({
    this.requestTimeout = const Duration(seconds: 10),
    this.maxToolPages = 32,
    this.maxTools = 256,
  });

  final Duration requestTimeout;
  final int maxToolPages;
  final int maxTools;
}

final class McpTool {
  const McpTool._({
    required this.serverName,
    required this.name,
    required this.qualifiedName,
    required this.description,
    required this.inputSchema,
  });

  final String serverName;
  final String name;
  final String qualifiedName;
  final String? description;

  /// Untrusted JSON schema, exposed as a deeply immutable value.
  final Map<String, Object?> inputSchema;
}

final class McpClient {
  McpClient._(
    this.config,
    this._transport,
    this.limits,
    this._entry,
    this._policy,
  );

  final McpServerConfig config;
  final McpTransport _transport;
  final McpClientLimits limits;
  final LoadedPluginEntry _entry;
  final McpSecurityPolicy _policy;
  bool _closed = false;
  bool _toolsCapability = false;
  List<McpTool>? _tools;

  static Future<McpClient> connect({
    required LoadedPluginEntry entry,
    required McpServerConfig config,
    required McpSecurityPolicy policy,
    required McpTransportFactory transportFactory,
    McpClientLimits limits = const McpClientLimits(),
  }) async {
    policy.authorize(entry, config);
    if (limits.requestTimeout <= Duration.zero ||
        limits.maxToolPages <= 0 ||
        limits.maxTools <= 0) {
      throw const McpException(
        McpIssueCode.invalidParams,
        'MCP client limits must be positive',
      );
    }
    final McpTransport transport;
    try {
      final factoryFuture = transportFactory(config);
      var timedOut = false;
      unawaited(
        factoryFuture.then<void>((lateTransport) {
          if (!timedOut) return;
          unawaited(
            Future<void>.sync(
              lateTransport.close,
            ).timeout(limits.requestTimeout).catchError((Object _) {}),
          );
        }, onError: (Object _, StackTrace _) {}),
      );
      try {
        transport = await factoryFuture.timeout(limits.requestTimeout);
      } on TimeoutException {
        timedOut = true;
        throw const McpException(
          McpIssueCode.timeout,
          'MCP transport creation timed out',
        );
      }
    } on McpException {
      rethrow;
    } on Object {
      throw const McpException(
        McpIssueCode.transport,
        'MCP transport creation failed',
      );
    }
    final client = McpClient._(config, transport, limits, entry, policy);
    try {
      final result = await client._request('initialize', <String, Object?>{
        'protocolVersion': mcpProtocolVersion,
        'capabilities': <String, Object?>{},
        'clientInfo': <String, Object?>{
          'name': 'jingyu-plugin-runtime',
          'version': '0.1.0',
        },
      });
      final capabilities = result['capabilities'];
      final serverInfo = result['serverInfo'];
      final serverName = serverInfo is Map<String, Object?>
          ? serverInfo['name']
          : null;
      final serverVersion = serverInfo is Map<String, Object?>
          ? serverInfo['version']
          : null;
      if (result['protocolVersion'] != mcpProtocolVersion ||
          capabilities is! Map<String, Object?> ||
          serverInfo is! Map<String, Object?> ||
          serverName is! String ||
          serverName.isEmpty ||
          serverVersion is! String ||
          serverVersion.isEmpty ||
          (result.containsKey('instructions') &&
              result['instructions'] is! String) ||
          (capabilities.containsKey('tools') &&
              capabilities['tools'] is! Map<String, Object?>)) {
        throw _malformedResponse;
      }
      client._toolsCapability = capabilities['tools'] is Map<String, Object?>;
      await client._notify(
        'notifications/initialized',
        const <String, Object?>{},
      );
      return client;
    } on Object {
      client._closed = true;
      try {
        await transport.close().timeout(limits.requestTimeout);
      } on Object {
        // Preserve the content-free initialization failure.
      }
      rethrow;
    }
  }

  Future<List<McpTool>> listTools() async {
    _ensureOpen();
    _policy.authorize(_entry, config);
    final cached = _tools;
    if (cached != null) return cached;
    if (!_toolsCapability) {
      final empty = List<McpTool>.unmodifiable(const <McpTool>[]);
      _tools = empty;
      return empty;
    }
    final tools = <McpTool>[];
    final normalizedNames = <String>{};
    final seenCursors = <String>{};
    String? cursor;
    var finished = false;
    for (var page = 0; page < limits.maxToolPages && !finished; page++) {
      final result = await _request('tools/list', <String, Object?>{
        'cursor': ?cursor,
      });
      final rawTools = result['tools'];
      if (rawTools is! List<Object?>) throw _malformedResponse;
      for (final rawTool in rawTools) {
        if (rawTool is! Map<String, Object?>) throw _malformedResponse;
        final name = rawTool['name'];
        final description = rawTool['description'];
        final inputSchema = rawTool['inputSchema'];
        if (name is! String ||
            !_validToolName(name) ||
            (description != null && description is! String) ||
            inputSchema is! Map<String, Object?>) {
          throw _malformedResponse;
        }
        if (tools.length >= limits.maxTools) {
          throw const McpException(
            McpIssueCode.limitExceeded,
            'MCP tool count exceeds its configured limit',
          );
        }
        if (!normalizedNames.add(name.toLowerCase())) {
          throw _malformedResponse;
        }
        tools.add(
          McpTool._(
            serverName: config.name,
            name: name,
            qualifiedName: 'mcp__${config.name}__$name',
            description: description as String?,
            inputSchema: inputSchema,
          ),
        );
      }
      final next = result['nextCursor'];
      if (next == null) {
        finished = true;
      } else {
        if (next is! String ||
            next.isEmpty ||
            next.length > 4096 ||
            !seenCursors.add(next)) {
          throw _malformedResponse;
        }
        cursor = next;
      }
    }
    if (!finished) {
      throw const McpException(
        McpIssueCode.limitExceeded,
        'MCP tool pagination exceeds its configured limit',
      );
    }
    final frozen = List<McpTool>.unmodifiable(tools);
    _tools = frozen;
    return frozen;
  }

  Future<Map<String, Object?>> callTool(
    String name,
    Map<String, Object?> arguments,
  ) async {
    _ensureOpen();
    _policy.authorize(_entry, config);
    if (!_toolsCapability) {
      throw const McpException(
        McpIssueCode.unknownTool,
        'MCP server did not negotiate tool capability',
      );
    }
    if (!_validToolName(name)) {
      throw const McpException(
        McpIssueCode.invalidParams,
        'MCP tool name or arguments are invalid',
      );
    }
    final frozenArguments = _freezeJson(
      arguments,
      0,
      McpIssueCode.invalidParams,
    );
    return _request('tools/call', <String, Object?>{
      'name': name,
      'arguments': frozenArguments,
    });
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    try {
      await _transport.close().timeout(limits.requestTimeout);
    } on TimeoutException {
      throw const McpException(McpIssueCode.timeout, 'MCP close timed out');
    } on McpException {
      rethrow;
    } on Object {
      throw const McpException(
        McpIssueCode.transport,
        'MCP transport close failed',
      );
    }
  }

  Future<Map<String, Object?>> _request(
    String method,
    Map<String, Object?> params,
  ) async {
    _ensureOpen();
    try {
      final result = await _transport
          .request(method, params, timeout: limits.requestTimeout)
          .timeout(limits.requestTimeout);
      return _freezeJson(result, 0, McpIssueCode.malformedResponse)
          as Map<String, Object?>;
    } on TimeoutException {
      throw const McpException(McpIssueCode.timeout, 'MCP request timed out');
    } on McpException {
      rethrow;
    } on Object {
      throw const McpException(
        McpIssueCode.transport,
        'MCP transport request failed',
      );
    }
  }

  Future<void> _notify(String method, Map<String, Object?> params) async {
    _ensureOpen();
    try {
      await _transport
          .notify(method, params, timeout: limits.requestTimeout)
          .timeout(limits.requestTimeout);
    } on TimeoutException {
      throw const McpException(
        McpIssueCode.timeout,
        'MCP notification timed out',
      );
    } on McpException {
      rethrow;
    } on Object {
      throw const McpException(
        McpIssueCode.transport,
        'MCP transport notification failed',
      );
    }
  }

  void _ensureOpen() {
    if (_closed) throw _closedError;
  }
}

/// An isolated registry of MCP tools; it does not itself expose tools to an
/// Agent. Integration with any host tool runner remains an explicit caller act.
final class McpToolRegistry {
  McpToolRegistry._(Set<String> reservedToolNames)
    : _reservedNames = <String>{
        for (final name in reservedToolNames) name.toLowerCase(),
      };

  final Set<String> _reservedNames;
  final Map<String, McpClient> _clients = <String, McpClient>{};
  final Map<String, McpTool> _tools = <String, McpTool>{};
  final Map<String, McpClient> _toolOwners = <String, McpClient>{};
  bool _closed = false;

  static Future<McpToolRegistry> connect({
    required LoadedPluginEntry entry,
    required List<McpServerConfig> configs,
    required McpSecurityPolicy policy,
    required McpTransportFactory transportFactory,
    McpClientLimits limits = const McpClientLimits(),
    Set<String> reservedToolNames = const <String>{},
  }) async {
    final registry = McpToolRegistry._(reservedToolNames);
    final normalizedConfigs = <String>{};
    for (final config in configs) {
      if (!normalizedConfigs.add(config.name.toLowerCase())) {
        throw const McpException(
          McpIssueCode.conflict,
          'MCP server names conflict',
        );
      }
    }
    try {
      for (final config in configs) {
        final client = await McpClient.connect(
          entry: entry,
          config: config,
          policy: policy,
          transportFactory: transportFactory,
          limits: limits,
        );
        registry._clients[config.name.toLowerCase()] = client;
        final discovered = await client.listTools();
        for (final tool in discovered) {
          final normalized = tool.qualifiedName.toLowerCase();
          if (registry._reservedNames.contains(normalized) ||
              registry._tools.containsKey(normalized)) {
            throw const McpException(
              McpIssueCode.conflict,
              'MCP tool name conflicts with an existing registration',
            );
          }
          registry._tools[normalized] = tool;
          registry._toolOwners[normalized] = client;
        }
      }
      return registry;
    } on Object {
      for (final client in registry._clients.values) {
        try {
          await client.close();
        } on Object {
          // Roll back every client, preserving the original registration error.
        }
      }
      rethrow;
    }
  }

  List<McpTool> get tools {
    if (_closed) return const <McpTool>[];
    final result = _tools.values.toList()
      ..sort(
        (left, right) => left.qualifiedName.compareTo(right.qualifiedName),
      );
    return List<McpTool>.unmodifiable(result);
  }

  Future<Map<String, Object?>> call(
    String qualifiedName,
    Map<String, Object?> arguments,
  ) async {
    if (_closed) throw _closedError;
    final normalized = qualifiedName.toLowerCase();
    final tool = _tools[normalized];
    final client = _toolOwners[normalized];
    if (tool == null || client == null) {
      throw const McpException(
        McpIssueCode.unknownTool,
        'MCP tool is not registered',
      );
    }
    return client.callTool(tool.name, arguments);
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    final clients = _clients.values.toList();
    _clients.clear();
    _tools.clear();
    _toolOwners.clear();
    McpException? firstFailure;
    for (final client in clients) {
      try {
        await client.close();
      } on McpException catch (error) {
        firstFailure ??= error;
      } on Object {
        firstFailure ??= const McpException(
          McpIssueCode.transport,
          'MCP registry cleanup failed',
        );
      }
    }
    if (firstFailure != null) throw firstFailure;
  }
}

void _checkConfigNesting(String source) {
  var depth = 0;
  var inString = false;
  var escaped = false;
  for (final code in source.codeUnits) {
    if (inString) {
      if (escaped) {
        escaped = false;
      } else if (code == 0x5c) {
        escaped = true;
      } else if (code == 0x22) {
        inString = false;
      }
      continue;
    }
    if (code == 0x22) {
      inString = true;
    } else if (code == 0x7b || code == 0x5b) {
      depth++;
      if (depth > _maxJsonDepth) {
        throw const McpException(
          McpIssueCode.tooLarge,
          'MCP config exceeds its JSON nesting limit',
        );
      }
    } else if ((code == 0x7d || code == 0x5d) && depth > 0) {
      depth--;
    }
  }
}

bool _isAbsoluteProcessPath(String path) =>
    path.startsWith('/') ||
    path.startsWith(r'\\') ||
    RegExp(r'^[A-Za-z]:[\\/]').hasMatch(path);

bool _isBatchExecutable(String path) {
  final lower = path.toLowerCase();
  return lower.endsWith('.bat') || lower.endsWith('.cmd');
}

void _validateServerName(String name) {
  if (!_serverNamePattern.hasMatch(name) || name.contains('__')) {
    throw _invalidConfig;
  }
}

bool _validToolName(String name) =>
    _toolNamePattern.hasMatch(name) && !name.contains('__');

void _checkKeys(Map<String, Object?> json, Set<String> allowed) {
  for (final key in json.keys) {
    if (!allowed.contains(key)) throw _invalidConfig;
  }
}

Map<String, Object?> _object(Object? value, McpException error) {
  if (value is! Map<Object?, Object?>) throw error;
  final result = <String, Object?>{};
  for (final entry in value.entries) {
    final key = entry.key;
    if (key is! String) throw error;
    result[key] = entry.value;
  }
  return result;
}

List<String> _stringList(
  Object? value, {
  required int maxCount,
  required int maxLength,
}) {
  if (value is! List<Object?> || value.length > maxCount) {
    throw _invalidConfig;
  }
  final result = <String>[];
  for (final item in value) {
    if (item is! String || item.length > maxLength || item.contains('\u0000')) {
      throw _invalidConfig;
    }
    result.add(item);
  }
  return List<String>.unmodifiable(result);
}

Map<String, String> _stringMap(
  Object? value, {
  required int maxCount,
  required bool environmentNames,
}) {
  if (value is! Map<Object?, Object?> || value.length > maxCount) {
    throw _invalidConfig;
  }
  final result = <String, String>{};
  for (final entry in value.entries) {
    final key = entry.key;
    final item = entry.value;
    if (key is! String ||
        item is! String ||
        key.length > 256 ||
        item.length > 4096 ||
        key.contains('\u0000') ||
        item.contains('\u0000') ||
        (environmentNames && !_environmentNamePattern.hasMatch(key))) {
      throw _invalidConfig;
    }
    result[key] = item;
  }
  return Map<String, String>.unmodifiable(result);
}

Object? _freezeJson(Object? value, int depth, McpIssueCode code) {
  if (depth > _maxJsonDepth) {
    throw McpException(code, 'MCP JSON exceeds its nesting limit');
  }
  if (value == null || value is bool) return value;
  if (value is String) {
    if (value.length > _maxJsonStringLength) {
      throw McpException(code, 'MCP JSON string exceeds its length limit');
    }
    return value;
  }
  if (value is num) {
    if (!value.isFinite) {
      throw McpException(code, 'MCP JSON number is not finite');
    }
    return value;
  }
  if (value is List<Object?>) {
    return List<Object?>.unmodifiable(
      value.map((item) => _freezeJson(item, depth + 1, code)),
    );
  }
  if (value is Map<Object?, Object?>) {
    final result = <String, Object?>{};
    for (final entry in value.entries) {
      final key = entry.key;
      if (key is! String) {
        throw McpException(code, 'MCP JSON object keys must be strings');
      }
      result[key] = _freezeJson(entry.value, depth + 1, code);
    }
    return Map<String, Object?>.unmodifiable(result);
  }
  throw McpException(code, 'MCP value is not JSON');
}

bool _listEquals(List<String> left, List<String> right) {
  if (left.length != right.length) return false;
  for (var index = 0; index < left.length; index++) {
    if (left[index] != right[index]) return false;
  }
  return true;
}

bool _mapEquals(Map<String, String> left, Map<String, String> right) {
  if (left.length != right.length) return false;
  for (final entry in left.entries) {
    if (right[entry.key] != entry.value) return false;
  }
  return true;
}
