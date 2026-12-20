import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'owner_direct_admission.dart';
import 'router.dart';

typedef S1Resolve =
    Future<OwnerDirectBinding?> Function(
      OwnerDirectSource incoming,
      String target,
    );

typedef S1Budget = Future<Object?> Function(OwnerDirectBinding target);

typedef S1AppendResult = ({
  bool ok,
  bool duplicate,
  String? messageId,
  Map<String, Object?>? body,
});

/// One atomic group AI post: rechecks the group AI gate, appends the message and
/// consumes the admission slot in a single transaction. Returns null when the
/// gate denies (nothing is written and no slot is consumed); otherwise the
/// append outcome. Implementations must keep the slot and the message in the
/// same transaction so a failed append, thrown error or crash never spends a
/// slot, and a duplicate append never spends a second one.
///
/// [mentioned] is true for S1 mention replies and false for autonomous
/// interjections; the gate applies the corresponding trigger rules and the
/// admission row records the same flag.
typedef S1CommitPost =
    Future<S1AppendResult?> Function({
      required String conversationId,
      required String roundId,
      required String actorAccountId,
      required Object day,
      required String clientMsgId,
      required Map<String, Object?> body,
      required bool mentioned,
    });

typedef S1IndexMessage =
    Future<void> Function({
      required String messageId,
      required String conversationId,
      required Map<String, Object?> body,
    });

typedef OwnerS1DispatchDependencies = ({
  S1Resolve resolve,
  S1Budget budget,
  S1CommitPost commitPost,
  S1IndexMessage? indexMessage,
});

/// Owns the S1 dispatch sequence. Live services enter through narrow callbacks;
/// this class does not depend on composition-root SQL or concrete model stores.
/// [commitPost] owns the admission+append boundary, so a failed send cannot
/// consume a group AI posting slot.
final class OwnerS1Dispatch {
  OwnerS1Dispatch(OwnerS1DispatchDependencies dependencies)
    : resolve = dependencies.resolve,
      budget = dependencies.budget,
      commitPost = dependencies.commitPost,
      indexMessage = dependencies.indexMessage;

  final S1Resolve resolve;
  final S1Budget budget;
  final S1CommitPost commitPost;
  final S1IndexMessage? indexMessage;

  Future<void> dispatch(
    OwnerDirectSource incoming,
    String target,
    OutgoingPiece reply,
  ) async {
    final first = await resolve(incoming, target);
    if (first == null || await budget(first) == null) return;
    final current = await resolve(incoming, target);
    if (current == null || current != first) return;
    final day = await budget(current);
    if (day == null) return;
    final id =
        's1_${sha256.convert(utf8.encode('${incoming.messageId}:$target')).toString().substring(0, 48)}';
    final sent = await commitPost(
      conversationId: incoming.conversationId,
      roundId: incoming.messageId,
      actorAccountId: target,
      day: day,
      clientMsgId: id,
      body: {'text': reply.text, 'source': 's1', 'activityRefs': <String>[]},
      mentioned: true,
    );
    if (sent == null || !sent.ok || sent.duplicate) return;
    // R3 M1: default composition registers the index lane inside the S1 post
    // transaction, so no inline index hook runs. Custom callers may still keep
    // their own post-commit index callback.
    final index = indexMessage;
    if (index == null) return;
    try {
      await index(
        messageId: sent.messageId!,
        conversationId: incoming.conversationId,
        body: sent.body!,
      );
    } catch (_) {}
  }
}

/// Candidate group AI account ids for an autonomous interjection, in a stable
/// order. The composition root returns only canonical, active AI members of the
/// source group; identity, membership, level and budget are rechecked per target.
typedef S1InterjectTargets =
    Future<List<String>> Function(OwnerDirectSource incoming);

typedef OwnerGroupInterjectionDependencies = ({
  S1InterjectTargets targets,
  S1Resolve resolve,
  S1Budget budget,
  S1CommitPost commitPost,
  S1IndexMessage? indexMessage,
});

/// R3/M4 real autonomous-interjection entry (`mentioned:false`).
///
/// A rule-driven group message that does not mention any AI reaches this
/// dispatcher through [GroupRulesModule]. It tries the group's canonical AI
/// members in order and commits at most one interjection per source message,
/// reusing the exact same atomic gate + append + admission transaction as S1.
/// The gate enforces the autonomous setting, mute, daily cap, per-round cap,
/// 30s effective interval and 600s group interjection gap; a denial writes
/// nothing and spends no slot. Replaying the same source message is idempotent
/// because the client message id is derived from (source message, target).
final class OwnerGroupInterjectionDispatch {
  OwnerGroupInterjectionDispatch(
    OwnerGroupInterjectionDependencies dependencies,
  ) : targets = dependencies.targets,
      resolve = dependencies.resolve,
      budget = dependencies.budget,
      commitPost = dependencies.commitPost,
      indexMessage = dependencies.indexMessage;

  final S1InterjectTargets targets;
  final S1Resolve resolve;
  final S1Budget budget;
  final S1CommitPost commitPost;
  final S1IndexMessage? indexMessage;

  Future<void> dispatch(OwnerDirectSource incoming, OutgoingPiece reply) async {
    for (final target in await targets(incoming)) {
      final first = await resolve(incoming, target);
      if (first == null || await budget(first) == null) continue;
      final current = await resolve(incoming, target);
      if (current == null || current != first) continue;
      final day = await budget(current);
      if (day == null) continue;
      final id =
          's1a_${sha256.convert(utf8.encode('${incoming.messageId}:$target')).toString().substring(0, 48)}';
      final sent = await commitPost(
        conversationId: incoming.conversationId,
        roundId: incoming.messageId,
        actorAccountId: target,
        day: day,
        clientMsgId: id,
        body: {
          'text': reply.text,
          // Distinguishes the stored autonomous interjection from an S1
          // mention reply while the admission row records mentioned=0.
          'source': 's1_autonomous',
          'activityRefs': <String>[],
        },
        mentioned: false,
      );
      // Gate denial: try the next eligible AI (e.g. this one is muted). A real
      // append failure stops here so the durable observer retry can recover.
      if (sent == null) continue;
      if (!sent.ok || sent.duplicate) return;
      final index = indexMessage;
      if (index != null) {
        try {
          await index(
            messageId: sent.messageId!,
            conversationId: incoming.conversationId,
            body: sent.body!,
          );
        } catch (_) {}
      }
      return;
    }
  }
}
