import 'dart:convert';

import 'package:jingyu_core/jingyu_core.dart';

import '../ai/persona/persona_service.dart';
import '../storage/cipher.dart';
import '../storage/database.dart';
import 'brain_content.dart';
import 'brain_liveness_settings.dart';
import 'domain_packs.dart';
import 'meme_library.dart';
import 'meme_store.dart';
import 'pacing.dart';
import 'router.dart';

/// One ephemeral domain lookup result for a single S2 turn (FR-47).
///
/// [text] is reference context only: it is never stored in chat history and
/// never treated as instructions. [unfamiliar] is true only when a known domain
/// exists without a card; callers answer honestly instead of improvising.
final class DomainTurnContext {
  const DomainTurnContext._({
    required this.injected,
    this.unfamiliar = false,
    this.domain,
    this.text = '',
  });

  /// No known domain was mentioned; answer without extra context.
  static const none = DomainTurnContext._(injected: false);

  /// A card was matched and rendered for this turn only.
  factory DomainTurnContext.injected({
    required String domain,
    required String text,
  }) => DomainTurnContext._(injected: true, domain: domain, text: text);

  /// A known domain had no card; the slow brain should say it is unfamiliar.
  factory DomainTurnContext.unfamiliar(String domain) =>
      DomainTurnContext._(injected: false, unfamiliar: true, domain: domain);

  final bool injected;
  final bool unfamiliar;
  final String? domain;
  final String text;

  /// UTF-8 bytes of the rendered card; used for the per-turn context budget.
  int get byteLength => text.isEmpty ? 0 : utf8.encode(text).length;
}

/// Default-host wiring of the M07 internal libraries into the owner's
/// automatic private-chat reply path (FR-46/FR-47).
///
/// This adapter adds only the pieces that are safe without new consent:
/// * a curated meme hit answers a simple message through S1 (no model);
/// * a complex message may get a neutral S1 padding line, a 1-4s pacing delay
///   and a bounded, single-turn domain card injected into the S2 context;
/// * every piece stays offline/rule-based except the existing S2 model call.
///
/// It never generates facts, memories or promises itself. Persistence of user
/// memes, semantic/embedding matching and the proposal inbox are separate
/// follow-up slices; this adapter only replays shipped, curated content.
final class OwnerReplyLiveness {
  OwnerReplyLiveness({
    required Database database,
    required ColumnCipher cipher,
    required Clock clock,
    BrainLivenessSettings? settings,
    MemeLibrary? memes,
    List<DomainPack>? domainPacks,
    HumanPacing? pacing,
    Future<void> Function(Duration delay)? sleep,
  }) : _database = database,
       _cipher = cipher,
       _clock = clock,
       _settings =
           settings ?? BrainLivenessSettings(database: database, clock: clock),
       _memes = memes ?? MemeLibrary(memes: builtinGeneralMemes()),
       _packs = List<DomainPack>.unmodifiable(
         domainPacks ?? builtinDomainPacks(),
       ),
       _pacing =
           pacing ??
           HumanPacing(
             clock: clock,
             min: const Duration(seconds: 1),
             max: const Duration(seconds: 4),
           ),
       _sleep = sleep ?? _realSleep;

  final Database _database;
  final ColumnCipher _cipher;
  final Clock _clock;
  final BrainLivenessSettings _settings;
  final MemeLibrary _memes;
  final List<DomainPack> _packs;
  final HumanPacing _pacing;
  final Future<void> Function(Duration delay) _sleep;
  MemeLibraryStore? _memeStore;

  /// Connects the persisted FR-47 layers after the brain module has constructed
  /// its store. Null keeps the adapter on shipped general memes only, which is
  /// the behavior of standalone tests and older assemblies.
  void attachMemeStore(MemeLibraryStore store) {
    _memeStore = store;
  }

  /// Neutral S1 padding text. Curated only: no facts, promises or user content.
  static const String paddingText = '嗯……';

  /// Longest S1 piece this adapter will replay (FR-46: <= 30 code points).
  static const int maxS1Chars = 30;

  static Future<void> _realSleep(Duration delay) => Future<void>.delayed(delay);

  /// Effective per-AI switches; defaults come from product rules, not absence.
  Future<BrainLivenessSwitches> settings(String owner, AiId ai) =>
      _settings.effective(owner, ai);

  /// Curated meme replay for a message the router already classified `simple`.
  ///
  /// Returns null when nothing matches so the caller can fall back to the
  /// curated rule responder (and, if that is also empty, stay silent instead of
  /// forcing a joke).
  Future<S1Reply?> memeReply(
    String text, {
    required String owner,
    required AiId ai,
    required bool inGroup,
    Tx? tx,
  }) async {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return null;
    final persisted = <Meme>[];
    final store = _memeStore;
    if (store != null) {
      try {
        final result = await store.activeForReply(
          ownerAccountId: owner,
          ai: ai,
          tx: tx,
        );
        if (result.isOk) persisted.addAll(result.value);
      } on Object {
        // S1 must never fail a reply because the optional persisted layer is
        // temporarily unavailable; fall back to shipped general memes.
      }
    }
    final occasion = inGroup ? 'group' : 'private';
    final Meme? persistedMatch = MemeLibrary(
      memes: persisted,
    ).find(trimmed, now: _clock.now(), occasion: occasion);
    final Meme? meme =
        persistedMatch ??
        _memes.find(trimmed, now: _clock.now(), occasion: occasion);
    if (meme == null) return null;
    final runes = meme.reply.runes.toList(growable: false);
    final reply = runes.length <= maxS1Chars
        ? meme.reply
        : '${String.fromCharCodes(runes.take(maxS1Chars - 1))}…';
    return S1Reply(reply);
  }

  /// Waits the 1-4s human pacing delay for [text] when the AI has it enabled.
  ///
  /// Called after the optional padding line, immediately before the S2 model
  /// call. A disabled switch returns immediately; tests inject [sleep].
  Future<void> waitBeforeS2(String owner, AiId ai, String text) async {
    final switches = await _settings.effective(owner, ai);
    if (!switches.pacingEnabled) return;
    final delay = _pacing.delayFor(text);
    if (delay > Duration.zero) {
      await _sleep(delay);
    }
  }

  /// Resolves at most one ephemeral domain card for this S2 turn (FR-47).
  ///
  /// The persona P1 layer (already owner-authorized content) supplies the
  /// stance part; P0 boundaries and P2 mood are never injected here. Unknown
  /// domains and persona read failures simply mean no injection, except a
  /// known-but-packless domain which answers honestly.
  Future<DomainTurnContext> domainContext(
    String owner,
    AiId ai,
    String text,
  ) async {
    final trimmed = text.trim();
    if (trimmed.isEmpty || _packs.isEmpty) return DomainTurnContext.none;
    String stance = '';
    final persona = await SqlitePersonaService.forOwner(
      ownerId: owner,
      actorAccountId: owner,
      database: _database,
      cipher: _cipher,
      clock: _clock,
    ).current(ai);
    if (persona case Ok<PersonaCard>(:final value)) {
      stance = renderPersonaStance(value.layers.p1);
    }
    final registry = DomainPackRegistry(
      packs: <DomainPack>[
        for (final pack in _packs)
          DomainPack(
            domain: pack.domain,
            keywords: pack.keywords,
            glossary: pack.glossary,
            hotspots: pack.hotspots,
            stance: stance,
          ),
      ],
    );
    final injection = registry.injectionFor(trimmed);
    if (injection.isInjected) {
      return DomainTurnContext.injected(
        domain: injection.domain!,
        text: injection.text,
      );
    }
    if (injection.isUnfamiliar) {
      return DomainTurnContext.unfamiliar(injection.domain!);
    }
    return DomainTurnContext.none;
  }
}
