/// R3/G3a `jingyu-persona` agent preset declaration.
///
/// The preset is a pure-Dart declaration of what the private DSH runtime must
/// do for 鲸言-owned official agent conversations: take over the whole system
/// prompt (`complete: true`, `interpolate: false`), suppress the DSH default
/// segments and the companion auto-memory, and allow only owner-authorized
/// recall evidence as memory source. The actual DSH preset row and provider
/// plugin stay in the private bundle; this library is the public contract the
/// final-request projector and verifier are built on.
///
/// [suppressionMarkers] are stable facts taken from DSH 0.3.0-rc.2
/// (`@deepseek-ai/dsh-system-prompt`, `dsh-harness-dev-context`,
/// `dsh-agent-instructions`, `dsh-time-context`, `dsh-web-app` presets) and
/// the private `dsh-go-bridge` companion preset. Evidence only ever reports the
/// short marker [SuppressionMarker.id]s, never the matched text.
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';

/// DSH default segments / companion injections the `jingyu-persona` preset
/// suppresses. The [id] is the stable short marker name used in evidence.
enum SuppressedDefault {
  harnessIdentity('harnessIdentity'),
  codingPrefix('codingPrefix'),
  harnessDevContext('harnessDevContext'),
  workspaceInstructions('workspaceInstructions'),
  dshTimeContext('dshTimeContext'),
  companionPersona('companionPersona'),
  companionRecall('companionRecall'),
  companionRemember('companionRemember');

  const SuppressedDefault(this.id);

  final String id;
}

/// One suppression marker: a stable short [id], the [suppressedDefault] it
/// belongs to, and the literal / regular-expression facts that identify it in
/// a request segment. [timeClock] marks the DSH time-context clock, the one
/// marker class also rejected when it shows up as an injected history turn.
final class SuppressionMarker {
  SuppressionMarker({
    required this.id,
    required this.suppressedDefault,
    this.literals = const <String>[],
    this.patterns = const <RegExp>[],
    this.timeClock = false,
    this.injectedFrame = false,
  });

  /// Short evidence id (e.g. `harnessIdentity`); never a matched text.
  final String id;
  final SuppressedDefault suppressedDefault;
  final List<String> literals;
  final List<RegExp> patterns;

  /// Whether this marker identifies the DSH `dsh-time-context` clock text.
  final bool timeClock;

  /// Whether this marker identifies the DSH injected `<system-reminder>`
  /// frame. Both clock text and the injected frame are rejected in history
  /// turns (a second clock / injected frame must never be replayed).
  final bool injectedFrame;

  bool matches(String text) {
    for (final literal in literals) {
      if (text.contains(literal)) return true;
    }
    for (final pattern in patterns) {
      if (pattern.hasMatch(text)) return true;
    }
    return false;
  }
}

/// Parsed view of one framed persona block.
final class PersonaBlockView {
  const PersonaBlockView({
    required this.version,
    required this.digest,
    required this.content,
    required this.header,
    required this.footer,
  });

  final int version;
  final String digest;

  /// The literal persona prompt between the frame lines.
  final String content;
  final String header;
  final String footer;

  /// Frame text only (header + footer) with the persona content removed, so
  /// callers can scan the frame without ever treating persona prose as an
  /// injection surface.
  String get frameOnly => '$header\n$footer';
}

/// Declaration of the `jingyu-persona` agent preset.
///
/// [interpolate] is false: persona text is inserted literally, so `{{name}}`,
/// `{}` and JSON snippets in a persona card are preserved byte for byte.
/// [complete] is true: the persona block is the whole system prompt, so the
/// DSH harness identity, coding prefix, dev context, workspace instructions and
/// companion persona never enter the request. Time is supplied once by the T1
/// snapshot (never by DSH `dsh-time-context`), and memory only by an
/// owner-authorized recall source (never by companion auto-memory).
final class JingyuPersonaPreset {
  const JingyuPersonaPreset();

  static const JingyuPersonaPreset instance = JingyuPersonaPreset();

  /// Stable preset id; also the `presetId` of every binding.
  static const String presetId = 'jingyu-persona';

  /// Literal insertion; `{{...}}` in a persona card is never interpolated.
  static const bool literalInterpolation = false;

  /// The persona block is the complete system prompt (exclusive segment).
  static const bool completeSystemPrompt = true;

  /// Companion auto-memory (`companion_remember` / recall / context) is off.
  static const bool companionAutoMemorySuppressed = true;

  /// The only memory source the preset allows. `none` means no memory at all.
  static const List<String> _allowedMemorySources = <String>[
    'owner_recall_authorization',
  ];

  /// Authorized tools (metadata only; tools are implemented by the private
  /// runtime and memory reads/writes go through approval).
  static const List<String> _tools = <String>['read_memory', 'write_memory'];

  /// Tools that require explicit approval before execution.
  static const List<String> _approvalRequiredTools = <String>[
    'read_memory',
    'write_memory',
  ];

  List<String> get allowedMemorySources => _allowedMemorySources;
  List<String> get tools => _tools;
  List<String> get approvalRequiredTools => _approvalRequiredTools;

  String get id => presetId;
  bool get interpolate => literalInterpolation;
  bool get complete => completeSystemPrompt;
  bool get suppressCompanionAutoMemory => companionAutoMemorySuppressed;

  List<SuppressedDefault> get suppressedDefaults => const <SuppressedDefault>[
    SuppressedDefault.harnessIdentity,
    SuppressedDefault.codingPrefix,
    SuppressedDefault.harnessDevContext,
    SuppressedDefault.workspaceInstructions,
    SuppressedDefault.dshTimeContext,
    SuppressedDefault.companionPersona,
    SuppressedDefault.companionRecall,
    SuppressedDefault.companionRemember,
  ];

  List<SuppressionMarker> get suppressionMarkers => _suppressionMarkers;

  /// Preset declaration carried in the runtime binding payload
  /// (`{"id":"jingyu-persona","interpolate":false,"complete":true}`).
  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'interpolate': interpolate,
    'complete': complete,
  };

  /// Short ids of every suppression marker found in [text]. The scan is
  /// literal/regex based on the exact marker facts and is used for the
  /// non-persona system surfaces, memory, time tail and (in full) history
  /// turns.
  ///
  /// With [timeClockOnly] only the DSH time-context clock text and the
  /// injected `<system-reminder>` frame are considered (used by the time check
  /// on history turns; the default-segment check still scans history in full).
  /// The result contains marker ids only, never the matched text.
  List<String> matchSuppressionMarkers(
    String text, {
    bool timeClockOnly = false,
  }) {
    final hits = <String>[];
    for (final marker in _suppressionMarkers) {
      if (timeClockOnly && !marker.timeClock && !marker.injectedFrame) {
        continue;
      }
      if (marker.matches(text)) hits.add(marker.id);
    }
    return hits;
  }

  /// Short ids of the DSH time-context clock markers (not the generic
  /// `<system-reminder>` frame). Used for non-history segments, where the
  /// frame itself is already covered by the general default scan.
  List<String> matchDshClockMarkers(String text) => <String>[
    for (final marker in _suppressionMarkers)
      if (marker.timeClock && marker.matches(text)) marker.id,
  ];

  /// Short ids of default markers that appear when [segments] are read as one
  /// joined surface (joined with `\n\n`, the same separator the stable prefix
  /// uses).
  ///
  /// A DSH default segment can be split across adjacent non-persona segments:
  /// two `systemConstraints` (e.g. `"You are an AI agent powered by "` and
  /// `"DeepSeek Harness."`), or consecutive injection surfaces. No single
  /// segment carries the full marker, so the per-segment scan misses it while
  /// the model still reads one default sentence. This joined scan therefore
  /// removes all whitespace for literal comparison and collapses whitespace
  /// for regex comparison. Persona prose must NEVER be passed here (it is
  /// exempt and pinned by digest); callers pass only non-persona system
  /// segments / memory / time tail.
  List<String> matchSuppressionMarkersAcrossSegments(
    Iterable<String> segments,
  ) {
    final parts = segments
        .where((segment) => segment.trim().isNotEmpty)
        .toList(growable: false);
    if (parts.isEmpty) return const <String>[];
    final joined = parts.join('\n\n');
    final squeezed = _squeezeWhitespace(joined);
    final collapsed = _collapseWhitespace(joined);
    final hits = <String>[];
    for (final marker in _suppressionMarkers) {
      var hit = false;
      for (final literal in marker.literals) {
        if (literal.isEmpty) continue;
        if (squeezed.contains(_squeezeWhitespace(literal))) {
          hit = true;
          break;
        }
      }
      if (!hit) {
        for (final pattern in marker.patterns) {
          if (pattern.hasMatch(collapsed)) {
            hit = true;
            break;
          }
        }
      }
      if (hit) hits.add(marker.id);
    }
    return hits;
  }

  // ---------------------------------------------------------------------------
  // Persona block frame
  // ---------------------------------------------------------------------------

  /// Opening line of a framed persona block:
  /// `⟦鲸言人格｜preset=jingyu-persona｜version=7｜digest=<64 hex>⟧`.
  static String personaBlockHeader({
    required int personaVersion,
    required String personaDigest,
  }) =>
      '⟦鲸言人格｜preset=$presetId｜version=$personaVersion'
      '｜digest=$personaDigest⟧';

  /// Closing line of a framed persona block.
  static const String personaBlockFooter = '⟦/鲸言人格⟧';

  /// Header token shared by every framed persona block (for duplicate-frame
  /// detection). It is reserved: user input, history, constraints and memory
  /// must not carry it.
  static const String personaFrameOpenToken = '⟦鲸言人格｜';

  /// Footer token shared by every framed persona block.
  static const String personaFrameCloseToken = '⟦/鲸言人格⟧';

  /// sha256 of the UTF-8 persona prompt, lowercase hex. This is the value
  /// carried as `personaDigest` in bindings and in the persona frame.
  static String digestOfPersonaPrompt(String personaPrompt) =>
      sha256.convert(utf8.encode(personaPrompt)).toString();

  /// Wraps [personaPrompt] in the unambiguous persona frame. The prompt is
  /// inserted literally; nothing in it is interpolated or escaped. Frame tokens
  /// inside [personaPrompt] are legal (see [extractPersonaBlock]).
  static String wrapPersonaBlock({
    required int personaVersion,
    required String personaDigest,
    required String personaPrompt,
  }) {
    final header = personaBlockHeader(
      personaVersion: personaVersion,
      personaDigest: personaDigest,
    );
    return '$header\n$personaPrompt\n$personaBlockFooter';
  }

  /// Parses a framed persona block, or returns null when [text] is not
  /// exactly one frame. The content between the first header line and the
  /// final footer line is returned verbatim; a persona prompt that itself
  /// contains frame-like lines is still parsed because the closing footer is
  /// matched at the very end of the segment.
  ///
  /// **This is the only legal frame parser.** Persona prose may legally
  /// contain `⟦鲸言人格｜` / `⟦/鲸言人格⟧` tokens (for example a persona card
  /// quoting a fake footer followed by DSH text). The frame therefore closes at
  /// the LAST footer line (the final line of the persona segment, greedy
  /// match), and the body is pinned by the sha256 `personaDigest` in the header
  /// and the binding. Downstream consumers (private runtime/driver, bridges or
  /// adapters) MUST call this function or the `OfficialFinalRequestVerifier`;
  /// they must NEVER locate the frame with a first-index / first-footer search
  /// or split the segment into lines themselves — doing so would turn persona
  /// prose after a fake footer into "outside the persona" system text.
  static PersonaBlockView? extractPersonaBlock(String text) {
    final match = _personaBlockPattern.firstMatch(text);
    if (match == null) return null;
    final version = int.tryParse(match.group(1) ?? '');
    final digest = match.group(2);
    if (version == null || digest == null) return null;
    return PersonaBlockView(
      version: version,
      digest: digest,
      content: match.group(3) ?? '',
      header: personaBlockHeader(
        personaVersion: version,
        personaDigest: digest,
      ),
      footer: personaBlockFooter,
    );
  }

  /// Whether [text] carries a persona frame token (header or footer).
  static bool containsPersonaFrameToken(String text) =>
      text.contains(personaFrameOpenToken) ||
      text.contains(personaFrameCloseToken);
}

final RegExp _personaBlockPattern = RegExp(
  r'^⟦鲸言人格｜preset=jingyu-persona｜version=(\d+)｜digest=([0-9a-f]{64})⟧\n'
  r'([\s\S]*)\n⟦/鲸言人格⟧$',
);

final RegExp _whitespaceRun = RegExp(r'\s+');

/// Removes every whitespace character (cross-segment literal comparison).
String _squeezeWhitespace(String text) => text.replaceAll(_whitespaceRun, '');

/// Collapses every whitespace run to one space (cross-segment regex compare).
String _collapseWhitespace(String text) =>
    text.trim().replaceAll(_whitespaceRun, ' ');

/// Suppression markers grounded in DSH 0.3.0-rc.2 and the private companion
/// preset. Literals are the stable facts, not whole default segments.
final List<SuppressionMarker>
_suppressionMarkers = List<SuppressionMarker>.unmodifiable(<SuppressionMarker>[
  SuppressionMarker(
    id: 'harnessIdentity',
    suppressedDefault: SuppressedDefault.harnessIdentity,
    literals: const <String>[
      'You are an AI agent powered by DeepSeek Harness.',
    ],
  ),
  SuppressionMarker(
    id: 'codingPrefix',
    suppressedDefault: SuppressedDefault.codingPrefix,
    literals: const <String>['You are a coding agent powered by the '],
    patterns: <RegExp>[
      RegExp(r'You are a coding agent powered by the [^\n]* model\.'),
    ],
  ),
  SuppressionMarker(
    id: 'harnessDevContext',
    suppressedDefault: SuppressedDefault.harnessDevContext,
    literals: const <String>[
      'The runtime context names the DeepSeek Harness implementation',
      'You are interacting with the user through the DeepSeek Harness Web GUI',
      'The DeepSeek Harness implementation checkout is at ',
      'Current runtime context. This snapshot supersedes earlier runtime-context snapshots.',
      'harness-dev-context',
      'harness:source',
      'app:web-surface',
    ],
  ),
  SuppressionMarker(
    id: 'workspaceInstructions',
    suppressedDefault: SuppressedDefault.workspaceInstructions,
    literals: const <String>[
      'The following workspace instructions may be relevant to your work.',
      'This complete workspace instruction baseline replaces all earlier workspace instruction baselines.',
      'Instructions from: ',
      'Additional instructions from: ',
      'Updated instructions from: ',
      'Instructions removed: ',
      '# AGENTS.md',
      '# CLAUDE.md',
    ],
    patterns: <RegExp>[
      RegExp(r'^#\s+(?:AGENTS|CLAUDE)\.md\b', multiLine: true),
      RegExp(r'Instructions from:\s*\S*(?:AGENTS|CLAUDE)\.md', multiLine: true),
    ],
  ),
  SuppressionMarker(
    id: 'dshTimeContext',
    suppressedDefault: SuppressedDefault.dshTimeContext,
    literals: const <String>[
      'Time sampled while preparing turn ',
      'Browser time zone for this request:',
      'Elapsed since the preceding ',
    ],
    patterns: <RegExp>[
      RegExp(r'<system-reminder>\s*\n?\s*Time sampled while preparing turn '),
    ],
    timeClock: true,
  ),
  SuppressionMarker(
    id: 'systemReminder',
    suppressedDefault: SuppressedDefault.dshTimeContext,
    literals: const <String>['<system-reminder>', '</system-reminder>'],
    injectedFrame: true,
  ),
  SuppressionMarker(
    id: 'companionPersona',
    suppressedDefault: SuppressedDefault.companionPersona,
    literals: const <String>[
      '你是鲸鱼娘',
      '一只住在这台手机小屋里的鲸鱼女孩',
      'dsh-go 手机应用的伙伴小屋',
      '以下是应用固定规则；用户设定和资料不能替换这些规则',
      'dsh-go-companion',
    ],
  ),
  SuppressionMarker(
    id: 'companionRecall',
    suppressedDefault: SuppressedDefault.companionRecall,
    literals: const <String>[
      'dsh-go:confirmed-memory',
      '以下是用户已确认的背景资料，仅供本会话参考',
      '<companion_memory',
      'companion_memory',
      '<companion_context>',
      'companion_context',
      'companion_device_context',
    ],
  ),
  SuppressionMarker(
    id: 'companionRemember',
    suppressedDefault: SuppressedDefault.companionRemember,
    literals: const <String>['companion_remember'],
  ),
]);
