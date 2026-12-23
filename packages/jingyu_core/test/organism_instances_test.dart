import 'dart:convert';

import 'package:jingyu_core/organism_capabilities.dart';
import 'package:jingyu_core/organism_instances.dart';
import 'package:jingyu_core/request_time.dart';
import 'package:test/test.dart';

// Synthetic O1 fixtures (repro-cases §1). No real accounts/profiles/devices.
const ownerA = 'ACC-A';
const ownerB = 'ACC-B';
const profileA1 = 'prof-a1';
const profileA2 = 'prof-a2';
const accountA1 = 'ai-a1';
const accountA2 = 'ai-a2';
const a1 = (ownerId: ownerA, aiProfileId: profileA1, aiAccountId: accountA1);
const a2 = (ownerId: ownerA, aiProfileId: profileA2, aiAccountId: accountA2);

final registry = CapabilityRegistry(scenarioActions);

List<IdentityRecord> directory() => const [
  IdentityRecord(
    ownerId: ownerA,
    aiProfileId: profileA1,
    aiAccountId: accountA1,
  ),
  IdentityRecord(
    ownerId: ownerA,
    aiProfileId: profileA2,
    aiAccountId: accountA2,
  ),
];

RequestTimeSnapshot snapshot({
  String requestId = 'req-1',
  DateTime? at,
  int? authVersion = 1,
}) => RequestTimeSnapshot.create(
  fixedAtUtc: at ?? DateTime.utc(2026, 12, 15, 2),
  inputs: RequestTimeInputs(
    scope: 'DM-A-A1',
    requestId: requestId,
    ianaZone: 'Asia/Shanghai',
    utcOffsetMinutes: 480,
    authorizationVersion: authVersion,
    authorizationSource: 'owner_ai_direct_grants',
  ),
);

AuthorizedSeat seat(
  String id,
  String room,
  bool? occupied,
  int? version, [
  String? occupant,
]) => (
  seatId: id,
  roomId: room,
  occupied: occupied,
  objectVersion: version,
  occupantId: occupant,
);

/// SEAT-S1 occupied by the owner (objectVersion 2) is the same authorized
/// public fact in both instances; SEAT-S2 is the free neighbour seat.
AuthorizedScene scene({SceneAnchor? anchor, int? cursor = 7}) => (
  spaceId: 'HOME-A',
  anchor: anchor,
  cursor: cursor,
  seats: [
    seat('SEAT-S1', '客厅', true, 2, ownerA),
    seat('SEAT-S2', '客厅', false, 1),
    seat('SEAT-S3', '书房', true, 1, accountA1),
  ],
);

VisibleReference favorite({int? revision = 1}) => (
  referenceId: 'FAV-F1',
  sourceId: 'm_fav_src',
  visible: true,
  channelAllowed: true,
  sourceRevision: revision,
);

({InstanceStore store, SceneProjector projector}) harness({
  Map<Instance, AuthorizedScene>? scenes,
  Map<Instance, List<VisibleReference>>? references,
}) {
  final store = InstanceStore(InstanceResolver(directory()));
  final projector = SceneProjector(
    store: store,
    capabilities: CapabilityRegistry(scenarioActions),
    references: SyntheticVisibleReferences(
      references ??
          {
            a1: [favorite()],
            a2: [favorite()],
          },
    ),
    scenes: SyntheticAuthorizedScenes(
      scenes ??
          {a1: scene(anchor: (seatId: 'SEAT-S3', roomId: '书房')), a2: scene()},
    ),
    groups: const {
      'GRP-G': {ownerA, ownerB, accountA1},
    },
  );
  return (store: store, projector: projector);
}

InitializationResult initialize(
  InstanceStore store,
  Instance instance, {
  String requestId = 'init-1',
  String owner = ownerA,
  String? cardId,
  String temperament = '克制谨慎',
  String? template,
  RequestTimeSnapshot? asOf,
  String? presentedAccount,
}) => store.initialize(
  InitializationRequest(
    principalOwnerId: owner,
    aiProfileId: instance.aiProfileId,
    requestId: requestId,
    cardId: cardId ?? (instance == a1 ? 'CARD-P1' : 'CARD-P2'),
    temperament: temperament,
    asOf: asOf ?? snapshot(),
    templateCardId: template,
    presentedAiAccountId: presentedAccount,
  ),
);

InitializationReceipt init(
  InstanceStore store,
  Instance instance, {
  String requestId = 'init-1',
  String? template,
  String temperament = '克制谨慎',
}) {
  final result = initialize(
    store,
    instance,
    requestId: requestId,
    template: template,
    temperament: temperament,
  );
  expect(result.reason, isNull);
  return result.receipt!;
}

void grantDefaults(InstanceStore store) {
  if (store.contains(a1)) {
    for (final action in const [
      'voice.listen',
      'voice.read',
      'favorite.read',
      'world.sit',
    ]) {
      store.setGrant(a1, action, preference: Preference.allow);
    }
  }
  if (store.contains(a2)) {
    store.setGrant(a2, 'voice.listen', preference: Preference.allow);
    store.setGrant(a2, 'voice.read', preference: Preference.disabled);
    store.setGrant(a2, 'world.sit', preference: Preference.ask);
    // AI-A2 favorite.read is deliberately never granted (opposite of AI-A1).
  }
}

ProjectionResult projectRaw(
  SceneProjector projector,
  Instance instance, {
  Audience audience = Audience.owner,
  String? principal,
  String? groupId,
  int? epoch,
  RequestTimeSnapshot? asOf,
}) => projector.project(
  ProjectionRequest(
    instance: instance,
    audience: audience,
    principalId: principal ?? (audience == Audience.owner ? ownerA : ownerB),
    asOf: asOf ?? snapshot(),
    groupId: groupId,
    expectedAuthEpoch: epoch,
  ),
);

SceneView view(
  SceneProjector projector,
  Instance instance, {
  Audience audience = Audience.owner,
  String? principal,
  String? groupId,
  int? epoch,
  RequestTimeSnapshot? asOf,
}) {
  final result = projectRaw(
    projector,
    instance,
    audience: audience,
    principal: principal,
    groupId: groupId,
    epoch: epoch,
    asOf: asOf,
  );
  expect(result.reason, isNull);
  return result.view!;
}

OwnerSceneView ownerView(
  SceneProjector projector,
  Instance instance, {
  int? epoch,
  RequestTimeSnapshot? asOf,
}) {
  final result = projectRaw(projector, instance, epoch: epoch, asOf: asOf);
  expect(result.reason, isNull);
  return result.view! as OwnerSceneView;
}

Decision capability(OwnerSceneView view, String actionId) =>
    view.capabilities.singleWhere((d) => d.target.actionId == actionId);

/// Object-level non-disclosure: a group/visitor DTO has no private members to
/// read at all, so JSON cropping is not the only line of defence.
void expectPublicOnly(SceneView view) {
  expect(view, isNot(isA<OwnerSceneView>()));
  expect(view.cursors.keys, ['world']);
  final dynamic dynamicView = view;
  final accessors = <String, Object? Function()>{
    'instance': () => dynamicView.instance,
    'cardId': () => dynamicView.cardId,
    'temperament': () => dynamicView.temperament,
    'personaRev': () => dynamicView.personaRev,
    'liveRevision': () => dynamicView.liveRevision,
    'authEpoch': () => dynamicView.authEpoch,
    'asOf': () => dynamicView.asOf,
    'activity': () => dynamicView.activity,
    'anchor': () => dynamicView.anchor,
    'capabilities': () => dynamicView.capabilities,
    'capabilitySnapshots': () => dynamicView.capabilitySnapshots,
    'memory': () => dynamicView.memory,
    'goals': () => dynamicView.goals,
    'favoriteIds': () => dynamicView.favoriteIds,
    'commitmentIds': () => dynamicView.commitmentIds,
    'ownerCloseReasons': () => dynamicView.ownerCloseReasons,
    'seatOccupants': () => dynamicView.seatOccupants,
    'stamp': () => dynamicView.stamp,
  };
  for (final entry in accessors.entries) {
    expect(
      entry.value,
      throwsA(isA<NoSuchMethodError>()),
      reason: '${entry.key} must not exist on a public view',
    );
  }
  final dynamic time = view.time;
  expect(() => time.authorizationVersion, throwsA(isA<NoSuchMethodError>()));
  expect(() => time.authorizationSource, throwsA(isA<NoSuchMethodError>()));
}

void main() {
  group('canonical instance resolution', () {
    test(
      'exact authenticated owner and profile resolve the unique AI account',
      () {
        final resolver = InstanceResolver(directory());
        final resolved = resolver.resolve(
          principalOwnerId: ownerA,
          aiProfileId: profileA1,
        );
        expect(resolved.reason, isNull);
        expect(resolved.instance, a1);
        final second = resolver.resolve(
          principalOwnerId: ownerA,
          aiProfileId: profileA2,
          presentedOwnerId: ownerA,
          presentedAiAccountId: accountA2,
        );
        expect(second.instance, a2);
        expect(resolved.instance, isNot(equals(second.instance)));
      },
    );

    test(
      'wrong owner, disabled, unbound, rebound and ambiguous fail closed',
      () {
        expect(
          InstanceResolver(
            directory(),
          ).resolve(principalOwnerId: ownerB, aiProfileId: profileA1).reason,
          'not_found',
        );
        for (final disabled in [
          const IdentityRecord(
            ownerId: ownerA,
            aiProfileId: profileA1,
            aiAccountId: accountA1,
            aiDisabled: true,
          ),
          const IdentityRecord(
            ownerId: ownerA,
            aiProfileId: profileA1,
            aiAccountId: accountA1,
            ownerDisabled: true,
          ),
        ]) {
          final result = InstanceResolver([
            disabled,
          ]).resolve(principalOwnerId: ownerA, aiProfileId: profileA1);
          expect(result.instance, isNull);
          expect(result.reason, 'not_found');
        }
        final unbound = InstanceResolver(const [
          IdentityRecord(
            ownerId: ownerA,
            aiProfileId: profileA1,
            aiAccountId: accountA1,
            bound: false,
          ),
        ]).resolve(principalOwnerId: ownerA, aiProfileId: profileA1);
        expect(unbound.instance, isNull);
        expect(unbound.reason, 'not_found');
        // Rebound to ACC-B: the old owner loses resolution, never inherits it.
        final rebound = InstanceResolver(const [
          IdentityRecord(
            ownerId: ownerB,
            aiProfileId: profileA1,
            aiAccountId: accountA1,
          ),
        ]);
        expect(
          rebound
              .resolve(principalOwnerId: ownerA, aiProfileId: profileA1)
              .reason,
          'not_found',
        );
        expect(
          rebound
              .resolve(principalOwnerId: ownerB, aiProfileId: profileA1)
              .instance,
          (ownerId: ownerB, aiProfileId: profileA1, aiAccountId: accountA1),
        );
        final ambiguous = InstanceResolver(const [
          IdentityRecord(
            ownerId: ownerA,
            aiProfileId: profileA1,
            aiAccountId: accountA1,
          ),
          IdentityRecord(
            ownerId: ownerA,
            aiProfileId: profileA1,
            aiAccountId: accountA2,
          ),
        ]).resolve(principalOwnerId: ownerA, aiProfileId: profileA1);
        expect(ambiguous.instance, isNull);
        expect(ambiguous.reason, 'not_found');
      },
    );

    test('forged, blank or non-canonical identifiers are never resolved', () {
      final resolver = InstanceResolver(directory());
      expect(
        resolver
            .resolve(
              principalOwnerId: ownerA,
              aiProfileId: profileA1,
              presentedOwnerId: ownerB,
            )
            .reason,
        'not_found',
      );
      expect(
        resolver
            .resolve(
              principalOwnerId: ownerA,
              aiProfileId: profileA1,
              presentedAiAccountId: accountA2,
            )
            .reason,
        'not_found',
      );
      expect(
        resolver.resolve(principalOwnerId: ' ', aiProfileId: profileA1).reason,
        'invalid_id',
      );
      expect(
        resolver.resolve(principalOwnerId: ownerA, aiProfileId: '').reason,
        'invalid_id',
      );
      // A card/template name is not an instance identity (O1 §4.4).
      expect(
        resolver
            .resolve(principalOwnerId: ownerA, aiProfileId: 'CARD-P1')
            .reason,
        'not_found',
      );
      for (final result in [
        resolver.resolve(
          principalOwnerId: ownerA,
          aiProfileId: profileA1,
          presentedOwnerId: ownerB,
        ),
        resolver.resolve(principalOwnerId: ownerA, aiProfileId: 'CARD-P1'),
      ]) {
        expect(result.instance, isNull);
      }
    });
  });

  group('idempotent synthetic initialization', () {
    test(
      'repeated same-request initialization returns the original receipt and one empty ledger',
      () {
        final h = harness();
        final first = init(h.store, a1);
        final replay = initialize(
          h.store,
          a1,
          asOf: snapshot(
            requestId: 'retry',
            at: DateTime.utc(2026, 12, 15, 2, 5),
          ),
          cardId: 'CARD-P2',
          temperament: '外放直接',
        );
        expect(replay.receipt, same(first));
        expect(replay.receipt, first);
        expect(replay.receipt!.asOf.snapshotId, first.asOf.snapshotId);
        expect(first.created, isTrue);
        expect(first.personaRev, 1);
        expect(first.authEpoch, 1);
        expect(first.cardId, 'CARD-P1');
        expect(first.memoryCount, 0);
        expect(first.goalCount, 0);
        expect(first.grantCount, 0);
        expect(h.store.instanceCount, 1);
        expect(h.store.memoryLedger(a1).isEmpty, isTrue);
        expect(h.store.goalLedger(a1).isEmpty, isTrue);
        expect(h.store.memoryLedger(a1), same(h.store.memoryLedger(a1)));
        expect(h.store.grantsFor(a1), isEmpty);
      },
    );

    test('an existing profile is recognized without resetting state', () {
      final h = harness();
      final first = init(h.store, a1);
      h.store.recordMemory(a1, 'm-interview-result');
      h.store.setGrant(a1, 'favorite.read', preference: Preference.allow);
      final again = initialize(h.store, a1, requestId: 'init-2');
      expect(again.receipt!.created, isFalse);
      expect(again.receipt!.cardId, 'CARD-P1');
      expect(again.receipt!.personaRev, first.personaRev);
      expect(again.receipt!.memoryCount, 1);
      expect(again.receipt!.grantCount, 1);
      expect(again.receipt!.receiptId, isNot(first.receiptId));
      expect(h.store.memoryLedger(a1).entries, ['m-interview-result']);
      expect(
        h.store.grantsFor(a1)['favorite.read']!.preference,
        Preference.allow,
      );
      expect(h.store.instanceCount, 1);
    });

    test(
      'a copied template has independent empty memory, goals and grants',
      () {
        final h = harness();
        init(h.store, a1);
        h.store.recordMemory(a1, 'm-a1');
        h.store.recordGoal(a1, 'g-live');
        h.store.recordCommitment(a1, 'CONF-ON');
        h.store.setGrant(a1, 'favorite.read', preference: Preference.allow);
        final copy = init(
          h.store,
          a2,
          template: 'CARD-P1',
          temperament: '外放直接',
        );
        expect(copy.copiedTemplate, isTrue);
        expect(copy.personaRev, 1);
        expect(copy.memoryCount, 0);
        expect(copy.goalCount, 0);
        expect(copy.grantCount, 0);
        expect(h.store.memoryLedger(a2).isEmpty, isTrue);
        expect(h.store.goalLedger(a2).isEmpty, isTrue);
        expect(h.store.grantsFor(a2), isEmpty);
        expect(h.store.commitmentsFor(a2), isEmpty);
        expect(h.store.memoryLedger(a1).entries, ['m-a1']);
        expect(h.store.goalLedger(a1).entries, ['g-live']);
        expect(h.store.memoryLedger(a2), isNot(same(h.store.memoryLedger(a1))));
        expect(a2, isNot(equals(a1)));
      },
    );

    test('unresolved or forged initialization creates nothing', () {
      final h = harness();
      final wrongOwner = initialize(h.store, a1, owner: ownerB);
      expect(wrongOwner.receipt, isNull);
      expect(wrongOwner.reason, 'not_found');
      final forged = initialize(h.store, a1, presentedAccount: accountA2);
      expect(forged.receipt, isNull);
      expect(forged.reason, 'not_found');
      expect(h.store.instanceCount, 0);
    });
  });

  test(
    'CASE-09 initial scene: fixed Asia/Shanghai evidence, anchor or explicit unknown, four states, empty ledgers, no DSH',
    () {
      final h = harness();
      init(h.store, a1);
      init(h.store, a2, template: 'CARD-P1', temperament: '外放直接');
      grantDefaults(h.store);
      final asOf = snapshot(authVersion: h.store.authSnapshot(a1).authEpoch);
      final owner = ownerView(h.projector, a1, asOf: asOf);
      final second = ownerView(h.projector, a2, asOf: asOf);
      expect(owner.asOf.ianaZone, 'Asia/Shanghai');
      expect(owner.asOf.utcOffsetMinutes, 480);
      expect(owner.asOf.localDate, '2026-12-15');
      expect(owner.asOf.localTime, '10:00');
      expect(owner.asOf.weekdayLabel, '周二');
      expect(owner.asOf.timeZoneEvidence, TimeZoneEvidence.explicitIana);
      expect(owner.asOf.authorizationVersion, 1);
      expect(owner.asOf.authorizationSource, 'owner_ai_direct_grants');
      expect(owner.sceneAuthorized, isTrue);
      expect(owner.anchor, (seatId: 'SEAT-S3', roomId: '书房'));
      expect(second.anchor, isNull); // explicit unknown, never fabricated
      expect(owner.memory.isEmpty, isTrue);
      expect(owner.goals.isEmpty, isTrue);
      expect(second.memory.isEmpty, isTrue);
      expect(second.goals.isEmpty, isTrue);
      expect(owner.capabilities.map((d) => d.target.actionId), [
        'voice.listen',
        'voice.read',
        'favorite.read',
        'world.sit',
      ]);
      for (final decision in owner.capabilities) {
        expect(decision.state, Availability.available);
      }
      expect(
        capability(second, 'voice.read').state,
        Availability.ownerDisabled,
      );
      expect(capability(second, 'voice.read').reason, 'owner_disabled');
      expect(
        capability(second, 'favorite.read').state,
        Availability.unavailable,
      );
      expect(capability(second, 'favorite.read').reason, 'grant_required');
      expect(
        capability(second, 'world.sit').state,
        Availability.confirmationRequired,
      );
      final states = <Availability>{
        ...owner.capabilities.map((d) => d.state),
        ...second.capabilities.map((d) => d.state),
      };
      expect(states, containsAll(Availability.values));
      final json =
          jsonEncode(owner.toModelJson()) + jsonEncode(second.toCardJson());
      expect(json.toLowerCase(), isNot(contains('dsh')));
      expect(json.toLowerCase(), isNot(contains('agent')));
    },
  );

  test(
    'owner card and model projections from one view agree; P2-only change leaves identity revisions alone',
    () {
      final h = harness();
      init(h.store, a1);
      grantDefaults(h.store);
      final first = ownerView(h.projector, a1);
      final card = first.toCardJson();
      final model = first.toModelJson();
      expect(card['facts'], model['facts']);
      final facts = card['facts'] as Map<String, Object?>;
      expect(facts['viewRev'], first.viewRev);
      expect(facts['personaRev'], first.personaRev);
      expect(facts['authEpoch'], first.authEpoch);
      expect(facts['cursors'], first.cursors);
      expect((facts['asOf'] as Map)['snapshotId'], first.asOf.snapshotId);
      // A later live mutation cannot split this view's two surfaces.
      h.store.updateLiveState(a1, 'reading');
      expect(first.toCardJson()['facts'], first.toModelJson()['facts']);
      final second = ownerView(h.projector, a1);
      expect(second.liveRevision, first.liveRevision + 1);
      expect(second.personaRev, first.personaRev);
      expect(second.authEpoch, first.authEpoch);
      expect(second.viewRev, greaterThan(first.viewRev));
      expect(second.activity, 'reading');
      // P2 live state is private: group/visitor views are not recomputed.
      final groupBefore = view(
        h.projector,
        a1,
        audience: Audience.group,
        groupId: 'GRP-G',
      );
      final visitorBefore = view(h.projector, a1, audience: Audience.visitor);
      h.store.updateLiveState(a1, 'resting');
      expect(
        view(h.projector, a1, audience: Audience.group, groupId: 'GRP-G'),
        same(groupBefore),
      );
      expect(
        view(h.projector, a1, audience: Audience.visitor),
        same(visitorBefore),
      );
    },
  );

  test(
    'CASE-10: A1/A2 grants and private state are isolated while public seat facts agree',
    () {
      final h = harness();
      init(h.store, a1);
      init(h.store, a2, template: 'CARD-P1', temperament: '外放直接');
      grantDefaults(h.store);
      h.store.recordMemory(a1, 'm-interview-result');
      h.store.recordGoal(a1, 'g-live');
      h.store.recordCommitment(a1, 'CONF-ON');
      final first = ownerView(h.projector, a1);
      final second = ownerView(h.projector, a2);
      expect(capability(first, 'favorite.read').state, Availability.available);
      expect(capability(second, 'favorite.read').reason, 'grant_required');
      expect(capability(first, 'world.sit').state, Availability.available);
      expect(
        capability(second, 'world.sit').state,
        Availability.confirmationRequired,
      );
      expect(first.favoriteIds, ['FAV-F1']);
      expect(second.favoriteIds, isEmpty);
      expect(first.memory.entries, ['m-interview-result']);
      expect(second.memory.isEmpty, isTrue);
      expect(second.goals.isEmpty, isTrue);
      expect(second.commitmentIds, isEmpty);
      final secondJson = jsonEncode(second.toModelJson());
      for (final leaked in [
        'm-interview-result',
        'g-live',
        'CONF-ON',
        'FAV-F1',
        'm_fav_src',
      ]) {
        expect(secondJson, isNot(contains(leaked)), reason: 'leaked $leaked');
      }
      expect(second.seats, first.seats);
      expect(second.cursors['world'], first.cursors['world']);
      final occupied = first.seats.singleWhere((s) => s.seatId == 'SEAT-S1');
      expect(occupied.occupied, isTrue);
      expect(occupied.objectVersion, 2);
      expect(
        second.seats.singleWhere((s) => s.seatId == 'SEAT-S1').objectVersion,
        2,
      );
    },
  );

  test(
    'group and visitor projections omit private facts, close reasons and occupant identity',
    () {
      final h = harness();
      init(h.store, a1);
      init(h.store, a2, temperament: '外放直接');
      grantDefaults(h.store);
      h.store.recordMemory(a1, 'm-interview-result');
      h.store.recordGoal(a1, 'g-live');
      h.store.recordCommitment(a1, 'CONF-ON');
      final owner = ownerView(h.projector, a1);
      expect(owner.seatOccupants['SEAT-S1'], ownerA);
      for (final audience in [Audience.group, Audience.visitor]) {
        final cropped = view(
          h.projector,
          a1,
          audience: audience,
          groupId: audience == Audience.group ? 'GRP-G' : null,
        );
        // The public DTO itself has no private members at all.
        expectPublicOnly(cropped);
        expect(cropped.seats, owner.seats); // public facts retained as-is
        expect(cropped.seats.map((s) => s.seatId), [
          'SEAT-S1',
          'SEAT-S2',
          'SEAT-S3',
        ]);
        expect(cropped.seats.first.occupied, isTrue); // public fact retained
        final json = jsonEncode(cropped.toModelJson());
        for (final private in [
          'FAV-F1',
          'CONF-ON',
          'm-interview-result',
          'g-live',
          'ownerCloseReasons',
          'commitments',
          'favorites',
          'memory',
          'goals',
          'anchor',
          'occupantId',
          'capabilities',
          'owner_disabled',
          ownerA,
          accountA1,
        ]) {
          expect(json, isNot(contains(private)), reason: '$audience: $private');
        }
      }
      final secondOwner = ownerView(h.projector, a2);
      expect(secondOwner.ownerCloseReasons, ['owner_disabled:voice.read']);
      final secondVisitor = jsonEncode(
        view(h.projector, a2, audience: Audience.visitor).toCardJson(),
      );
      expect(secondVisitor, isNot(contains('owner_disabled')));
      expect(secondVisitor, isNot(contains('voice.read')));
    },
  );

  test('group membership does not imply owner grant or owner access', () {
    final h = harness();
    init(h.store, a1);
    grantDefaults(h.store);
    final group = view(
      h.projector,
      a1,
      audience: Audience.group,
      groupId: 'GRP-G',
    );
    expectPublicOnly(group); // no capabilities, ledgers or private identity
    final ownerAsMember = projectRaw(h.projector, a1, principal: ownerB);
    expect(ownerAsMember.view, isNull);
    expect(ownerAsMember.reason, 'not_found');
    expect(
      projectRaw(
        h.projector,
        a1,
        audience: Audience.group,
        groupId: 'GRP-X',
      ).reason,
      'not_found',
    );
    expect(
      projectRaw(
        h.projector,
        a2,
        audience: Audience.group,
        groupId: 'GRP-G',
      ).reason,
      'not_found',
    );
    // Even a forged "member with grant" snapshot cannot submit (O2 fail-closed).
    final now = snapshot().fixedAtUtc;
    final forged = (
      target: (
        instance: a1,
        audience: Audience.group,
        actionId: 'favorite.read',
        actionVersion: 1,
        objectId: 'FAV-F1',
        objectVersion: 1,
        grantVersion: 1,
        viewRev: group.viewRev,
      ),
      preference: Preference.allow,
      granted: true,
      policyAllowed: true,
      visible: true,
      facts: const {'sourceVisible': true, 'channelAllowed': true},
      expiresAt: now.add(const Duration(minutes: 5)),
    );
    expect(registry.describe(a1, forged, now), isNull);
    expect(
      registry.canSubmit(
        request: forged.target,
        current: forged,
        operationId: 'read',
        now: now,
        readOnly: true,
      ),
      isFalse,
    );
  });

  test(
    'CASE-13: changed authEpoch rejects stale views and approval inputs; old grants do not cross',
    () {
      final h = harness();
      init(h.store, a1);
      grantDefaults(h.store);
      final asOf = snapshot(authVersion: 1);
      final before = ownerView(h.projector, a1, asOf: asOf, epoch: 1);
      final beforeSnapshot = before.capabilitySnapshots['favorite.read']!;
      final target = beforeSnapshot.target;
      final now = asOf.fixedAtUtc;
      expect(
        registry.canSubmit(
          request: target,
          current: beforeSnapshot,
          operationId: 'read',
          now: now,
          readOnly: true,
        ),
        isTrue,
      );
      expect(h.store.isCurrent(before.stamp), isTrue);
      h.store.revokeAuthorization(a1);
      expect(h.store.authSnapshot(a1).authEpoch, 2);
      final stale = projectRaw(h.projector, a1, asOf: asOf, epoch: 1);
      expect(stale.view, isNull);
      expect(stale.reason, 'stale_epoch');
      expect(h.store.isCurrent(before.stamp), isFalse);
      final after = ownerView(h.projector, a1, asOf: asOf, epoch: 2);
      expect(after.authEpoch, 2);
      expect(h.store.isCurrent(after.stamp), isTrue);
      expect(h.store.grantsFor(a1), isEmpty);
      expect(after.favoriteIds, isEmpty);
      expect(capability(after, 'favorite.read').reason, 'grant_required');
      final current = after.capabilitySnapshots['favorite.read']!;
      expect(
        registry.canSubmit(
          request: target,
          current: current,
          operationId: 'read',
          now: now,
          readOnly: true,
        ),
        isFalse,
      );
      expect(
        registry.canSubmit(
          request: current.target,
          current: current,
          operationId: 'read',
          now: now,
          readOnly: true,
          approval: (target: current.target, operationId: 'read'),
        ),
        isFalse,
      );
    },
  );

  test(
    'persona changes recompute only the affected owner view and never carry old card grants',
    () {
      final h = harness();
      init(h.store, a1);
      init(h.store, a2, temperament: '外放直接');
      grantDefaults(h.store);
      final firstBefore = ownerView(h.projector, a1);
      final secondBefore = ownerView(h.projector, a2);
      final secondVisitorBefore = view(
        h.projector,
        a2,
        audience: Audience.visitor,
      );
      final firstVisitorBefore = view(
        h.projector,
        a1,
        audience: Audience.visitor,
      );
      final firstGroupBefore = view(
        h.projector,
        a1,
        audience: Audience.group,
        groupId: 'GRP-G',
      );
      h.store.editPersona(a1, cardId: 'CARD-P1', temperament: '克制谨慎·修订');
      final firstAfter = ownerView(h.projector, a1);
      expect(firstAfter.personaRev, firstBefore.personaRev + 1);
      expect(firstAfter.authEpoch, firstBefore.authEpoch);
      expect(firstAfter.liveRevision, firstBefore.liveRevision);
      expect(firstAfter.temperament, '克制谨慎·修订');
      expect(firstAfter, isNot(same(firstBefore)));
      // A private persona edit never recomputes group/visitor views, so no
      // non-owner can infer it from viewRev timing.
      expect(
        view(h.projector, a1, audience: Audience.group, groupId: 'GRP-G'),
        same(firstGroupBefore),
      );
      expect(
        view(h.projector, a1, audience: Audience.visitor),
        same(firstVisitorBefore),
      );
      expectPublicOnly(
        view(h.projector, a1, audience: Audience.group, groupId: 'GRP-G'),
      );
      expect(ownerView(h.projector, a2), same(secondBefore));
      expect(
        view(h.projector, a2, audience: Audience.visitor),
        same(secondVisitorBefore),
      );
      expect(h.store.grantsFor(a1), isEmpty);
      expect(capability(firstAfter, 'favorite.read').reason, 'grant_required');
      expect(capability(firstAfter, 'voice.read').reason, 'grant_required');
      expect(h.store.grantsFor(a2), isNotEmpty);
    },
  );

  test('missing scene, source or version stays explicitly unknown', () {
    final h = harness(
      scenes: {
        a1: (
          spaceId: 'HOME-A',
          anchor: (seatId: 'SEAT-S3', roomId: '书房'),
          cursor: null,
          seats: [
            // The candidate seat has neither occupancy nor object version.
            seat('SEAT-S2', '客厅', null, null),
            seat('SEAT-S1', '客厅', true, 2, ownerA),
            seat('SEAT-S3', '书房', true, 1, accountA1),
          ],
        ),
      },
      references: {
        a1: [favorite(revision: null)],
      },
    );
    init(h.store, a1);
    init(h.store, a2, temperament: '外放直接');
    grantDefaults(h.store);
    final second = ownerView(h.projector, a2);
    expect(second.sceneAuthorized, isFalse);
    expect(second.anchor, isNull);
    expect(second.seats, isEmpty);
    expect(second.cursors['world'], isNull);
    expect(second.cursors['references'], isNull);
    expect(
      second.capabilities.map((d) => d.target.actionId),
      isNot(contains('world.sit')),
    );
    final first = ownerView(h.projector, a1);
    expect(first.cursors['world'], isNull);
    expect(first.cursors['references'], isNull);
    expect(capability(first, 'favorite.read').reason, 'stale_view');
    expect(capability(first, 'world.sit').reason, 'stale_view');
    final facts = first.toCardJson()['facts'] as Map<String, Object?>;
    expect(facts['cursors'], containsPair('world', null));
    expect(facts['cursors'], containsPair('references', null));
    final seats = facts['seats'] as List;
    final unknown = seats[0] as Map;
    expect(unknown['occupied'], isNull);
    expect(unknown['objectVersion'], isNull);
    expect(jsonEncode(facts), contains('"world":null'));
  });
}
