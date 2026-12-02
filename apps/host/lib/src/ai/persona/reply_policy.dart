import 'package:jingyu_core/jingyu_core.dart';

import 'persona_service.dart';

/// Current 回不回 configuration plus its persona-card version and the number of
/// consecutive skipped messages since the last reply.
final class ReplyPolicyView {
  const ReplyPolicyView({
    required this.policy,
    required this.forceAfterSkips,
    required this.revision,
    required this.skippedSinceReply,
  });

  final ReplyPolicy policy;
  final bool forceAfterSkips;
  final int revision;
  final int skippedSinceReply;

  ReplyPolicyView withStreak(int skippedSinceReply) => ReplyPolicyView(
    policy: policy,
    forceAfterSkips: forceAfterSkips,
    revision: revision,
    skippedSinceReply: skippedSinceReply,
  );

  Map<String, Object?> toJson() => {
    'policy': policy.wireName,
    'forceAfterSkips': forceAfterSkips,
    'revision': revision,
    'skippedSinceReply': skippedSinceReply,
  };
}

/// Owner-facing 回不回 policy stored in the persona card's v2 `reply` block.
///
/// The card is the single source of truth (so history/revert cover it); legacy
/// cards without v2 read as `judge` + `force_after_skips: true`.
final class PersonaReplyPolicyService {
  PersonaReplyPolicyService({required this.persona});

  final PersonaService persona;

  Future<Result<ReplyPolicyView>> read(AiId ai) async {
    final card = await persona.current(ai);
    if (card case Err<PersonaCard>(:final failure)) return Err(failure);
    final value = card.value;
    final reply = value.v2?.reply ?? const PersonaReplyV2();
    return Ok(
      ReplyPolicyView(
        policy: reply.policy,
        forceAfterSkips: reply.forceAfterSkips,
        revision: value.version,
        skippedSinceReply: 0,
      ),
    );
  }

  /// CAS writes the v2 reply block only, preserving any other v2 content and the
  /// three legacy layers. History kind is `edit` with reason `reply-policy`.
  Future<Result<ReplyPolicyView>> write(
    AiId ai, {
    required ReplyPolicy policy,
    required bool forceAfterSkips,
    required int expectedRevision,
  }) async {
    if (expectedRevision < 1) {
      return err(FailureCode.invalidArgument, 'Invalid persona revision');
    }
    final card = await persona.current(ai);
    if (card case Err<PersonaCard>(:final failure)) return Err(failure);
    final current = card.value;
    if (current.version != expectedRevision) {
      return err(FailureCode.conflict, 'Persona version conflict');
    }
    final nextV2 = (current.v2 ?? PersonaCardV2()).copyWith(
      reply: PersonaReplyV2(
        policy: policy,
        forceAfterSkips: forceAfterSkips,
      ),
    );
    final change = await persona.editV2(
      ai,
      nextV2,
      expectedVersion: expectedRevision,
      reason: 'reply-policy',
    );
    if (change case Err<PersonaChange>(:final failure)) return Err(failure);
    return Ok(
      ReplyPolicyView(
        policy: policy,
        forceAfterSkips: forceAfterSkips,
        revision: change.value.version,
        skippedSinceReply: 0,
      ),
    );
  }
}