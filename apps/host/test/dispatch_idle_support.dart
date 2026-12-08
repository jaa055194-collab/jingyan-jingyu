import 'package:jingyu_host/jingyu_host.dart';
import 'package:jingyu_host/src/messages/accepted_message_dispatcher.dart';

/// Waits until the default host's durable accepted-message queue is drained.
///
/// The HTTP send path intentionally acknowledges before the accepted-message
/// fanout (owner AI reply, curated S1, memory, sticky) runs. Integration tests
/// that build the real default host and then assert post-dispatch state must
/// call this after their POST instead of assuming the old synchronous ordering.
Future<void> waitForDispatchIdle(
  Host host, {
  Duration timeout = const Duration(seconds: 15),
}) => host.registry.services
    .get<AcceptedMessageDispatcher>()
    .waitForIdle(timeout: timeout);
