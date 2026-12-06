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

typedef S1ConsumePost =
    Future<bool> Function({
      required String conversationId,
      required String roundId,
      required String actorAccountId,
      required Object day,
    });

typedef S1AppendResult = ({
  bool ok,
  bool duplicate,
  String? messageId,
  Map<String, Object?>? body,
});

typedef S1Append =
    Future<S1AppendResult> Function({
      required String conversationId,
      required String senderId,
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
  S1ConsumePost tryConsumePost,
  S1Append append,
  S1IndexMessage indexMessage,
});

/// Owns the S1 dispatch sequence. Live services enter through narrow callbacks;
/// this class does not depend on composition-root SQL or concrete model stores.
final class OwnerS1Dispatch {
  OwnerS1Dispatch(OwnerS1DispatchDependencies dependencies)
    : resolve = dependencies.resolve,
      budget = dependencies.budget,
      tryConsumePost = dependencies.tryConsumePost,
      append = dependencies.append,
      indexMessage = dependencies.indexMessage;

  final S1Resolve resolve;
  final S1Budget budget;
  final S1ConsumePost tryConsumePost;
  final S1Append append;
  final S1IndexMessage indexMessage;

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
    final admitted = await tryConsumePost(
      conversationId: incoming.conversationId,
      roundId: incoming.messageId,
      actorAccountId: target,
      day: day,
    );
    if (!admitted) return;
    final id =
        's1_${sha256.convert(utf8.encode('${incoming.messageId}:$target')).toString().substring(0, 48)}';
    final sent = await append(
      conversationId: incoming.conversationId,
      senderId: target,
      clientMsgId: id,
      body: {'text': reply.text, 'source': 's1', 'activityRefs': <String>[]},
    );
    if (sent.ok && !sent.duplicate) {
      try {
        await indexMessage(
          messageId: sent.messageId!,
          conversationId: incoming.conversationId,
          body: sent.body!,
        );
      } catch (_) {}
    }
  }
}
