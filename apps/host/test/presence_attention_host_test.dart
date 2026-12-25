/// PR-2C-3 host-level checks: independently authorized presence reaches the real
/// direct-reply prompt; the owner reply commits fully before the attention loop
/// re-reads evidence and records its choice; repeated observer callbacks are
/// replay-only. Fixed clock + deterministic model stand-in, real SQLite.
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/ai/attention/attention_loop.dart';
import 'package:jingyu_host/src/ai/context/activity_evidence.dart';
import 'package:jingyu_host/src/ai/context/attention_decision.dart';
import 'package:jingyu_host/src/ai/context/short_term_p2.dart';
import 'package:jingyu_host/src/ai/life/life_persona_sync.dart';
import 'package:jingyu_host/src/ai/life/life_scheduler.dart';
import 'package:jingyu_host/src/ai/organism/organism_commitment_switch.dart';
import 'package:jingyu_host/src/ai/organism/organism_events.dart';
import 'package:jingyu_host/src/ai/organism/world_action_projection.dart';
import 'package:jingyu_host/src/ai/persona/persona_service.dart';
import 'package:jingyu_host/src/ai/prediction/reply_decision.dart';
import 'package:jingyu_host/src/ai/prediction/reply_prediction.dart';
import 'package:jingyu_host/src/brain/owner_ai_direct_reply_observer.dart';
import 'package:jingyu_host/src/composition/attention_modules.dart';
import 'package:jingyu_host/src/composition/migration_plan.dart';
import 'package:jingyu_host/src/messages/sqlite_message_store.dart';
import 'package:jingyu_host/src/models/binding_matrix.dart';
import 'package:jingyu_host/src/models/model_gateway.dart';
import 'package:jingyu_host/src/models/openai_chat_adapter.dart';
import 'package:jingyu_host/src/models/provider_registry.dart';
import 'package:jingyu_host/src/models/stateless_owner_chat.dart';
import 'package:jingyu_host/src/social/owner_ai_direct_consent.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_host/world_snapshot_port.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

const _owner = 'presence-owner';
const _aiAccount = 'presence-ai';
const _profile = 'presence-profile';
const _actionId = 'reading-1';
const _replyText = '我在看书，先完整回答你：四十二。';

void main() {
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late FakeClock clock;
  late _FakeSnapshotPort port;
  late _FakeEvidence evidence;
  late OrganismAttentionDecisionJournal journal;
  final ai = AiId.parse(_profile);

  Future<void> openGrant() async {
    final opened = await OwnerAiDirectConsent(database: db, clock: clock).open(
      ownerId: _owner,
      aiProfileId: _profile,
      expectedRevision: 0,
    );
    expect(opened.isOk, isTrue, reason: '${opened.failureOrNull}');
  }

  Future<void> seedWorldAction() => OrganismEventStore(
    database: db,
    clock: clock,
  ).recordEvent(
    ownerId: _owner,
    aiProfileId: _profile,
    sourceDomain: 'world',
    stableSourceId: 'action:$_actionId',
    sourceRevision: 2,
    kind: 'world.action.in_progress',
    occurredAt: clock.now().subtract(const Duration(minutes: 4)),
    evidenceLevel: 'host_decision',
    audience: 'owner_private',
    authEpoch: 1,
    payload: const {'operation': 'action', 'activity': 'reading'},
  );

  LifePersonaSync sync({
    OrganismCommitmentSwitch? life,
    OrganismCommitmentSwitch? world,
    bool attachProjection = true,
  }) {
    final value = LifePersonaSync(
      database: db,
      cipher: cipher,
      clock: clock,
      config: life ?? OrganismCommitmentSwitch.parse('pilot:$_owner:$_profile'),
    )..attachWorldSnapshotPort(port);
    value.attachActivityEvidence(evidence);
    if (attachProjection) {
      value.attachWorldActionProjection(
        WorldActionProjection(
          database: db,
          clock: clock,
          config: world ?? OrganismCommitmentSwitch.parse('pilot:$_owner:$_profile'),
        ),
      );
    }
    return value;
  }

  setUp(() async {
    db = await SqliteDatabase.open(':memory:', migrations: defaultMigrationPlan());
    cipher = AesGcmColumnCipher(List<int>.generate(32, (i) => i));
    clock = FakeClock(DateTime.utc(2026, 12, 25, 4));
    port = _FakeSnapshotPort(_snapshot(clock.now()));
    evidence = _FakeEvidence(clock);
    journal = OrganismAttentionDecisionJournal(database: db, clock: clock);
    await db.execute(
      "INSERT INTO account VALUES (?, ?, 'human', 0, 0, 'fixture', 0, 0)",
      [_owner, _owner],
    );
    await db.execute(
      "INSERT INTO account VALUES (?, ?, 'ai', 0, 0, NULL, 0, 0)",
      [_aiAccount, _aiAccount],
    );
    await db.execute('INSERT INTO ai_operator VALUES (?, ?)', [_aiAccount, _owner]);
    await db.execute('INSERT INTO ai_profile VALUES (?, ?)', [_profile, _aiAccount]);
    await db.execute(
      "INSERT INTO providers (owner_id,id,name,base_url,encrypted_key,key_mask,enabled,capabilities) "
      "VALUES(?,'provider','P','https://example.invalid','opaque','masked',1,'[\"chat\"]')",
      [_owner],
    );
    await db.execute(
      "INSERT INTO model_bindings VALUES(?,?,'chat','provider','model')",
      [_owner, _profile],
    );
    await openGrant();
    await seedWorldAction();
  });

  tearDown(() async {
    await db.close();
    cipher.dispose();
  });

  group('presence through LifePersonaSync', () {
    test('room, action and occupants are injected without any fresh life fact', () async {
      final projected = await sync().projectedShortTerm(
        ownerId: _owner,
        aiProfileId: _profile,
      );

      expect(projected, const <String, String>{
        '当前所在': '书房',
        '当前动作': '正在看书',
        '在场者': '主人、访客',
      });
      expect(projected.toString(), isNot(contains('owner-account')));
      expect(projected.toString(), isNot(contains('visitor-secret-id')));
    });

    test('world projection pilot off omits action but keeps room and occupants', () async {
      final projected = await sync(
        world: OrganismCommitmentSwitch.off,
      ).projectedShortTerm(ownerId: _owner, aiProfileId: _profile);

      expect(projected['当前所在'], '书房');
      expect(projected['在场者'], '主人、访客');
      expect(projected.containsKey('当前动作'), isFalse);
    });

    test('snapshot failure omits room/occupants without failing action or reply', () async {
      port.fail = true;
      final projected = await sync().projectedShortTerm(
        ownerId: _owner,
        aiProfileId: _profile,
      );

      expect(projected, const <String, String>{'当前动作': '正在看书'});
    });
  });

  group('observer prompt and post-commit attention', () {
    test('presence enters real prompt; full reply commits first; decision is recorded once', () async {
      final messages = SqliteMessageStore(
        database: db,
        cipher: cipher,
        clock: clock,
      );
      final persona = SqlitePersonaService.forOwner(
        ownerId: _owner,
        actorAccountId: _owner,
        database: db,
        cipher: cipher,
        clock: clock,
      );
      final seeded = await persona.initialize(
        ai,
        initial: PersonaLayers(
          p0: const {'名字': 'Nora'},
          p1: const {'口吻': '温和'},
          p2: const {
            '当前所在': 'STALE_ROOM',
            '当前动作': 'STALE_ACTION',
            '在场者': 'STALE_PEOPLE',
            '偏好': '喜欢下雨天',
          },
        ),
      );
      expect(seeded.isOk, isTrue, reason: '${seeded.failureOrNull}');
      final conversationRows = await db.query(
        'SELECT conversation_id FROM owner_ai_direct_grants WHERE owner_account_id=? AND ai_profile_id=? AND enabled=1',
        [_owner, _profile],
      );
      final conversation = conversationRows.single['conversation_id']! as String;

      final slot = ShortTermP2Slot()..reader = sync().projectedShortTerm;
      final capturedTurns = <ChatTurn>[];
      var aiMessagesAtAttentionRead = <int>[];
      evidence.onAttentionRead = (read) async {
        final page = await messages.since(conversationId: conversation, afterSeq: 0);
        final aiCount = page.value.messages
            .where((message) => message.senderId == _aiAccount)
            .length;
        aiMessagesAtAttentionRead.add(aiCount);
      };
      final chat = StatelessOwnerChat(
        db: db,
        cipher: cipher,
        clock: clock,
        shortTermP2: slot,
        chat:
            ({
              required ownerId,
              required ai,
              required turns,
              required requestId,
              required layer,
              required context,
              maxTokens,
              expectedProviderId,
              expectedModel,
            }) async {
              capturedTurns.addAll(turns);
              return Ok(
                ChatCompletion(
                  text: _replyText,
                  inputTokens: 10,
                  outputTokens: 8,
                  totalTokens: 18,
                ),
              );
            },
      );
      final loop = AttentionLoop(evidence: evidence, journal: journal, clock: clock);
      final observer = OwnerAiDirectReplyObserver(
        database: db,
        cipher: cipher,
        messages: messages,
        system: 'ENGINE RULES: reply as the persona.',
        maxTokens: 512,
        admitS1: (_) async => true,
        resolveBinding: (_) async => Ok(
          ResolvedBinding(
            ownerId: _owner,
            aiProfileId: ai,
            aiAccountId: AccountId.parse(_aiAccount),
            capability: ProviderCapability.chat,
            providerId: 'provider',
            model: 'model',
          ),
        ),
        chat: chat,
        replyDecision: OwnerReplyDecisionService.forHost(
          database: db,
          cipher: cipher,
          clock: clock,
          predictions: _AlwaysReplyPrediction(),
          mergeWait: false,
        ),
        shortTermP2: slot,
        attention: loop,
      );
      final source = await db.transaction((tx) async {
        final appended = await messages.appendInTransaction(
          tx,
          conversationId: conversation,
          senderId: _owner,
          clientMsgId: 'presence-attention-source',
          kind: MessageKind.text,
          body: const {'text': '你现在看书看到哪里了？'},
        );
        final grant = await OwnerAiDirectConsent.resolveInTx(
          tx,
          ownerAccountId: _owner,
          conversationId: conversation,
        );
        await tx.execute(
          'INSERT INTO owner_ai_direct_sources VALUES(?,?,?,?,?,?)',
          [
            appended.value.message.messageId,
            grant!.ownerAccountId,
            grant.aiProfileId,
            grant.aiAccountId,
            grant.conversationId,
            grant.revision,
          ],
        );
        return appended.value.message;
      });

      await observer.onAccepted(source);

      expect(capturedTurns, isNotEmpty);
      final system = capturedTurns.first.content;
      expect(system, contains('当前所在：书房'));
      expect(system, contains('当前动作：正在看书'));
      expect(system, contains('在场者：主人、访客'));
      expect(
        system,
        contains('$currentActionReplyRuleHeader\n$currentActionReplyRule'),
      );
      expect(currentActionPresenceKey, '当前动作');
      for (final stale in ['STALE_ROOM', 'STALE_ACTION', 'STALE_PEOPLE']) {
        expect(system.contains(stale), isFalse, reason: stale);
      }
      expect(system, contains('喜欢下雨天'));

      final page = await messages.since(conversationId: conversation, afterSeq: 0);
      final aiMessages = page.value.messages
          .where((message) => message.senderId == _aiAccount)
          .toList();
      expect(aiMessages, hasLength(1));
      expect(aiMessages.single.body['text'], _replyText);
      expect(aiMessagesAtAttentionRead, [0, 1]);

      final requestId =
          'od_${sha256.convert(utf8.encode(jsonEncode([source.messageId, _profile]))).toString().substring(0, 56)}';
      final decision = await journal.find(
        ownerId: _owner,
        aiProfileId: _profile,
        triggerId: requestId,
      );
      expect(decision, isNotNull);
      expect(decision!.choice, AttentionChoice.continueActivity);
      expect(decision.replyMessageId, aiMessages.single.messageId);
      expect(decision.evidenceRefs, contains('world/action:$_actionId@2'));
      expect(decision.progressRefs, contains('activity_log:progress-1'));

      final scheduler = LifeScheduler(
        database: db,
        cipher: cipher,
        clock: clock,
        chat: _unusedChat,
        attentionDecisions: journal,
      );
      final scheduling = await scheduler.attentionSchedulingForActivity(
        _owner,
        ai,
        _actionId,
      );
      expect(scheduling, isNotNull);
      expect(scheduling!.choice, AttentionChoice.continueActivity);
      expect(scheduling.canContinueExisting, isTrue);
      expect(scheduling.evidenceRefs, contains('world/action:$_actionId@2'));
      expect(scheduling.progressRefs, contains('activity_log:progress-1'));

      // Repeated delivery of the same callback cannot re-read or restart anything.
      final readsBefore = evidence.attentionReads;
      await observer.onAccepted(source);
      expect(evidence.attentionReads, readsBefore);
      final events = await OrganismEventStore(
        database: db,
        clock: clock,
      ).listEvents(ownerId: _owner, aiProfileId: _profile, sourceDomain: 'attention');
      expect(events, hasLength(1));
    });
  });
}

Future<Result<ChatCompletion>> _unusedChat({
  required String ownerId,
  required AiId ai,
  required List<ChatTurn> turns,
  required String requestId,
  required BudgetLayer layer,
  required TrustedChatContext context,
  int? maxTokens,
  String? expectedProviderId,
  String? expectedModel,
}) async => err(FailureCode.modelUnavailable, 'unused');

final class _AlwaysReplyPrediction implements ReplyPredictionSource {
  @override
  Future<ReplyPrediction?> predict({
    required String ownerId,
    required AiId ai,
    required String conversationId,
    required String requestId,
    required String text,
    List<String> recentLines = const [],
  }) async => const ReplyPrediction(shouldReply: true, mood: '平静');
}

final class _FakeSnapshotPort implements WorldSnapshotPort {
  _FakeSnapshotPort(this.snapshot);
  WorldSnapshot? snapshot;
  bool fail = false;

  @override
  Future<Result<WorldSnapshot>> snapshotFor({
    required String ownerId,
    required String selfResidentId,
    String? activity,
    Map<String, Object?>? intent,
    Map<String, String> roles = const <String, String>{},
    Set<String> onlineApproximateResidents = const <String>{},
    String? lastTimeInRoom,
  }) async {
    final value = snapshot;
    if (fail || value == null) {
      return err(FailureCode.unavailable, 'snapshot unavailable');
    }
    return Ok(value);
  }
}

final class _FakeEvidence implements ActivityEvidencePort, AttentionEvidencePort {
  _FakeEvidence(this.clock);
  final FakeClock clock;
  final List<String> reads = <String>[];
  Future<void> Function(int read)? onAttentionRead;
  int attentionReads = 0;

  @override
  Future<CurrentActivityEvidence?> current({
    required String ownerId,
    required String aiProfileId,
    required String aiAccountId,
  }) async {
    reads.add('presence');
    return _current(clock.now());
  }

  @override
  Future<AttentionEvidenceSnapshot> read({
    required String ownerId,
    required String aiProfileId,
    required String aiAccountId,
  }) async {
    attentionReads++;
    reads.add('attention:$attentionReads');
    await onAttentionRead?.call(attentionReads);
    return AttentionEvidenceSnapshot(
      authorized: true,
      authEpoch: 1,
      current: _current(clock.now()),
      actions: [_projected(clock.now())],
      progress: [
        ActivityProgressEvidence(
          id: 'progress-1',
          activity: 'reading',
          occurredAt: clock.now().subtract(const Duration(seconds: 30)),
        ),
      ],
    );
  }
}

CurrentActivityEvidence _current(DateTime now) => CurrentActivityEvidence(
  actionId: _actionId,
  activity: 'reading',
  state: 'acting',
  phase: 'acting',
  currentActivity: 'reading',
  publicLabel: '看书',
  performing: true,
  redacted: false,
  revision: 7,
  windowStart: now.subtract(const Duration(minutes: 5)),
  windowEnd: now.add(const Duration(minutes: 25)),
  actingAt: now.subtract(const Duration(minutes: 4)),
  updatedAt: now,
);

PresenceActionEvidence _projected(DateTime now) => PresenceActionEvidence(
  stableSourceId: 'action:$_actionId',
  operation: 'action',
  activity: 'reading',
  state: 'in_progress',
  sourceRevision: 2,
  instanceSeq: 9,
  occurredAt: now.subtract(const Duration(minutes: 4)),
);

WorldSnapshot _snapshot(DateTime now) => WorldSnapshot(
  asOf: now.toIso8601String(),
  selfResidentId: _aiAccount,
  selfSpaceId: _owner,
  selfMotion: 'sit',
  selfRoomId: 'study',
  rooms: const [WorldSnapshotRoom(roomId: 'study', name: '书房', furniture: [])],
  occupants: const [
    WorldSnapshotOccupant(
      residentId: _aiAccount,
      role: 'other',
      motion: 'sit',
      roomId: 'study',
    ),
    WorldSnapshotOccupant(
      residentId: 'owner-account',
      role: 'owner',
      motion: 'sit',
      roomId: 'study',
    ),
    WorldSnapshotOccupant(
      residentId: 'visitor-secret-id',
      role: 'visitor',
      motion: 'stand',
      roomId: 'study',
    ),
  ],
  visitActiveCount: 1,
  visitCapacity: 4,
  reachableRooms: const ['study'],
);
