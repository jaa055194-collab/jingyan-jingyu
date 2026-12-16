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

/// One atomic S1 post: rechecks the group AI gate, appends the message and
/// consumes the admission slot in a single transaction. Returns null when the
/// gate denies (nothing is written and no slot is consumed); otherwise the
/// append outcome. Implementations must keep the slot and the message in the
/// same transaction so a failed append, thrown error or crash never spends a
/// slot, and a duplicate append never spends a second one.
typedef S1CommitPost =
    Future<S1AppendResult?> Function({
      required String conversationId,
      required String roundId,
      required String actorAccountId,
      required Object day,
      required String clientMsgId,
      required Map<String, Object?> body,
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
