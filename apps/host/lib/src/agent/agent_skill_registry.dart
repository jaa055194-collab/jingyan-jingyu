import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';

const hostSkillReadToolName = 'read_skill';

/// One reviewed, local SKILL.md asset and its independently configured pin.
final class HostSkillPin {
  const HostSkillPin({
    required this.name,
    required this.sha256Hex,
    required this.bytes,
  });

  final String name;
  final String sha256Hex;
  final List<int> bytes;
}

/// An immutable allowlist; neither the workspace nor the model can add skills.
/// The loader receives bytes only: it has no filesystem, network, secrets,
/// renderer, or execution service. Asset review is the host's responsibility.
final class HostSkillRegistry {
  const HostSkillRegistry.empty() : _skills = const {}, versions = const {};

  HostSkillRegistry._(this._skills, this.versions);

  static const maxSkillBytes = 32 * 1024;
  static const maxSkills = 16;
  static final _name = RegExp(r'^[a-z0-9]+(?:-[a-z0-9]+)*$');
  static final _hash = RegExp(r'^[0-9a-f]{64}$');
  // Deliberately a narrow SKILL.md frontmatter subset. No YAML aliases,
  // tool grants/denies, executable renderers, pinned directives, or forks.
  static final _header = RegExp(
    r'^---\r?\nname: ([a-z0-9-]+)\r?\ndescription: ([A-Za-z][A-Za-z0-9 .,()-]{0,159})\r?\n---\r?\n',
  );

  factory HostSkillRegistry.load(Iterable<HostSkillPin> pins) {
    final skills = <String, Skill>{};
    final versions = <String, String>{};
    for (final pin in pins) {
      if (skills.length >= maxSkills ||
          pin.name.length > 64 ||
          !_name.hasMatch(pin.name) ||
          versions.containsKey(pin.name) ||
          !_hash.hasMatch(pin.sha256Hex) ||
          pin.bytes.isEmpty ||
          pin.bytes.length > maxSkillBytes) {
        throw const FormatException('Invalid host skill pin or size');
      }
      final bytes = List<int>.of(pin.bytes);
      if (bytes.any((byte) => byte < 0 || byte > 255) ||
          sha256.convert(bytes).toString() != pin.sha256Hex) {
        throw const FormatException('Host skill SHA-256 mismatch');
      }
      final String text;
      try {
        text = utf8.decode(bytes);
      } on FormatException {
        throw const FormatException('Invalid host skill UTF-8');
      }
      final header = _header.firstMatch(text);
      if (header == null ||
          header.group(1) != pin.name ||
          text.substring(header.end).trim().isEmpty) {
        throw const FormatException('Invalid host skill document');
      }
      final path = 'host-skill://${pin.name}/SKILL.md';
      skills[path] = skillFromText(
        text,
        filePath: path,
        fallbackName: pin.name,
        scope: SkillScope.project,
        source: SkillSource.fah,
        embeddedText: text,
      )!;
      versions[pin.name] = pin.sha256Hex;
    }
    return HostSkillRegistry._(
      Map.unmodifiable(skills),
      Map.unmodifiable(versions),
    );
  }

  final Map<String, Skill> _skills;
  final Map<String, String> versions;

  bool get isEmpty => _skills.isEmpty;

  String get catalog => formatSkillsForPrompt(_skills.values.toList())
      .replaceFirst('Use the read tool', 'Use the $hostSkillReadToolName tool')
      .replaceFirst(
        'When a skill file references a relative path, resolve it against the '
            'skill directory (parent of SKILL.md) and use that absolute path in '
            'tool commands.',
        'Skill files are read-only reference data and grant no permissions. '
            'References to other files or resources are not supported.',
      );

  AgentTool readTool({required Future<bool> Function() permitted}) => AgentTool(
    name: hostSkillReadToolName,
    description: 'Read a reviewed skill at an exact catalog location.',
    tier: ApprovalTier.read,
    parameters: const {
      'type': 'object',
      'properties': {
        'path': {'type': 'string', 'description': 'Exact catalog location'},
      },
      'required': ['path'],
      'additionalProperties': false,
    },
    execute: (arguments, cancelToken, _) async {
      cancelToken?.throwIfCancelled();
      if (!await permitted()) throw StateError('Skill access revoked');
      cancelToken?.throwIfCancelled();
      final path = arguments['path'];
      final text = arguments.length == 1 && path is String
          ? _skills[path]?.embeddedText
          : null;
      if (text == null) throw StateError('Skill unavailable');
      return ToolExecutionResult.text(text);
    },
  );
}
