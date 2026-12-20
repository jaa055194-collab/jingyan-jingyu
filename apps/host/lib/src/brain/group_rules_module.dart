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

/// R3/M4 autonomous interjection hook. Called for a supported, simple group
/// text message that mentions no AI; the composition root owns target selection
/// and the atomic `mentioned:false` gate/append/admission transaction.
typedef GroupInterjectDispatch =
    Future<void> Function(StoredMessage incoming, OutgoingPiece reply);

/// Bounded local curated reactions only. The required composition-root callback
/// owns every live identity, visibility, social, budget and posting check.
final class GroupRulesModule extends HostModule
    implements AcceptedMessageObserver {
  GroupRulesModule({
    required GroupRulesDispatch dispatch,
    GroupInterjectDispatch? interject,
    AcceptedMessageObserver Function(AcceptedMessageObserver rules)?
    composeObserver,
    List<AcceptedMessageObserverEntry> Function(AcceptedMessageObserver rules)?
    composeObservers,
  }) : _dispatch = dispatch,
       _interject = interject,
       _composeObserver = composeObserver,
       _composeObservers = composeObservers;
  final GroupRulesDispatch _dispatch;
  final GroupInterjectDispatch? _interject;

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
        (mentions != null && mentions is! List)) {
      return;
    }
    final mentionList = mentions as List? ?? const [];
    if (!_rules.supports(text) ||
        const RuleClassifier().classify(text, inGroup: true).complexity !=
            Complexity.simple) {
      return;
    }
    final reply = _rules.curatedReply(text)!;
    if (mentionList.length == 1 && mentionList.single is String) {
      // S1 mention reply stays mentioned:true.
      await _dispatch(
        message,
        mentionList.single as String,
        OutgoingPiece(text: reply.text, source: 's1'),
      );
      return;
    }
    // R3/M4: a supported group message that mentions no AI is the real
    // autonomous-interjection trigger. Messages mentioning other accounts or
    // several accounts never become autonomous interjections.
    final interject = _interject;
    if (interject == null || mentionList.isNotEmpty) return;
    // OutgoingPiece keeps the closed s1/s2 source contract; the interjection's
    // stored body is tagged `s1_autonomous` by the committing dispatcher.
    await interject(message, OutgoingPiece(text: reply.text, source: 's1'));
  }
}
