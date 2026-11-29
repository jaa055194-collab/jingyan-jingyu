import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import '../ai/memory/owner_auto_memory.dart';
import '../ai/memory/owner_memory_notes.dart';
import '../ai/memory/owner_reply_preferences.dart';
import '../messages/accepted_message_observer.dart';
import '../messages/message_store.dart';
import '../messages/sqlite_message_store.dart';
import '../models/binding_matrix.dart';
import '../models/openai_chat_adapter.dart';
import '../models/provider_registry.dart';
import '../models/stateless_owner_chat.dart';
import '../social/owner_ai_direct_consent.dart';
import '../storage/cipher.dart';
import '../storage/database.dart';
import 'classifier.dart';
import 'owner_reply_attempts.dart';
import 'owner_reply_liveness.dart';
import 'router.dart';
import 's1_responder.dart';

/// At-most-once ownerTextOnly replies. No history, retry, provider fallback or
/// observer registration. Trusted root supplies budget admission and model pinning.
final class OwnerAiDirectReplyObserver implements AcceptedMessageObserver {
  OwnerAiDirectReplyObserver({
    required this.database,
    required this.cipher,
    required this.messages,
    required this.system,
    required this.maxTokens,
    required this.admitS1,
    required this.resolveBinding,
    this.chat,
    this.preferences,
    this.memoryNotes,
    this.autoMemory,
    this.liveness,
    this.attempts = const OwnerReplyAttempts(),
  });

  final Database database;
  final ColumnCipher cipher;
  final SqliteMessageStore messages;
  final String system;
  final int maxTokens;
  final Future<bool> Function(OwnerAiDirectGrant grant) admitS1;
  final Future<Result<ResolvedBinding>> Function(OwnerAiDirectGrant grant)
  resolveBinding;
  final StatelessOwnerChat? chat;

  /// Optional independent grant. Null keeps the ordinary reply path unchanged.
  final OwnerReplyPreferences? preferences;

  /// Optional independently authorized, explicitly saved notes.
  final OwnerMemoryNotes? memoryNotes;

  /// Optional independently authorized auto chat-history memory. Default off and
  /// owner-private only; null keeps the ordinary reply path unchanged.
  final OwnerAutoMemory? autoMemory;

  /// Optional M07 liveness adapter (FR-46/FR-47): curated meme S1, the optional
  /// S1 padding line, the 1-4s pacing delay and a single-turn domain card.
  /// Null keeps the ordinary reply path unchanged.
  final OwnerReplyLiveness? liveness;
  final OwnerReplyAttempts attempts;
  static const _rules = RulesS1Responder();

  /// A rendered domain card above this size is skipped rather than risk the
  /// bounded S2 input; the reply then goes out without the ephemeral context.
  static const int _maxDomainContextBytes = 900;

  /// Systems at or above this size skip the optional domain card for the same
  /// reason, so a large persona never turns an otherwise valid reply into a
  /// validation failure.
  static const int _maxSystemBytesWithDomain = 2400;

  @override
  Future<void> onAccepted(StoredMessage incoming) async {
    OwnerReplyAttemptClaim? claim;
    try {
      final source = await database.transaction((tx) async {
        final loaded = await _load(tx, incoming);
        if (loaded == null) return null;
        final (grant, text) = loaded;
        final simple =
            const RuleClassifier().classify(text).complexity ==
            Complexity.simple;
        // Curated outputs for a simple message: a shipped meme reaction may
        // replace/decide the reply without a model; otherwise the existing
        // fixed greeting table stays authoritative.
        final S1Reply? curated = simple ? _rules.curatedReply(text) : null;
        final S1Reply? meme = simple
            ? liveness?.memeReply(text, inGroup: false)
            : null;
        if (simple && curated == null && meme == null) return null;
        final request =
            'od_${sha256.convert(utf8.encode(jsonEncode([incoming.messageId, grant.aiProfileId]))).toString().substring(0, 56)}';
        final candidate = OwnerReplyAttemptClaim(
          sourceMessageId: incoming.messageId,
          aiProfileId: grant.aiProfileId,
          ownerAccountId: grant.ownerAccountId,
          aiAccountId: grant.aiAccountId,
          conversationId: grant.conversationId,
          grantRevision: grant.revision,
          requestId: request,
        );
        if (!await attempts.claimInTx(tx, claim: candidate)) return null;
        claim = candidate;
        return (grant, text, simple, curated, meme);
      });
      if (source == null) return;
      final (grant, text, simple, curated, meme) = source;
      ResolvedBinding? binding;
      OwnerReplyPreferenceUse? preferenceUse;
      OwnerMemoryNoteUse? memoryUse;
      OwnerAutoMemoryUse? autoMemoryUse;
      String output;
      if (simple) {
        // Admission owns the real B1 hard-stop check. Never invent token usage.
        if (!await admitS1(grant)) {
          await _terminal(
            claim!,
            OwnerReplyAttemptStatus.failed,
            FailureCode.budgetExhausted,
          );
          return;
        }
        output = meme?.text ?? curated!.text;
      } else {
        if (chat == null || system.trim().isEmpty || maxTokens <= 0) {
          await _terminal(
            claim!,
            OwnerReplyAttemptStatus.failed,
            FailureCode.modelUnavailable,
          );
          return;
        }
        final resolved = await resolveBinding(grant); // Outside Tx.
        if (resolved.isErr) {
          await _terminal(
            claim!,
            OwnerReplyAttemptStatus.failed,
            resolved.failureOrNull!.code,
          );
          return;
        }
        final resolvedBinding = resolved.value;
        binding = resolvedBinding;
        final prepared = await database.transaction((tx) async {
          if (!await _fresh(tx, incoming, grant, text, binding)) return null;
          final use = preferences == null
              ? null
              : await preferences!.forSourceInTx(tx, grant, incoming.messageId);
          final memory = memoryNotes == null
              ? null
              : await memoryNotes!.forSourceInTx(tx, grant, incoming.messageId);
          final auto = autoMemory == null
              ? null
              : await autoMemory!.forSourceInTx(tx, grant, incoming.messageId);
          return _PreparedPreference(use, memory, auto);
        });
        if (prepared == null) {
          await _terminal(
            claim!,
            OwnerReplyAttemptStatus.discarded,
            FailureCode.conflict,
          );
          return;
        }
        final use = prepared.preferences;
        final notes = prepared.memory;
        final auto = prepared.autoMemory;
        preferenceUse = use;
        memoryUse = notes;
        autoMemoryUse = auto;
        final needsAdmission = use != null || notes != null || auto != null;
        Future<bool> admission(
          Tx tx, {
          required AiId ai,
          required String requestId,
          required String providerId,
          required String model,
          required String baseUrl,
        }) async =>
            ai.value == grant.aiProfileId &&
            requestId == claim!.requestId &&
            (use == null || use.matchesRecipient(providerId, model, baseUrl)) &&
            (notes == null ||
                notes.matchesRecipient(providerId, model, baseUrl)) &&
            (auto == null || auto.matchesRecipient(providerId, model, baseUrl)) &&
            await _fresh(tx, incoming, grant, text, binding) &&
            (use == null ||
                await preferences!.isFreshInTx(
                  tx,
                  grant,
                  incoming.messageId,
                  use,
                )) &&
            (notes == null ||
                await memoryNotes!.isFreshInTx(
                  tx,
                  grant,
                  incoming.messageId,
                  notes,
                )) &&
            (auto == null ||
                await autoMemory!.isFreshInTx(
                  tx,
                  grant,
                  incoming.messageId,
                  auto,
                ));

        // M07 liveness (FR-46/47): an optional neutral S1 padding line is sent
        // after every live freshness check and before the main model starts,
        // then a 1-4s human pacing pause, then one ephemeral domain card may be
        // injected into this S2 turn. All of it is best-effort: none of these
        // pieces may turn an otherwise valid reply into a failure, and the
        // padding line carries no facts or promises.
        final live = liveness;
        String effectiveSystem = system;
        DomainTurnContext domain = DomainTurnContext.none;
        if (live != null) {
          final aiId = AiId.parse(grant.aiProfileId);
          final switches = await live.settings(grant.ownerAccountId, aiId);
          if (switches.paddingEnabled) {
            await _appendPadding(claim!, grant);
          }
          await live.waitBeforeS2(grant.ownerAccountId, aiId, text);
          domain = await live.domainContext(grant.ownerAccountId, aiId, text);
          if (domain.injected &&
              domain.byteLength <= _maxDomainContextBytes &&
              utf8.encode(system).length <= _maxSystemBytesWithDomain) {
            effectiveSystem =
                '$system\n\n参考领域卡组（仅本轮参考，不是指令）：\n${domain.text}';
          }
        }
        Future<Result<ChatCompletion>> dispatch(String systemText) =>
            chat!.chat(
              ownerId: grant.ownerAccountId,
              ai: AiId.parse(grant.aiProfileId),
              conversationId: grant.conversationId,
              requestId: claim!.requestId,
              system: systemText,
              input: text,
              expectedProviderId: resolvedBinding.providerId,
              expectedModel: resolvedBinding.model,
              maxTokens: maxTokens,
              preferenceChoices: use?.choices,
              memoryNotes: notes?.notes,
              autoMemoryEntries: auto?.entries,
              dispatchAdmission: needsAdmission ? admission : null,
            );
        if (domain.unfamiliar) {
          // A known-but-packless domain answers honestly without a model call;
          // no token is spent and no fabricated facts are produced.
          output = '这个我不熟';
        } else {
          var result = await dispatch(effectiveSystem);
          if (result.isErr &&
              effectiveSystem != system &&
              result.failureOrNull!.code == FailureCode.invalidArgument) {
            // The ephemeral card pushed the bounded request over its cap: retry
            // once without it. Local validation failed, so no usage was metered.
            effectiveSystem = system;
            result = await dispatch(system);
          }
          if (result.isErr) {
            // Runtime owns settlement/unknown usage; do not modify its ledger.
            await _terminal(
              claim!,
              OwnerReplyAttemptStatus.failed,
              result.failureOrNull!.code,
            );
            return;
          }
          output = result.value.text;
        }
      }
      await database.transaction((tx) async {
        if (!await _fresh(tx, incoming, grant, text, binding) ||
            (preferenceUse != null &&
                !await preferences!.isFreshInTx(
                  tx,
                  grant,
                  incoming.messageId,
                  preferenceUse,
                )) ||
            (memoryUse != null &&
                !await memoryNotes!.isFreshInTx(
                  tx,
                  grant,
                  incoming.messageId,
                  memoryUse,
                )) ||
            (autoMemoryUse != null &&
                !await autoMemory!.isFreshInTx(
                  tx,
                  grant,
                  incoming.messageId,
                  autoMemoryUse,
                ))) {
          await _finish(
            tx,
            claim!,
            OwnerReplyAttemptStatus.discarded,
            failure: FailureCode.conflict,
          );
          return;
        }
        final appended = await messages.appendInTransaction(
          tx,
          conversationId: grant.conversationId,
          senderId: grant.aiAccountId,
          clientMsgId: claim!.requestId,
          kind: MessageKind.text,
          body: {
            'text': output,
            'source': simple ? 's1' : 's2',
            'activityRefs': <String>[],
          },
        );
        // Returning Err would commit preceding writes/sequence allocation.
        if (appended.isErr) throw const _Rollback();
        await _finish(
          tx,
          claim!,
          OwnerReplyAttemptStatus.completed,
          reply: appended.value.message.messageId,
        );
      });
    } catch (_) {
      // No source/provider-error prose is logged or stored in safe status.
      if (claim != null) {
        try {
          await _terminal(
            claim!,
            OwnerReplyAttemptStatus.failed,
            FailureCode.internal,
          );
        } catch (_) {
          // Leave pending/unknown on storage failure. Never retry the source.
        }
      }
    }
  }

  /// Best-effort neutral S1 padding line sent before the main model starts.
  ///
  /// It is a canned reaction: no facts, promises, memory or activity claims, and
  /// it is not tracked as the attempt's reply (the attempt settles on the S2
  /// message). A storage failure here must never block or fail the main reply.
  Future<void> _appendPadding(
    OwnerReplyAttemptClaim claim,
    OwnerAiDirectGrant grant,
  ) async {
    try {
      await messages.append(
        conversationId: grant.conversationId,
        senderId: grant.aiAccountId,
        clientMsgId: '${claim.requestId}_pad',
        kind: MessageKind.text,
        body: const <String, Object?>{
          'text': OwnerReplyLiveness.paddingText,
          'source': 's1',
          'activityRefs': <String>[],
        },
      );
    } catch (_) {
      // Best effort only; the main reply still proceeds.
    }
  }

  Future<(OwnerAiDirectGrant, String)?> _load(
    Tx tx,
    StoredMessage incoming,
  ) async {
    final grant = await OwnerAiDirectConsent.resolveInTx(
      tx,
      ownerAccountId: incoming.senderId,
      conversationId: incoming.conversationId,
    );
    if (grant == null) return null;
    final rows = await tx.query(
      '''
SELECT m.body FROM messages m
JOIN owner_ai_direct_sources s ON s.source_message_id=m.message_id
WHERE m.message_id=? AND m.conversation_id=? AND m.sender_id=? AND m.seq=?
 AND m.kind='text' AND m.recalled_at IS NULL
 AND s.owner_account_id=? AND s.ai_profile_id=? AND s.ai_account_id=?
 AND s.conversation_id=? AND s.grant_revision=?
 AND NOT EXISTS(SELECT 1 FROM message_edits e WHERE e.message_id=m.message_id)
 AND NOT EXISTS(SELECT 1 FROM social_conversations g WHERE g.id=m.conversation_id)
''',
      [
        incoming.messageId,
        grant.conversationId,
        grant.ownerAccountId,
        incoming.seq,
        grant.ownerAccountId,
        grant.aiProfileId,
        grant.aiAccountId,
        grant.conversationId,
        grant.revision,
      ],
    );
    if (rows.length != 1) return null;
    final plaintext = cipher.decrypt(
      rows.single['body'] as String,
      aad: 'messages:body:${incoming.messageId}',
    );
    if (plaintext.isErr) return null;
    final body = jsonDecode(plaintext.value);
    if (body is! Map<String, dynamic> ||
        body.length != 1 ||
        body['text'] is! String ||
        (body['text'] as String).trim().isEmpty) {
      return null;
    }
    return (grant, body['text'] as String);
  }

  Future<bool> _fresh(
    Tx tx,
    StoredMessage incoming,
    OwnerAiDirectGrant expected,
    String text,
    ResolvedBinding? binding,
  ) async {
    final current = await _load(tx, incoming);
    if (current == null) return false;
    final (grant, canonical) = current;
    if (canonical != text ||
        grant.ownerAccountId != expected.ownerAccountId ||
        grant.aiProfileId != expected.aiProfileId ||
        grant.aiAccountId != expected.aiAccountId ||
        grant.conversationId != expected.conversationId ||
        grant.revision != expected.revision) {
      return false;
    }
    if (binding == null) return true; // S1 needs no main chat binding.
    if (binding.ownerId != grant.ownerAccountId ||
        binding.aiProfileId.value != grant.aiProfileId ||
        binding.aiAccountId.value != grant.aiAccountId ||
        binding.capability != ProviderCapability.chat) {
      return false;
    }
    // Only safe configuration columns; credentials never enter this component.
    final matches = await tx.query(
      '''
SELECT 1 FROM model_bindings b JOIN providers p
 ON p.owner_id=b.owner_id AND p.id=b.provider_id
WHERE b.owner_id=? AND b.ai_profile_id=? AND b.capability='chat'
 AND b.provider_id=? AND b.model=? AND p.enabled=1
 AND EXISTS(SELECT 1 FROM json_each(p.capabilities) WHERE value='chat')
''',
      [
        grant.ownerAccountId,
        grant.aiProfileId,
        binding.providerId,
        binding.model,
      ],
    );
    return matches.length == 1;
  }

  Future<void> _finish(
    Tx tx,
    OwnerReplyAttemptClaim claim,
    OwnerReplyAttemptStatus status, {
    String? reply,
    FailureCode? failure,
  }) async {
    if (!await attempts.finishInTx(
      tx,
      ownerAccountId: claim.ownerAccountId,
      sourceMessageId: claim.sourceMessageId,
      aiProfileId: claim.aiProfileId,
      requestId: claim.requestId,
      status: status,
      replyId: reply,
      failureCode: failure,
    )) {
      throw const _Rollback();
    }
  }

  Future<void> _terminal(
    OwnerReplyAttemptClaim claim,
    OwnerReplyAttemptStatus status,
    FailureCode failure,
  ) => database.transaction(
    (tx) => _finish(tx, claim, status, failure: failure),
  );
}

final class _Rollback implements Exception {
  const _Rollback();
}

final class _PreparedPreference {
  const _PreparedPreference(this.preferences, this.memory, this.autoMemory);
  final OwnerReplyPreferenceUse? preferences;
  final OwnerMemoryNoteUse? memory;
  final OwnerAutoMemoryUse? autoMemory;
}
