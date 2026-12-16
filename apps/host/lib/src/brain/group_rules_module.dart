import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import '../messages/accepted_message_observer.dart';
import '../messages/message_store.dart';
import 'classifier.dart';
import 'router.dart';
import 's1_responder.dart';

typedef GroupRulesDispatch =
    Future<void> Function(
      StoredMessage incoming,
      String targetAccountId,
      OutgoingPiece reply,
    );

/// Bounded local curated reactions only. The required composition-root callback
/// owns every live identity, visibility, social, budget and posting check.
final class GroupRulesModule extends HostModule
    implements AcceptedMessageObserver {
  GroupRulesModule({
    required GroupRulesDispatch dispatch,
    AcceptedMessageObserver Function(AcceptedMessageObserver rules)?
    composeObserver,
    List<AcceptedMessageObserverEntry> Function(AcceptedMessageObserver rules)?
    composeObservers,
  }) : _dispatch = dispatch,
       _composeObserver = composeObserver,
       _composeObservers = composeObservers;
  final GroupRulesDispatch _dispatch;

  /// Optional local composition; this module remains the sole observer provider.
  final AcceptedMessageObserver Function(AcceptedMessageObserver rules)?
  _composeObserver;

  /// R3 M1: named observer table used by the per-destination dispatcher. When
  /// provided, the whole-fanout [AcceptedMessageObserver] is derived from it so
  /// older callers keep the exact same semantics.
  final List<AcceptedMessageObserverEntry> Function(
    AcceptedMessageObserver rules,
  )?
  _composeObservers;
  static const _rules = RulesS1Responder();
  @override
  String get name => 'group_rules';
  @override
  List<String> get dependsOn => const [
    'messages',
    'social',
    'models',
    'social_level',
  ];
  @override
  Future<void> configure(HostServices services) async {
    final named = _composeObservers?.call(this);
    final table = named == null ? null : AcceptedMessageObservers(named);
    if (table != null) {
      services.provide<AcceptedMessageObservers>(table, owner: name);
    }
    services.provide<AcceptedMessageObserver>(
      _composeObserver?.call(this) ??
          (table == null ? this : table.asLegacyObserver()),
      owner: name,
    );
  }

  @override
  Future<void> onAccepted(StoredMessage message) async {
    final text = message.body['text'],
        mentions = message.body['mentionAccountIds'];
    if (message.kind != MessageKind.text ||
        text is! String ||
        mentions is! List ||
        mentions.length != 1 ||
        mentions.single is! String) {
      return;
    }
    if (!_rules.supports(text) ||
        const RuleClassifier().classify(text, inGroup: true).complexity !=
            Complexity.simple) {
      return;
    }
    final target = mentions.single as String;
    final reply = _rules.curatedReply(text)!;
    await _dispatch(
      message,
      target,
      OutgoingPiece(text: reply.text, source: 's1'),
    );
  }
}
