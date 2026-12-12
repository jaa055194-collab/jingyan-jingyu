import 'dart:convert';
import 'dart:io';

import 'package:flutter_agent_harness/flutter_agent_harness.dart'
    show mcpToolName;

import '../security/url_guard.dart';

final class AgentMcpServer {
  AgentMcpServer._(this.name, this.endpoint, List<String> tools)
    : allowedTools = List.unmodifiable(tools);

  final String name;
  final Uri endpoint;
  final List<String> allowedTools;
}

/// The operator, not server annotations, attests these tools are read-only.
final class AgentMcpAllowlist {
  const AgentMcpAllowlist.empty() : servers = const [];
  AgentMcpAllowlist._(List<AgentMcpServer> servers)
    : servers = List.unmodifiable(servers);

  final List<AgentMcpServer> servers;
  bool get isEmpty => servers.isEmpty;

  static final _serverName = RegExp(r'^[a-z0-9][a-z0-9_-]{0,31}$');
  static final _toolName = RegExp(r'^[A-Za-z0-9_-]{1,64}$');

  static Future<AgentMcpAllowlist> load({
    required String? path,
    UrlGuard? urlGuard,
  }) async {
    const empty = AgentMcpAllowlist.empty();
    if (path == null || path.isEmpty) return empty;
    try {
      final file = File(path);
      if (!file.isAbsolute ||
          !await file.exists() ||
          await file.length() > 65536) {
        return empty;
      }
      final Object? raw = jsonDecode(await file.readAsString());
      if (raw is! Map<String, dynamic> || raw.length != 1) return empty;
      final entries = raw['servers'];
      if (entries is! List || entries.isEmpty || entries.length > 4) {
        return empty;
      }
      final servers = <AgentMcpServer>[];
      final names = <String>{};
      final registered = <String>{};
      for (final entry in entries) {
        if (entry is! Map<String, dynamic> || entry.length != 3) return empty;
        final name = entry['name'];
        final endpoint = entry['endpoint'];
        final tools = entry['allowedTools'];
        if (name is! String ||
            !_serverName.hasMatch(name) ||
            !names.add(name) ||
            endpoint is! String ||
            !_validEndpoint(endpoint) ||
            tools is! List ||
            tools.isEmpty ||
            tools.length > 10) {
          return empty;
        }
        final allowed = <String>[];
        for (final tool in tools) {
          // The harness clamps names to 64 characters. Never let two grants
          // alias the same registered name, even across different servers.
          if (tool is! String ||
              !_toolName.hasMatch(tool) ||
              !registered.add(mcpToolName(name, tool)) ||
              registered.length > 20) {
            return empty;
          }
          allowed.add(tool);
        }
        servers.add(AgentMcpServer._(name, Uri.parse(endpoint), allowed));
      }
      final guard = urlGuard ?? UrlGuard();
      final checks = await Future.wait(
        servers.map((server) => guard.check(server.endpoint.toString())),
      ).timeout(const Duration(seconds: 15));
      if (checks.any((check) => check.isErr)) return empty;
      return AgentMcpAllowlist._(servers);
    } catch (_) {
      return empty;
    }
  }

  static bool _validEndpoint(String raw) {
    final uri = Uri.tryParse(raw);
    if (uri == null ||
        uri.scheme != 'https' ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment ||
        uri.port < 1 ||
        uri.port > 65535 ||
        uri.authority.contains('@') ||
        RegExp(r'^[A-Za-z]+://[^/]*@').hasMatch(raw) ||
        RegExp(r'[\x00-\x20\x7f\\]').hasMatch(raw)) {
      return false;
    }
    final host = uri.host.toLowerCase().replaceFirst(RegExp(r'\.+$'), '');
    return host.isNotEmpty &&
        host != 'localhost' &&
        !host.endsWith('.localhost') &&
        InternetAddress.tryParse(host) == null &&
        !RegExp(r'^[0-9.]+$').hasMatch(host);
  }
}
